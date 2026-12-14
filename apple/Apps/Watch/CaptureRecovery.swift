import Foundation

struct CaptureRecovery {
    typealias Instant = ContinuousClock.Instant

    enum Phase: Equatable {
        case off, awaitingSystem, retry, checking, recording, needsUser
    }

    enum ApplicationState {
        case active, inactive, background
    }

    enum Trigger {
        case foreground, user, system
    }

    private(set) var phase: Phase = .off
    private(set) var attempts = 0
    private(set) var deadline: Instant?
    private var inputSince: Instant?
    private var retryAfter: Instant?
    private var recommendationPending = false
    private var hasInput = false
    private var mayContinueInBackground = false
    private var attemptedInBackground = false
    private var waitingAfterDenial = false
    private var backgroundUntil: Instant?
    private var backgroundAttempts = 0
    private static let backgroundLimit = 4
    static let recoverySeconds = 12
    private var foregroundPending = false
    private var allowsInactive = false
    private var rechecks = 0
    private static let recheckDelays: [Duration] = [.milliseconds(200), .milliseconds(500), .seconds(1), .seconds(2)]
    private static let delays = [1, 3, 6, 12, 24, 30]
    static let frameTimeout: Duration = .seconds(4)

    var canRepairInput: Bool {
        phase == .retry && attempts == 0 && hasInput && mayContinueInBackground
    }

    var canUseActivationNotice: Bool {
        phase == .awaitingSystem && attempts == 0 && backgroundUntil == nil
    }

    private mutating func clearRequests() {
        foregroundPending = false
        allowsInactive = false
        rechecks = 0
    }

    private mutating func clearBudget() {
        backgroundUntil = nil
        backgroundAttempts = 0
    }

    private mutating func awaitSignal(acceptAdvice: Bool) {
        mayContinueInBackground = false
        waitingAfterDenial = acceptAdvice
        phase = .awaitingSystem
        deadline = nil
        clearRequests()
    }

    mutating func started(at now: Instant) {
        phase = .checking
        retryAfter = nil
        clearRequests()
        inputSince = now
        deadline = now + Self.frameTimeout
    }

    mutating func pause(at now: Instant, waitForSystem: Bool, requiresAction: Bool = false) {
        guard phase != .off else { return }
        if waitForSystem || requiresAction {
            mayContinueInBackground = false
            attemptedInBackground = false
            waitingAfterDenial = false
        }
        if requiresAction {
            recommendationPending = false
            phase = .needsUser
            deadline = nil
            clearBudget()
            clearRequests()
        } else if phase == .needsUser {
            return
        } else if waitForSystem {
            if phase == .checking { failed(at: now) }
            recommendationPending = true
            waitingAfterDenial = false
            phase = .awaitingSystem
            deadline = nil
        } else {
            failed(at: now)
        }
    }

    mutating func recommendation(_ allowed: Bool, at now: Instant) -> Bool {
        guard recommendationPending || waitingAfterDenial else { return false }
        if phase == .needsUser && !allowed { return false }
        recommendationPending = false
        waitingAfterDenial = false
        if allowed {
            if phase == .needsUser { phase = .awaitingSystem }
            if phase == .awaitingSystem { clearBudget() }
            mayContinueInBackground = hasInput
            offer(at: now, from: .system)
        } else {
            pause(at: now, waitForSystem: false, requiresAction: true)
            recommendationPending = hasInput
        }
        return true
    }

    mutating func offer(at now: Instant, from trigger: Trigger) {
        guard phase != .off else { return }
        if trigger == .user {
            recommendationPending = false
            mayContinueInBackground = false
            waitingAfterDenial = false
            clearBudget()
        }
        if trigger == .system && phase == .awaitingSystem && backgroundUntil != nil { return }
        guard phase == .awaitingSystem || phase == .retry || (trigger == .user && phase == .needsUser) else { return }
        if phase != .retry || trigger == .user {
            phase = .retry
            deadline = trigger == .user ? now : max(now, retryAfter ?? now)
            clearRequests()
        }
        if trigger == .foreground {
            foregroundPending = true
        } else if trigger == .user || backgroundAttempts == 0 {
            allowsInactive = true
        }
    }

