import AVFoundation
import Observation
import UserNotifications
import WatchKit
import WidgetKit

/// Background audio capture into rolling segments, with logging for
/// battery drain, interruptions and recovery (the Spike 0 log).
@MainActor @Observable
final class Recorder {
    /// One recorder per app, so App Intents (controls, Action Button) can reach it.
    static let shared = Recorder()

    enum State: String {
        case idle, starting, recording, interrupted
    }

    private(set) var state: State = .idle
    private(set) var startedAt: Date?
    private var sessionID: UUID?
    private(set) var segmentsWritten = 0
    private(set) var lastEvent = "—"
    /// Recent input levels, 0…1, newest last, for the level bars.
    private(set) var levels: [Float] = Array(repeating: 0, count: Recorder.levelCount)
    /// The recording that just ended, shown on the Saved screen.
    private(set) var justSaved: (length: TimeInterval, sentNow: Bool)?
    /// Highlights in this recording, moments and sections, made here or
    /// on the phone; and when the last moment was, for feedback.
    private(set) var marks = 0
    private(set) var lastMarkAt: Date?
    /// When the section being marked began, while one is open.
    private(set) var sectionStartedAt: Date?
    private var sectionLimitTask: Task<Void, Never>?
    /// A forgotten section ends by itself.
    static let sectionLimit: TimeInterval = 600

    static let levelCount = 30
    /// Shorter than this is taken for a mistake (as on the phone, `Pipeline.shortest`).
    static let shortest: TimeInterval = 3
    private let meter = LevelMeter()
    private var meterTask: Task<Void, Never>?
    /// The phone's Live screen is open on this recording and wants the
    /// levels, until then (it asks again every few seconds).
    @ObservationIgnored private var phoneWantsLevelsUntil: Date?
    @ObservationIgnored private var levelsForPhone: [Float] = []

    @ObservationIgnored private var capture: AudioCapture?
    private(set) var interruptedAt: Date?
    private(set) var pausedSeconds: TimeInterval = 0
    private(set) var failedToRecord = false
    private(set) var alertsDisabled = false
    private var writer: SegmentWriter?
    @ObservationIgnored private var lastStoppedID: UUID?
    private var batteryTask: Task<Void, Never>?
    private let log = SpikeLog.shared

    private var battery: Float { WKInterfaceDevice.current().batteryLevel }