    mutating func tryActivation(at now: Instant, application: ApplicationState = .active) -> Bool {
        guard phase == .retry, let deadline else { return false }
        let allowed = application == .active || (application == .inactive && allowsInactive) || mayContinueInBackground
        guard allowed else {
            guard now >= deadline || (attemptedInBackground && foregroundPending && rechecks == 0) else { return false }
            if (foregroundPending || application == .inactive), rechecks < Self.recheckDelays.count {
                self.deadline = now + Self.recheckDelays[rechecks]
                rechecks += 1
            } else {
                phase = .awaitingSystem
                self.deadline = nil
            }
            return false
        }
        guard now >= deadline || rechecks > 0 || (application == .active && foregroundPending && attemptedInBackground)
        else { return false }
        if application == .active {
            clearBudget()
        } else {
            let until = backgroundUntil ?? (now + .seconds(Self.recoverySeconds))
            guard now < until && backgroundAttempts < Self.backgroundLimit else {
                awaitSignal(acceptAdvice: true)
                return false
            }
            backgroundUntil = until
            backgroundAttempts += 1
        }
        attemptedInBackground = application == .background
        attempts += 1
        started(at: now)
        return true
    }

    mutating func failed(at now: Instant, backgroundDenied: Bool = false, permanent: Bool = false) {
        guard phase == .checking || phase == .recording else { return }
        let delay = attempts == 0 ? 0 : Self.delays[min(attempts, Self.delays.count) - 1]
        let due = now + .seconds(delay)
        retryAfter = due
        if let backgroundUntil {
            if permanent || backgroundAttempts >= Self.backgroundLimit || due >= backgroundUntil {
                awaitSignal(acceptAdvice: !permanent)
                return
            }
            if backgroundDenied { waitingAfterDenial = true }
        }
        phase = .retry
        deadline = due
    }

    mutating func check(at now: Instant, lastFrame: Instant?) {
        guard phase == .checking || phase == .recording else { return }
        if let lastFrame, let inputSince, lastFrame >= inputSince, now < lastFrame + Self.frameTimeout {
            hasInput = true
            waitingAfterDenial = false
            mayContinueInBackground = true
            attemptedInBackground = false
            clearBudget()
            phase = .recording
            deadline = lastFrame + Self.frameTimeout
            attempts = 0
        } else if let deadline, now >= deadline {
            failed(at: now)
        }
    }

    mutating func stop() { self = Self() }
}

#if os(watchOS) || os(iOS)
import AVFoundation
import UserNotifications
#if os(watchOS)
import WatchKit
#endif

@MainActor
final class AudioCapture {
    private let writer: SegmentWriter
    private let meter: LevelMeter
    private let log: (String, String) -> Void
    private let changed: (Bool) -> Void
    private var engine: AVAudioEngine?
    #if os(watchOS)
    private var settling: DispatchSemaphore?
    #endif
    private var restoreAlertPreference = false
    private var recovery = CaptureRecovery()
    private var timer: Task<Void, Never>?
    private var ticking = false
    private var observers: [NSObjectProtocol] = []
    private var paused = false
    private var nextReminder: ContinuousClock.Instant = .now
    private let noticeID = "capture-\(UUID().uuidString)"
    private var noticeRevision = 0
    private var followupID: String { noticeID + "-followup" }
    private var reason = "start"
    private var applicationState: CaptureRecovery.ApplicationState {
        #if os(watchOS)
        switch WKApplication.shared().applicationState {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        @unknown default: .background
        }
        #else
        .active
        #endif
    }

    init(writer: SegmentWriter, meter: LevelMeter, log: @escaping (String, String) -> Void,
         changed: @escaping (Bool) -> Void) {
        self.writer = writer
        self.meter = meter
        self.log = log
        self.changed = changed
    }

    func start() throws {
        recovery.started(at: .now)
        try startEngine()
        observe()
        notice(after: 90, uncertain: true)
        nextReminder = .now + .seconds(30)
        schedule()
    }

    func stop() {
        recovery.stop()
        endSettlement()
        timer?.cancel()
        timer = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        detach()
        if restoreAlertPreference {
            try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(false)
            restoreAlertPreference = false
        }
        cancelNotice()
    }

    func refreshAlerts() {
        guard recovery.phase != .off else { return }
        if paused {
            notice(after: 10, uncertain: false)
        } else if recovery.phase == .recording {
            nextReminder = .now
            tick()
        }
    }

    private func endSettlement() {
        #if os(watchOS)
        settling?.signal()
        settling = nil
        #endif
    }