    private init() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        updateFace()
    }

    // MARK: - Control

    /// Which recording is going, for the phone that asked to start one.
    var sessionInfo: [String: Any] {
        guard state != .idle, let sessionID, let startedAt else { return ["ok": false] }
        return ["ok": true, "session": sessionID.uuidString.lowercased(), "sessionStartedAt": startedAt.timeIntervalSince1970]
    }

    func toggle() {
        state == .idle ? start() : stop()
    }

    /// What the Action Button and the control do: start when idle, mark when recording.
    func primaryAction(source: String) {
        note("primary_action", "source=\(source) state=\(state.rawValue) app=\(WKApplication.shared().applicationState.rawValue)")
        if state == .idle { start() }
        else if state == .interrupted { resumeRecording() }
        else { mark(source: source) }
    }

    /// Marks this moment as a highlight without pausing the recording.
    func mark(source: String = "screen") {
        guard state == .recording, let sessionID, let startedAt else { return }
        let offset = Date.now.timeIntervalSince(startedAt)
        marks += 1
        lastMarkAt = .now
        WKInterfaceDevice.current().play(.click)
        WatchTransfer.shared.sendMark(session: sessionID, startedAt: startedAt, offset: offset)
        note("mark", "offset=\(Int(offset))s source=\(source)")
    }

    /// The [ ] button: the first press opens a section, the second ends it.
    func toggleSection() {
        if sectionStartedAt == nil { beginSection() } else { endSection(reason: "button") }
    }

    private func beginSection() {
        guard state == .recording, sessionID != nil else { return }
        sectionStartedAt = .now
        WKInterfaceDevice.current().play(.directionUp)
        note("section_begin")
        sectionLimitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.sectionLimit))
            guard !Task.isCancelled else { return }
            self?.endSection(reason: "limit")
        }
    }

    private func endSection(reason: String) {
        sectionLimitTask?.cancel()
        sectionLimitTask = nil
        guard let begin = sectionStartedAt, let sessionID, let startedAt else { return }
        sectionStartedAt = nil
        // Stopping has its own haptic.
        if reason != "stop" { WKInterfaceDevice.current().play(.directionDown) }
        let start = begin.timeIntervalSince(startedAt)
        let end = Date.now.timeIntervalSince(startedAt)
        marks += 1
        WatchTransfer.shared.sendSection(session: sessionID, startedAt: startedAt, start: start, end: end)
        note("section_end", "start=\(Int(start))s end=\(Int(end))s reason=\(reason)")
    }

    func start() {
        start(sessionID: UUID())
    }

    func start(sessionID: UUID) {
        guard state == .idle else { return }
        guard !ProfileReceipt.Hold.active() else {
            WKInterfaceDevice.current().play(.failure)
            note("renewal_start_deferred")
            return
        }
        WatchTransfer.shared.invalidateStartOffer()
        failedToRecord = false
        let directory = URL.documentsDirectory.appending(path: "Segments")
        let startedAt = Date.now
        let writer = SegmentWriter(
            directory: directory,
            sessionID: sessionID,
            startedAt: startedAt,
            onSegmentClosed: { [weak self] segment in
                DispatchQueue.main.async {
                    if self?.sessionID == sessionID { self?.segmentsWritten = segment.index + 1 }
                    WatchTransfer.shared.sendSegment(segment, session: sessionID, sessionStartedAt: startedAt)
                }
            },
            onError: { [weak self] message in
                SpikeLog.shared.log("writer_error", message)
                DispatchQueue.main.async {
                    if self?.sessionID == sessionID {
                        self?.failedToRecord = true
                        self?.stop()
                        WKInterfaceDevice.current().play(.failure)
                    }
                }
            }
        )

        let capture = AudioCapture(writer: writer, meter: meter, log: { [weak self] event, detail in
            self?.note(event, "\(detail) app=\(WKApplication.shared().applicationState.rawValue)")
        }, changed: { [weak self] paused in
            guard let self, self.sessionID == sessionID else { return }
            let wasPaused = self.state == .interrupted
            if paused {
                self.interruptedAt = .now
                self.state = .interrupted
                self.endSection(reason: "interrupted")
                self.meterTask?.cancel()
                self.levels = Array(repeating: 0, count: Self.levelCount)
                WKInterfaceDevice.current().play(.failure)
            } else {
                if let since = self.interruptedAt { self.pausedSeconds += max(0, Date.now.timeIntervalSince(since)) }
                self.interruptedAt = nil
                self.state = .recording
                self.startMetering()
                WKInterfaceDevice.current().play(wasPaused ? .success : .start)
            }
            if paused || wasPaused {
                WatchTransfer.shared.sendCaptureState(session: sessionID, startedAt: startedAt, paused: paused)
            }
            self.updateFace()
        })
        do { try capture.start() } catch {
            capture.stop()
            failedToRecord = true
            note("session_error", error.localizedDescription)
            WKInterfaceDevice.current().play(.failure)
            try? AVAudioSession.sharedInstance().setActive(false)
            return
        }
        self.writer = writer
        self.capture = capture
        state = .starting
        pausedSeconds = 0
        interruptedAt = nil
        self.startedAt = startedAt
        self.sessionID = sessionID
        lastStoppedID = nil
        segmentsWritten = 0
        marks = 0
        lastMarkAt = nil
        sectionStartedAt = nil
        justSaved = nil
        // Needed for the "tap to keep recording" notice after a call.
        // (Skipped for simulator screenshots, where the prompt would cover the screen.)
        if ProcessInfo.processInfo.environment["JOTTO_AUTOSTART"] == nil {
            Task { [weak self] in
                let center = UNUserNotificationCenter.current()
                let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
                await self?.checkAlerts()
                guard let self, self.sessionID == sessionID else { return }
                self.note("notice_permission", granted && !self.alertsDisabled ? "granted" : "unavailable")
                if granted && !self.alertsDisabled { self.capture?.refreshAlerts() }
            }
        }
        WatchTransfer.shared.sendStart(session: sessionID, startedAt: startedAt)
        updateFace()
        note("start", sessionID.uuidString)
        startBatteryLogging()
    }

    func stop() {
        guard state != .idle, let sessionID, let startedAt, let writer else { return }
        WatchTransfer.shared.holdUntilSent(sessionID)
        endSection(reason: "stop")
        capture?.stop()
        capture = nil
        let endedAt = Date.now
        let recorded = max(0, (interruptedAt ?? endedAt).timeIntervalSince(startedAt) - pausedSeconds)
        let didFail = failedToRecord
        self.writer = nil
        lastStoppedID = sessionID
        writer.finish { [weak self] segmentCount in
            defer { WatchTransfer.shared.finishedEnqueuing(sessionID) }
            WatchTransfer.shared.sendFinish(
                session: sessionID, startedAt: startedAt, endedAt: endedAt, segmentCount: segmentCount
            )
            if let snapshot = SpikeLog.shared.snapshot() {
                WatchTransfer.shared.send(snapshot, kind: "log")
            }
            if self?.lastStoppedID == sessionID { self?.segmentsWritten = segmentCount }
            let length = recorded
            if length >= Self.shortest, segmentCount > 0 {
                History.shared.add(startedAt: startedAt, length: length)
                if !didFail && self?.lastStoppedID == sessionID {
                    self?.justSaved = (length, WatchTransfer.shared.isPhoneReachable)
                }
                self?.updateFace()
            }
        }
        WKInterfaceDevice.current().play(.stop)
        meterTask?.cancel()
        levels = Array(repeating: 0, count: Self.levelCount)
        phoneWantsLevelsUntil = nil
        levelsForPhone = []
        self.sessionID = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        batteryTask?.cancel()
        batteryTask = nil
        state = .idle
        self.startedAt = nil
        updateFace()
        note("stop")
    }

    /// Held the dot on the phone's Live screen. Only for the recording
    /// still going, so a late message can't stop a new one.
    func stopFromPhone(session: String) {
        guard state != .idle, sessionID?.uuidString.lowercased() == session.lowercased() else {
            note("phone_stop_ignored", session)
            return
        }
        note("phone_stop")
        stop()
    }

    /// Marked on the phone's Live screen: counts here too, and a moment
    /// flashes the star as if pressed.
    func markedOnPhone(session: String, section: Bool) {
        guard state != .idle, sessionID?.uuidString.lowercased() == session.lowercased() else { return }
        marks += 1
        if !section {
            lastMarkAt = .now
            WKInterfaceDevice.current().play(.click)
        }
        note("phone_mark", section ? "section" : "moment")
    }

    #if DEBUG
    static let fakeLevels = ProcessInfo.processInfo.environment["JOTTO_FAKE_LEVELS"] != nil

    /// Simulator screenshots: the recording as if it began `seconds` ago.
    func backdate(_ seconds: TimeInterval) {
        startedAt = startedAt?.addingTimeInterval(-seconds)
    }
    #endif

    /// The phone's Live screen is showing this recording: send it the
    /// levels for a while, so its strip moves with the voice here.
    func phoneWantsLevels(session: String) {
        guard state != .idle, sessionID?.uuidString.lowercased() == session.lowercased() else { return }
        phoneWantsLevelsUntil = .now.addingTimeInterval(12)
    }

    /// Three at a time (three tenths of a second), only while asked.
    private func passToPhone(_ level: Float) {
        guard let until = phoneWantsLevelsUntil, until > .now, let sessionID else {
            levelsForPhone = []
            return
        }
        levelsForPhone.append(level)
        guard levelsForPhone.count >= 3 else { return }
        WatchTransfer.sendLevels(levelsForPhone, session: sessionID.uuidString.lowercased())
        levelsForPhone = []
    }

    /// The watch-face complication: recording or not, and today's line.
    func updateFace() {
        let today = History.shared.today
        WatchFace.save(.init(recordingSince: state == .recording ? startedAt?.addingTimeInterval(pausedSeconds) : nil,
                             todayCount: today.count, todaySeconds: today.map(\.length).reduce(0, +)))
        WidgetCenter.shared.reloadTimelines(ofKind: WatchFace.kind)
    }

    func dismissSaved() {
        justSaved = nil
    }

    // MARK: - Engine

    /// Samples the meter ten times a second while recording.
    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                var level = self.meter.take()
                #if DEBUG
                // Store screenshots: speech-like bars without anyone speaking (`JOTTO_FAKE_LEVELS=1`).
                if Self.fakeLevels { level = Float.random(in: 0.25...0.95) * (Bool.random() ? 1 : 0.55) }
                #endif
                self.levels.removeFirst()
                self.levels.append(level)
                self.passToPhone(level)
            }
        }
    }

    func resumeIfInterrupted() {
        capture?.resume()
        Task { await checkAlerts() }
    }

    func checkAlerts() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let disabled = settings.authorizationStatus == .denied ||
            (settings.authorizationStatus != .notDetermined && settings.alertSetting == .disabled)
        if alertsDisabled && !disabled { capture?.refreshAlerts() }
        alertsDisabled = disabled
    }

    func resumeRecording() {
        guard state == .interrupted else { return }
        capture?.resume(user: true)
    }

    private func startBatteryLogging() {
        batteryTask?.cancel()
        batteryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, !Task.isCancelled else { return }
                let elapsed = Int(Date.now.timeIntervalSince(self.startedAt ?? .now))
                let appState = WKApplication.shared().applicationState.rawValue
                self.log.log("tick", battery: self.battery, "elapsed=\(elapsed)s segments=\(self.segmentsWritten) state=\(self.state.rawValue) app=\(appState) \(WatchTransfer.shared.linkNote)")
                WatchTransfer.shared.wakeIfWanted()
            }
        }
    }

    func lifecycle(_ phase: String) {
        log.log("lifecycle", battery: battery, phase)
    }

    private func note(_ event: String, _ detail: String = "") {
        lastEvent = event
        log.log(event, battery: battery, detail)
    }
}

/// Recordings for the "4 today · 3 h 18" line: the phone's list (so ones
/// deleted there go), plus ones made here that the phone may not have yet.
@MainActor @Observable
final class History {
    static let shared = History()
    private let key = "history"
    private let phoneKey = "historyFromPhone"

    struct Item: Codable {
        let startedAt: Date
        let length: TimeInterval
    }

    private struct FromPhone: Codable {
        var items: [Item]
        var at: Date
    }

    /// Made on this watch, the last week.
    private var items: [Item]
    private var phone: FromPhone?

    private init() {
        let defaults = UserDefaults.standard
        items = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
        phone = defaults.data(forKey: phoneKey).flatMap { try? JSONDecoder().decode(FromPhone.self, from: $0) }
    }

    func add(startedAt: Date, length: TimeInterval) {
        let weekAgo = Date.now.addingTimeInterval(-7 * 86400)
        items = items.filter { $0.startedAt > weekAgo } + [Item(startedAt: startedAt, length: length)]
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: key)
    }

    /// The phone's list, read from its application context.
    nonisolated static func parse(_ context: [String: Any]) -> (items: [Item], at: Date)? {
        guard let raw = context["history"] as? [[String: Double]], let at = context["at"] as? Double else { return nil }
        let list = raw.compactMap { d -> Item? in
            guard let s = d["startedAt"], let l = d["length"] else { return nil }
            return Item(startedAt: Date(timeIntervalSince1970: s), length: l)
        }
        return (list, Date(timeIntervalSince1970: at))
    }

    func phoneSent(_ sent: (items: [Item], at: Date)?) {
        guard let sent else { return }
        phone = FromPhone(items: sent.items, at: sent.at)
        UserDefaults.standard.set(try? JSONEncoder().encode(phone), forKey: phoneKey)
        Recorder.shared.updateFace()
    }

    var today: [Item] {
        var all = items
        if let phone {
            // Ours that ended before the phone's list and aren't on it were deleted there.
            let known = phone.items.map(\.startedAt.timeIntervalSince1970)
            let ours = items.filter { item in
                !known.contains { abs($0 - item.startedAt.timeIntervalSince1970) < 2 }
                    && item.startedAt.addingTimeInterval(item.length) > phone.at.addingTimeInterval(-60)
            }
            all = phone.items + ours
        }
        return all.filter { Calendar.current.isDateInToday($0.startedAt) }
    }
}