    private func settleInterruption() {
        #if os(watchOS)
        guard !paused, settling == nil, recovery.phase == .recording || recovery.canRepairInput else { return }
        let done = DispatchSemaphore(value: 0)
        settling = done
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Save interrupted recording and reconcile microphone state") { expired in
            if expired { done.signal() }
            else { _ = done.wait(timeout: .now() + .seconds(CaptureRecovery.recoverySeconds)) }
        }
        #endif
    }

    private func startEngine() throws {
        let session = AVAudioSession.sharedInstance()
        #if os(watchOS)
        if session.category != .playAndRecord || !session.categoryOptions.contains(.mixWithOthers) {
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: .mixWithOthers)
            } catch {
                log("mix_unavailable", "\((error as NSError).code)")
                try session.setCategory(.record, mode: .default)
            }
        }
        #else
        try session.setCategory(.record, mode: .default)
        #endif
        if !session.prefersNoInterruptionsFromSystemAlerts {
            do {
                try session.setPrefersNoInterruptionsFromSystemAlerts(true)
                restoreAlertPreference = true
            } catch {
                log("alert_preference_unavailable", "\((error as NSError).code)")
            }
        }
        guard recovery.phase == .checking else { return }
        #if os(watchOS)
        do {
            try session.setActive(true)
        } catch {
            let failure = error as NSError
            guard recovery.phase == .checking, recovery.attempts > 0, applicationState != .active,
                  failure.domain == NSOSStatusErrorDomain,
                  failure.code == AVAudioSession.ErrorCode.cannotStartPlaying.rawValue,
                  session.category == .playAndRecord else { throw error }
            log("record_only_attempt", "\(failure.code)")
            try session.setCategory(.record, mode: .default)
            guard recovery.phase == .checking else { return }
            try session.setActive(true)
        }
        #else
        try session.setActive(true)
        #endif
        guard recovery.phase == .checking else { return }
        let fresh = AVAudioEngine()
        try installInput(on: fresh)
        defer {
            if engine !== fresh { retire(fresh) }
        }
        fresh.prepare()
        guard recovery.phase == .checking else { return }
        try fresh.start()
        if recovery.phase == .checking { engine = fresh }
    }

    private func installInput(on fresh: AVAudioEngine) throws {
        let input = fresh.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "Jotto.AudioInput", code: 1)
        }
        log("engine_format", "\(Int(format.sampleRate)) Hz \(format.channelCount) ch")
        input.installTap(onBus: 0, bufferSize: 4096, format: format,
                         block: Self.tap(writer: writer, meter: meter, stream: writer.streamID))
    }

    nonisolated private static func tap(writer: SegmentWriter, meter: LevelMeter, stream: UInt64) -> AVAudioNodeTapBlock {
        { buffer, _ in
            if writer.append(buffer, streamID: stream) { meter.add(buffer) }
        }
    }

    private func detach() {
        guard let previous = engine else { return }
        engine = nil
        retire(previous)
    }

    private func retire(_ previous: AVAudioEngine) {
        writer.sealInterruption()
        previous.inputNode.removeTap(onBus: 0)
        previous.stop()
    }

    private func signalPause(_ cause: String, keepEngine: Bool = false) {
        reason = cause
        let announce = !paused
        paused = true
        if !keepEngine { detach() }
        guard announce, recovery.phase != .off else { return }
        notice(after: 10, uncertain: false)
        changed(true)
    }

    private func pause(_ cause: String, wait: Bool = false, manual: Bool = false) {
        guard recovery.phase != .off else { return }
        if manual { endSettlement() } else { settleInterruption() }
        recovery.pause(at: .now, waitForSystem: wait, requiresAction: manual)
        signalPause(cause)
        schedule()
    }

    func resume(user: Bool = false) {
        resume(from: user ? .user : .foreground, reason: user ? "resume_button" : "foreground")
    }

    private func resume(from trigger: CaptureRecovery.Trigger, reason: String) {
        guard recovery.phase != .off else { return }
        recovery.offer(at: .now, from: trigger)
        if recovery.phase == .retry { self.reason = reason }
        tick()
    }

    private func schedule() {
        timer?.cancel()
        guard let deadline = recovery.deadline else { return }
        let target: ContinuousClock.Instant
        switch recovery.phase {
        case .checking: target = min(deadline, .now + .milliseconds(250))
        case .recording: target = min(deadline, .now + .seconds(1))
        default: target = deadline
        }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: target, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    private func tick() {
        guard !ticking, recovery.phase != .off else { return }
        ticking = true
        defer {
            ticking = false
            schedule()
        }
        let now = ContinuousClock.now
        let previous = recovery.phase
        #if os(watchOS)
        if previous == .recording, engine?.isRunning == false {
            settleInterruption()
            recovery.pause(at: now, waitForSystem: false)
            signalPause("engine_stopped", keepEngine: recovery.canRepairInput)
        }
        #endif
        recovery.check(at: now, lastFrame: writer.lastFrame)
        if recovery.phase == .recording {
            if previous == .checking {
                endSettlement()
                log(paused ? "recovered" : "first_input", "\(reason) pcm=1")
                if paused { log("recovery_level", "above_meter_floor=\(meter.take() > 0)") }
                paused = false
                changed(false)
                guard recovery.phase == .recording else { return }
                nextReminder = now
            }
            if now >= nextReminder {
                notice(after: 90, uncertain: true)
                nextReminder = now + .seconds(30)
            }
        } else if (recovery.phase == .retry || recovery.phase == .awaitingSystem)
                    && (previous == .checking || (previous == .recording && !paused)) {
            log("input_timeout", "no PCM for 4s")
            #if os(watchOS)
            settleInterruption()
            let keepEngine = recovery.canRepairInput && engine?.isRunning == true
            signalPause("input_timeout", keepEngine: keepEngine)
            #else
            signalPause("input_timeout")
            #endif
            if recovery.phase == .awaitingSystem {
                endSettlement()
                log("waiting_for_foreground", "no_input")
            }
        }
        let due = recovery.phase == .retry
        let state = applicationState
        if recovery.tryActivation(at: now, application: state) {
            if state == .background { log("background_attempt", "\(reason) #\(recovery.attempts)") }
            _ = meter.take()
            do {
                if let engine {
                    writer.sealInterruption()
                    engine.inputNode.removeTap(onBus: 0)
                    guard recovery.phase == .checking, self.engine === engine else { return }
                    let restart = !engine.isRunning
                    log("repair_input", restart ? "stopped engine" : "existing engine")
                    try installInput(on: engine)
                    if restart && recovery.phase == .checking && self.engine === engine {
                        try engine.start()
                    }
                } else {
                    try startEngine()
                }
                guard recovery.phase == .checking else { return }
                log("recover_check", "\(reason) #\(recovery.attempts)")
            } catch {
                guard recovery.phase == .checking else { return }
                detach()
                let failure = error as NSError
                let denialCodes: [AVAudioSession.ErrorCode] = [
                    .cannotStartRecording, .cannotStartPlaying, .cannotInterruptOthers, .insufficientPriority
                ]
                let denied = failure.domain == NSOSStatusErrorDomain && denialCodes.contains { $0.rawValue == failure.code }
                let permanent = failure.domain == NSOSStatusErrorDomain &&
                    failure.code == AVAudioSession.ErrorCode.missingEntitlement.rawValue
                recovery.failed(at: .now, backgroundDenied: denied, permanent: permanent)
                log("recover_failed", "\(reason) #\(recovery.attempts) \(failure.domain) \(failure.code)")
                if recovery.phase == .awaitingSystem {
                    endSettlement()
                    log("waiting_for_foreground", permanent ? "missing_entitlement" : "retry_limit")
                }
            }
        } else if due && recovery.phase == .awaitingSystem {
            endSettlement()
            log("waiting_for_foreground", reason)
        }
    }

    private func interrupted(_ detail: String) {
        log("interrupt_began", detail)
        pause("interruption", wait: true)
    }

    private func recommendation(_ allowed: Bool) {
        log("session_advice", "resume=\(allowed) phase=\(recovery.phase)")
        guard recovery.recommendation(allowed, at: .now) else { return }
        log("interrupt_ended", "resume=\(allowed)")
        if !allowed {
            endSettlement()
            signalPause("user_required")
            schedule()
        } else if recovery.phase == .retry {
            reason = "interruption_ended"
            tick()
        }
    }

    private func observe() {
        #if os(watchOS)
        listen(WKApplication.willEnterForegroundNotification, reading: { _ in () }) { capture, _ in
            guard capture.paused else { return }
            capture.log("watch_foreground", "enter phase=\(capture.recovery.phase)")
            capture.resume()
        }
        listen(WKApplication.didBecomeActiveNotification, reading: { _ in () }) { capture, _ in
            if capture.paused { capture.log("watch_foreground", "active phase=\(capture.recovery.phase)") }
            capture.resume()
        }
        #endif
        observers.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] note in
            guard let source = note.object as? AVAudioEngine else { return }
            let identity = ObjectIdentifier(source)
            Task { @MainActor in
                guard let self, let engine = self.engine, ObjectIdentifier(engine) == identity,
                      !engine.isRunning, self.recovery.phase != .off else { return }
                self.pause("config_change")
            }
        })
        listen(AVAudioSession.routeChangeNotification, reading: {
            $0.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        }) { capture, raw in
            guard let raw,
                  let route = AVAudioSession.RouteChangeReason(rawValue: raw),
                  route == .newDeviceAvailable || route == .oldDeviceUnavailable || route == .routeConfigurationChange
            else { return }
            capture.log("route_change", "reason=\(raw)")
            if (capture.recovery.phase == .recording || capture.recovery.phase == .checking),
               capture.engine?.isRunning == false {
                capture.pause("route_change")
            }
        }
        listen(AVAudioSession.mediaServicesWereResetNotification, reading: { _ in () }) { capture, _ in
            capture.log("media_services_reset", "user_required")
            capture.pause("media_services_reset", manual: true)
        }
        if #available(iOS 27, watchOS 27, *) {
            listen(AVAudioSession.didBecomeActiveNotification, reading: { _ in () }) { capture, _ in
                capture.log("session_active", "phase=\(capture.recovery.phase)")
                guard capture.recovery.canUseActivationNotice, capture.applicationState != .background else { return }
                capture.resume(from: .system, reason: "audio_session_active")
            }
            listen(AVAudioSession.didBecomeInactiveNotification, reading: {
                $0.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            }) { capture, info in
                capture.log("session_inactive", "source=\(info?.source.rawValue ?? -1) phase=\(capture.recovery.phase)")
                guard info?.source != .app else { return }
                capture.interrupted("source=\(info?.source.rawValue ?? -1)")
            }
            listen(AVAudioSession.resumptionRecommendationNotification, reading: {
                $0.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            }) { capture, info in
                switch info?.recommendation {
                case .shouldResume: capture.recommendation(true)
                case .shouldNotResume: capture.recommendation(false)
                default: capture.log("session_advice", "unknown phase=\(capture.recovery.phase)")
                }
            }
        } else {
            listen(AVAudioSession.interruptionNotification, reading: { note in
                (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                 note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt,
                 note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
            }) { capture, info in
                guard let raw = info.0,
                      let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if kind == .began {
                    let cause = info.1
                    capture.interrupted("reason=\(cause.map(String.init) ?? "unknown")")
                } else if kind == .ended, let flags = info.2 {
                    capture.recommendation(AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume))
                }
            }
        }
    }

    private func listen<Value: Sendable>(_ name: Notification.Name, reading: @escaping @Sendable (Notification) -> Value,
                                         _ handle: @escaping @MainActor @Sendable (AudioCapture, Value) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            let value = reading(note)
            MainActor.assumeIsolated {
                guard let self, self.recovery.phase != .off else { return }
                handle(self, value)
            }
        })
    }

    private func cancelNotice() {
        noticeRevision += 1
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [noticeID, followupID])
        center.removeDeliveredNotifications(withIdentifiers: [noticeID, followupID])
    }

    private func notice(after seconds: Double, uncertain: Bool) {
        let locale = InterfaceLanguage.current.locale
        let content = UNMutableNotificationContent()
        content.title = locale.ui(uncertain ? "Check your recording" : "Recording paused")
        content.body = locale.ui(uncertain ? "No recent microphone update. Open Jotto to check." : "Open Jotto to resume recording.")
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        if uncertain { center.removePendingNotificationRequests(withIdentifiers: [followupID]) }
        center.removeDeliveredNotifications(withIdentifiers: [noticeID, followupID])
        noticeRevision += 1
        enqueueNotice(content, id: noticeID, after: seconds, uncertain: uncertain)
        if !uncertain { enqueueNotice(content, id: followupID, after: 120, uncertain: false) }
    }

    private func enqueueNotice(_ content: UNNotificationContent, id: String, after seconds: Double, uncertain: Bool) {
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        let revision = noticeRevision
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            let code = (error as NSError?)?.code
            Task { @MainActor in
                guard let self, self.recovery.phase != .off else {
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
                    return
                }
                if id == self.followupID && !self.paused {
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
                }
                guard self.noticeRevision == revision else { return }
                if let code { self.log("notice_error", "\(code)") }
                else if !uncertain { self.log("paused_notice_scheduled", "\(Int(seconds))s") }
            }
        }
    }
}
#endif
