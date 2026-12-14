import Foundation
import Observation
import UIKit
import WatchConnectivity

private struct WatchCapture: Codable {
    let session: String
    let startedAt: Date
    var sequence = 0
    var paused = false
    var finished = false

    func supersedes(_ previous: Self?) -> Bool {
        guard let previous else { return true }
        guard previous.session == session else { return startedAt > previous.startedAt }
        return startedAt == previous.startedAt && !previous.finished && (finished || sequence > previous.sequence)
    }
}

/// Receives everything the watch sends. Recording segments go to
/// Documents/Sessions for playback and transcription; anything else (spike
/// logs, segments without session info) lands in Documents/From watch.
@MainActor @Observable
final class Inbox: NSObject {
    static let shared = Inbox()

    struct Item: Identifiable, Hashable {
        let url: URL
        let size: Int
        let date: Date
        var id: URL { url }
        var isAudio: Bool { url.pathExtension == "m4a" }
    }

    private(set) var items: [Item] = []
    private(set) var watchStatus = "connecting…"
    private var watchCapture = UserDefaults.standard.data(forKey: "lastWatchCapture").flatMap {
        try? PropertyListDecoder().decode(WatchCapture.self, from: $0)
    }
    @ObservationIgnored private var deferredAcknowledgements: [String: WatchAudioSegment] = [:]
    @ObservationIgnored private var renewalCheck: (ticket: String, reply: CheckedContinuation<Data?, Never>)?
    @ObservationIgnored private var checkingForRenewal = false
    @ObservationIgnored private var lastLoggedReceipt: String?

    /// Whether there's a watch to record on, and jotto on it. Unknown until
    /// the session has activated; follows pairing and installs after that.
    enum WatchApp { case unknown, noWatch, notInstalled, installed }
    private(set) var watchApp = WatchApp.unknown

    /// Not Documents/Inbox: that one belongs to the system (files handed
    /// to the app, WatchConnectivity's own store), and an app can't write
    /// there on a device, so the log and the watch's files never landed.
    nonisolated static let directory = URL.documentsDirectory.appending(path: "From watch")

    private override init() {
        super.init()
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        reload()
        guard WCSession.isSupported() else {
            watchStatus = "WatchConnectivity unsupported"
            return
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func reload() {
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey]
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: Self.directory, includingPropertiesForKeys: keys, options: .skipsHiddenFiles
        )) ?? []
        items = urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return Item(url: url, size: values?.fileSize ?? 0, date: values?.creationDate ?? .distantPast)
        }
        .sorted { $0.date > $1.date }
    }

    func delete(_ item: Item) {
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }

    func isWatchPaused(_ id: String) -> Bool {
        guard let watchCapture, watchCapture.session == id, watchCapture.paused,
              !LocalStore.shared.isDeleted(id) else { return false }
        let recording = LocalStore.shared.recordings[id]
        return recording?.onPhone != true && recording?.watchFinished != true
    }

    func signingReceipt() throws -> String {
        guard WCSession.isSupported() else { throw ProfileReceipt.Failure.missing }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let watchData = session.receivedApplicationContext[ProfileReceipt.key] as? Data else {
            throw ProfileReceipt.Failure.missing
        }
        return try ProfileReceipt.combined(phone: ProfileReceipt.pair(at: Bundle.main.bundleURL, watchSide: false),
                                           watchData: watchData)
    }

    private func checkIdle() throws {
        let session = WCSession.default
        guard UIApplication.shared.isProtectedDataAvailable, !ProfileReceipt.Hold.active(),
              session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              RecordStarter.idleForRenewal, unresolvedStart == nil, watchCapture?.finished != false,
              !Pipeline.shared.running, !Pipeline.shared.hasLiveRecording, !Pipeline.shared.partsComing,
              deferredAcknowledgements.isEmpty, session.outstandingUserInfoTransfers.isEmpty,
              session.outstandingFileTransfers.isEmpty, try NASBackup.store.isIdleForRenewal() else {
            throw ProfileReceipt.Failure.busy
        }
    }

    private func finishRenewalCheck(ticket: String, data: Data?) {
        guard let current = renewalCheck, current.ticket == ticket else { return }
        renewalCheck = nil
        current.reply.resume(returning: data)
    }

    func renewalProof() async throws -> String {
        guard WCSession.isSupported(), !checkingForRenewal else { throw ProfileReceipt.Failure.busy }
        checkingForRenewal = true
        defer { checkingForRenewal = false }
        let started = Date.now
        let session = WCSession.default
        try checkIdle()
        try Task.checkCancellation()
        let ticket = UUID().uuidString
        let reachable = session.isReachable
        let data: Data?
        if reachable, let reply = await Self.request(["kind": ProfileReceipt.idleRequest, "ticket": ticket,
                                                      "idleIssued": started], timeout: 1) {
            guard reply["ticket"] as? String == ticket else { throw ProfileReceipt.Failure.busy }
            data = reply["idleProfiles"] as? Data
        } else {
            try Task.checkCancellation()
            try checkIdle()
            guard renewalCheck == nil else { throw ProfileReceipt.Failure.busy }
            if reachable { PhoneLog.shared.note("renewal_status_retry") }
            var context = session.applicationContext
            context[ProfileReceipt.idleRequest] = ticket
            context["idleIssued"] = started
            try session.updateApplicationContext(context)
            data = await withCheckedContinuation { reply in
                renewalCheck = (ticket, reply)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(reachable ? 7500 : 8000))
                    self.finishRenewalCheck(ticket: ticket, data: nil)
                }
            }
        }
        try Task.checkCancellation()
        guard let data, data.count <= 1024,
              let reservation = try? JSONDecoder().decode(ProfileReceipt.Reservation.self, from: data) else {
            throw ProfileReceipt.Failure.busy
        }
        try checkIdle()
        let phone = try ProfileReceipt.pair(at: Bundle.main.bundleURL, watchSide: false)
        let now = Date.now
        let proof = try ProfileReceipt.idleProof(phone: phone, reservation: reservation, ticket: ticket, started: started, now: now)
        ProfileReceipt.Hold.begin(at: min(now, reservation.issued))
        return proof
    }

    private func matchesWatch(_ id: String, startedAt: Date) -> Bool {
        guard UUID(uuidString: id) != nil, startedAt.timeIntervalSince1970.isFinite,
              !LocalStore.shared.isDeleted(id) else { return false }
        if watchCapture?.session == id, watchCapture?.startedAt != startedAt { return false }
        if let recording = LocalStore.shared.recordings[id] {
            return recording.startedAt == startedAt && recording.onPhone != true && recording.phoneFinished != true
                && recording.watchFinished != true && recording.imported == nil
        }
        return Library.shared.local[id].map { $0.startedAt == startedAt } ?? true
    }

    private func remember(_ state: WatchCapture) {
        guard state.supersedes(watchCapture) else { return }
        let previous = watchCapture
        watchCapture = state
        if let data = try? PropertyListEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: "lastWatchCapture")
        }
        LiveActivities.shared.update(state.session)
        if let previous, previous.paused, previous.session != state.session {
            Notifier.shared.clearWatchPause(previous.session)
        }
        if state.paused {
            if previous?.session != state.session || previous?.paused != true {
                Notifier.shared.watchPaused(state.session)
            }
        } else if state.sequence > 0 || state.finished {
            Notifier.shared.clearWatchPause(state.session)
        }
    }

    private func watchStarted(_ id: String, at startedAt: Date) {
        guard matchesWatch(id, startedAt: startedAt) else { return }
        remember(WatchCapture(session: id, startedAt: startedAt))
        Library.shared.watchStarted(id, at: startedAt)
        Pipeline.shared.started(id, at: startedAt)
    }

    private func captureChanged(_ state: WatchCapture) {
        guard state.supersedes(watchCapture), matchesWatch(state.session, startedAt: state.startedAt) else { return }
        remember(state)
        if LocalStore.shared.recordings[state.session] == nil {
            watchStarted(state.session, at: state.startedAt)
        } else {
            Pipeline.shared.watchCaptureChanged(state.session, startedAt: state.startedAt)
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    func simulateCapture(_ id: String, startedAt: Date, sequence: Int, paused: Bool) {
        captureChanged(WatchCapture(session: id, startedAt: startedAt, sequence: sequence, paused: paused))
    }
    #endif

    /// Asks the watch to stop this recording: right away if its app is
    /// reachable, else queued for when it next runs. False if there's no
    /// watch to ask.
    @discardableResult
    func askWatchToStop(_ session: String) -> Bool {
        tellWatch(["kind": "stop", "session": session])
    }

    private struct UnconfirmedStart: LocalizedError {
        var errorDescription: String? {
            InterfaceLanguage.current.locale.ui("Check whether your Apple Watch is recording before trying again.")
        }
    }

    private var unresolvedStart: String? {
        get { UserDefaults.standard.string(forKey: "unresolvedWatchStart") }
        set { UserDefaults.standard.set(newValue, forKey: "unresolvedWatchStart") }
    }

    private func reconcileStart(_ ticket: String, reachable: Bool) async throws -> String? {
        if LocalStore.shared.recordings[ticket]?.watchFinished == true ||
            (watchCapture?.session == ticket && watchCapture?.finished == true) {
            unresolvedStart = nil
            return nil
        }
        guard reachable, let response = await Self.request(["kind": "resolveStart", "ticket": ticket], timeout: 2),
              response["ticket"] as? String == ticket else { throw UnconfirmedStart() }
        let current = try acceptWatchSession(response)
        guard current != nil || response["idle"] as? Bool == true else { throw UnconfirmedStart() }
        unresolvedStart = nil
        return current
    }

    private func acceptWatchSession(_ reply: [String: Any]) throws -> String? {
        guard let id = reply["session"] as? String else { return nil }
        guard reply["ok"] as? Bool == true, let timestamp = reply["sessionStartedAt"] as? Double,
              timestamp.isFinite else { throw UnconfirmedStart() }
        let started = Date(timeIntervalSince1970: timestamp)
        guard matchesWatch(id, startedAt: started) else { throw UnconfirmedStart() }
        if let current = watchCapture, current.session != id, current.startedAt >= started {
            throw UnconfirmedStart()
        }
        watchStarted(id, at: started)
        return id
    }

    func askWatchToStart() async throws -> (id: String, created: Bool)? {
        let reachable = WCSession.isSupported() && WCSession.default.activationState == .activated
            && WCSession.default.isPaired && WCSession.default.isWatchAppInstalled && WCSession.default.isReachable
        if let ticket = unresolvedStart {
            return try await reconcileStart(ticket, reachable: reachable).map { ($0, false) }
        }
        guard reachable else { return nil }
        PhoneLog.shared.note("ask_watch_start")
        let deadline = ContinuousClock.now + .seconds(4)
        guard let offer = await Self.request(["kind": "prepareStart"], timeout: 2) else { return nil }
        if let active = try acceptWatchSession(offer) { return (active, false) }
        guard let ticket = offer["ticket"] as? String, UUID(uuidString: ticket) != nil,
              WCSession.default.isReachable else { return nil }
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard timeout > 0 else { return nil }
        unresolvedStart = ticket
        for kind in ["commitStart", "resolveStart"] {
            if let result = await Self.request(["kind": kind, "ticket": ticket], timeout: kind == "commitStart" ? timeout : 2),
               result["ticket"] as? String == ticket {
                if let active = try acceptWatchSession(result) {
                    unresolvedStart = nil
                    return (active, active == ticket)
                }
                if result["idle"] as? Bool == true {
                    unresolvedStart = nil
                    if result["superseded"] as? Bool == true { throw UnconfirmedStart() }
                    return nil
                }
            }
            if let current = watchCapture, current.session == ticket, !current.finished,
               matchesWatch(ticket, startedAt: current.startedAt) {
                unresolvedStart = nil
                return (ticket, true)
            }
        }
        PhoneLog.shared.note("watch_start_unconfirmed")
        throw UnconfirmedStart()
    }

    /// A live message with its reply, or nil on error or after `timeout`.
    nonisolated private static func request(_ message: [String: Any], timeout: TimeInterval) async -> [String: Any]? {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        struct Reply: @unchecked Sendable { let value: [String: Any]? }
        let once = Once()
        let reply: Reply = await withCheckedContinuation { continuation in
            WCSession.default.sendMessage(message, replyHandler: { @Sendable value in
                if once.claim() { continuation.resume(returning: Reply(value: value)) }
            }, errorHandler: { @Sendable _ in
                if once.claim() { continuation.resume(returning: Reply(value: nil)) }
            })
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.claim() { continuation.resume(returning: Reply(value: nil)) }
            }
        }
        return reply.value
    }

    /// The Live screen is open on a recording the watch is making: ask it
    /// to send its levels for a while (asked again every few seconds while
    /// the screen stays open). Only when it's in reach right now; nothing
    /// is queued.
    func askWatchForLevels(_ session: String) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isReachable else { return }
        Self.sendNow(["kind": "levels", "session": session])
    }

    nonisolated private static func sendNow(_ message: [String: Any]) {
        WCSession.default.sendMessage(message, replyHandler: nil, errorHandler: nil)
    }

    /// A mark or section made on the phone's Live screen, so the watch's
    /// count includes it.
    func tellWatchMarked(_ session: String, section: Bool) {
        tellWatch(["kind": section ? "section" : "mark", "session": session])
    }

    /// A live message when the watch app is reachable (with a reply, so a
    /// failure is known), else queued user info. The watch handles both.
    @discardableResult
    private func tellWatch(_ message: [String: String]) -> Bool {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isPaired, WCSession.default.isWatchAppInstalled else { return false }
        let kind = message["kind"] ?? "?"
        PhoneLog.shared.note("tell_watch", "\(kind) reachable=\(WCSession.default.isReachable)")
        Self.send(message, kind: kind)
        return true
    }

    /// Built outside the main actor: WatchConnectivity calls the reply and
    /// error handlers on its own queue, and a closure written in a
    /// main-actor method inherits that isolation, which Swift 6 traps on
    /// (the crash on Mark, Section and stop in build 202611120345).
    nonisolated private static func send(_ message: [String: String], kind: String) {
        let session = WCSession.default
        guard session.isReachable else {
            session.transferUserInfo(message)
            return
        }
        session.sendMessage(message, replyHandler: { @Sendable _ in
            PhoneLog.shared.later("tell_watch_ok", kind)
        }, errorHandler: { @Sendable error in
            PhoneLog.shared.later("tell_watch_failed", "\(kind) \(error.localizedDescription)")
            WCSession.default.transferUserInfo(message)
        })
    }

    /// Tells the watch which recordings the phone has from the last week,
    /// so its "2 today · 4 min" line drops ones deleted here. The latest
    /// context replaces any earlier one still on its way.
    func syncHistory() {
        if let watchCapture, watchCapture.paused, LocalStore.shared.isDeleted(watchCapture.session) {
            Notifier.shared.clearWatchPause(watchCapture.session)
        }
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isPaired, WCSession.default.isWatchAppInstalled else { return }
        let weekAgo = Date.now.addingTimeInterval(-7 * 86_400)
        let items: [[String: Double]] = LocalStore.shared.recordings.values.compactMap { r in
            guard r.startedAt > weekAgo, let ended = r.endedAt else { return nil }
            return ["startedAt": r.startedAt.timeIntervalSince1970, "length": ended.timeIntervalSince(r.startedAt)]
        }
        do {
            var context = WCSession.default.applicationContext
            context["history"] = items
            context["at"] = Date.now.timeIntervalSince1970
            if renewalCheck == nil {
                context[ProfileReceipt.idleRequest] = nil
                context["idleIssued"] = nil
            }
            try WCSession.default.updateApplicationContext(context)
        } catch {
            PhoneLog.shared.note("history_sync_failed", error.localizedDescription)
        }
    }
}

extension Inbox: WCSessionDelegate {
    private func noteSigningReceipt() {
        guard let receipt = try? signingReceipt(), receipt != lastLoggedReceipt else { return }
        lastLoggedReceipt = receipt
        PhoneLog.shared.note("watch_profiles", "received")
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let ticket = applicationContext[ProfileReceipt.idleRequest] as? String {
            let data = applicationContext["idleProfiles"] as? Data
            Task { @MainActor in self.finishRenewalCheck(ticket: ticket, data: data) }
        }
        guard let data = applicationContext[ProfileReceipt.key] as? Data else { return }
        Task { @MainActor in
            for _ in 0..<10 {
                let link = WCSession.default
                if link.activationState == .activated, link.isPaired, link.isWatchAppInstalled,
                   link.receivedApplicationContext[ProfileReceipt.key] as? Data == data {
                    self.noteSigningReceipt()
                    return
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            self.noteSigningReceipt()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let status = error?.localizedDescription
            ?? (session.isPaired ? (session.isWatchAppInstalled ? "watch app installed" : "watch app not installed") : "no paired watch")
        let app = Self.watchApp(session, activated: activationState == .activated)
        Task { @MainActor in
            self.watchStatus = status
            self.watchApp = app
            if activationState == .activated {
                self.noteSigningReceipt()
                let pending = self.deferredAcknowledgements
                self.deferredAcknowledgements.removeAll()
                for part in pending.values { self.acknowledgeWatch(part) }
            }
            self.syncHistory()
        }
    }

    /// A watch was paired or unpaired, or jotto installed on it or removed.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let app = Self.watchApp(session, activated: session.activationState == .activated)
        Task { @MainActor in
            self.watchApp = app
            if app == .installed { self.noteSigningReceipt() }
            else { self.lastLoggedReceipt = nil }
        }
    }

    private nonisolated static func watchApp(_ session: WCSession, activated: Bool) -> WatchApp {
        guard activated else { return .unknown }
        return session.isPaired ? (session.isWatchAppInstalled ? .installed : .notInstalled) : .noWatch
    }

    /// The file is deleted when this returns, so move it synchronously.
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        receiveWatchFile(file.fileURL, metadata: file.metadata ?? [:], receivedAt: .now)
    }

    nonisolated static func receivePhoneSegment(_ segment: ClosedSegment, session: String, startedAt: Date) {
        guard let identity = NASBackupSegmentID(recording: session, index: segment.index),
              segment.endedAt > segment.startedAt else {
            Task { @MainActor in NASBackup.shared.reportCaptureFailure() }
            return
        }
        let delivery = WatchAudioSegment(
            session: session, identity: identity, sessionStartedAt: startedAt,
            offset: max(0, segment.startedAt.timeIntervalSince(startedAt)),
            duration: segment.endedAt.timeIntervalSince(segment.startedAt),
            closedAt: segment.endedAt, onPhone: true
        )
        do {
            guard let arrival = try NASBackup.store.receive(segment.url, delivery: delivery, at: .now) else { return }
            if arrival.awaitingRegistration {
                try? FileManager.default.removeItem(at: segment.url)
            }
            Task { @MainActor in
                Inbox.shared.apply(arrival)
                NASBackup.shared.resume()
            }
        } catch {
            PhoneLog.shared.later("phone_segment_capture_failed", "\(segment.index)")
            Task { @MainActor in NASBackup.shared.reportCaptureFailure() }
        }
    }

    nonisolated func receiveWatchFile(_ file: URL, metadata meta: [String: Any], receivedAt: Date) {
        PhoneLog.shared.later("wc_file", "kind=\(meta["kind"] as? String ?? "?") index=\(meta["index"] as? Int ?? -1)")
        if let segment = WatchAudioSegment(meta) {
            do {
                let arrival = try NASBackup.store.receive(file, delivery: segment, at: receivedAt)
                Task { @MainActor in
                    if let arrival { self.apply(arrival) }
                    else { self.acknowledgeWatch(segment) }
                    NASBackup.shared.resume()
                }
            } catch {
                PhoneLog.shared.later("wc_file_move_failed", error.localizedDescription)
                Task { @MainActor in NASBackup.shared.reportCaptureFailure() }
            }
            return
        }

        // The watch's log comes whole after every recording: keep the
        // latest only, where every copy used to pile up.
        let isLog = meta["kind"] as? String == "log"
        let name = isLog ? "watch-log.csv" : (meta["name"] as? String) ?? file.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return }
        let destination = Self.directory.appending(path: name)
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.moveItem(at: file, to: destination)
        if isLog { Self.removeOldWatchLogs() }
        Task { @MainActor in self.reload() }
    }

    private func acknowledgeWatch(_ part: WatchAudioSegment) {
        guard part.onPhone != true, let digest = part.watchDigest, digest.count == 32, WCSession.isSupported() else { return }
        if !LocalStore.shared.isDeleted(part.session) {
            guard let recording = LocalStore.shared.recordings[part.session], recording.onPhone != true,
                  recording.startedAt == part.sessionStartedAt, recording.segments[part.index] != nil else { return }
        }
        guard WCSession.default.activationState == .activated else {
            deferredAcknowledgements[part.identity.storageID] = part
            return
        }
        WCSession.default.transferUserInfo(["kind": "stored", "session": part.session,
                                            "index": part.index, "audioDigest": digest])
    }

    /// Resume a handoff interrupted after WatchConnectivity supplied the bytes
    /// and before its segment metadata was saved in the recording library.
    func recoverWatchFiles() {
        do {
            let recovery = try NASBackup.store.recoverDeliveries()
            for arrival in recovery.arrivals { apply(arrival) }
            if recovery.failed { NASBackup.shared.reportCaptureFailure() }
        } catch {
            NASBackup.shared.reportCaptureFailure()
        }
    }

    private func apply(_ arrival: NASBackupStore.Arrival) {
        let part = arrival.delivery
        if LocalStore.shared.isDeleted(part.session) {
            do {
                try NASBackup.store.registered(part, discardedByUser: true)
                acknowledgeWatch(part)
            }
            catch { NASBackup.shared.reportCaptureFailure() }
            return
        }
        if arrival.captureFailed { NASBackup.shared.reportCaptureFailure() }
        if part.onPhone != true, matchesWatch(part.session, startedAt: part.sessionStartedAt) {
            remember(WatchCapture(session: part.session, startedAt: part.sessionStartedAt))
        }
        Library.shared.watchSent(part.session, startedAt: part.sessionStartedAt, index: part.index)
        let saved = Pipeline.shared.segmentArrived(
            part.session, startedAt: part.sessionStartedAt, index: part.index,
            offset: part.offset, duration: part.duration, protectAudio: arrival.captureFailed, onPhone: part.onPhone == true
        )
        guard saved, let recording = LocalStore.shared.recordings[part.session] else {
            NASBackup.shared.reportCaptureFailure()
            return
        }
        do {
            try LocalStore.shared.confirmSaved(recording)
            if arrival.awaitingRegistration { try NASBackup.store.registered(part) }
            acknowledgeWatch(part)
        } catch { NASBackup.shared.reportCaptureFailure() }
    }

    func recordingFinished(_ id: String, startedAt: Date, endedAt: Date, segmentCount: Int) {
        guard matchesWatch(id, startedAt: startedAt),
              endedAt.timeIntervalSince1970.isFinite, endedAt >= startedAt,
              (0...Int(Int32.max)).contains(segmentCount) else { return }
        remember(WatchCapture(session: id, startedAt: startedAt, finished: true))
        Library.shared.watchFinished(id, startedAt: startedAt, endedAt: endedAt, segmentCount: segmentCount)
        Pipeline.shared.finished(id, startedAt: startedAt, endedAt: endedAt, segmentCount: segmentCount, fromWatch: true)
    }

    /// Copies kept from before, named spike-log-<time>.csv; each was the
    /// whole log at the time, so the latest has everything they had.
    nonisolated private static func removeOldWatchLogs() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix("spike-log-") && name.hasSuffix(".csv") {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        receiveInfo(userInfo)
    }

    nonisolated private func receiveInfo(_ userInfo: [String: Any]) {
        let offset = (userInfo["offset"] as? Double).map { " offset=\(Int($0))s" } ?? ""
        PhoneLog.shared.later("wc_info", "kind=\(userInfo["kind"] as? String ?? "?")\(offset)")
        guard let id = userInfo["session"] as? String,
              let started = (userInfo["sessionStartedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
        else { return }
        switch userInfo["kind"] as? String {
        case "start":
            Task { @MainActor in self.watchStarted(id, at: started) }
        case "captureState":
            guard let sequence = userInfo["stateSequence"] as? Int, sequence > 0,
                  let paused = userInfo["paused"] as? Bool else { return }
            let state = WatchCapture(session: id.lowercased(), startedAt: started, sequence: sequence, paused: paused)
            Task { @MainActor in self.captureChanged(state) }
        case "mark":
            guard let offset = userInfo["offset"] as? Double else { return }
            Task { @MainActor in
                Pipeline.shared.marked(id, startedAt: started, offset: offset)
            }
        case "section":
            guard let start = userInfo["offset"] as? Double, let end = userInfo["end"] as? Double else { return }
            Task { @MainActor in
                Pipeline.shared.markedSection(id, startedAt: started, start: start, end: end)
            }
        case "finish":
            guard let ended = userInfo["endedAt"] as? Double,
                  let count = userInfo["segmentCount"] as? Int else { return }
            let endedAt = Date(timeIntervalSince1970: ended)
            Task { @MainActor in self.recordingFinished(id, startedAt: started, endedAt: endedAt, segmentCount: count) }
        default:
            break
        }
    }

    /// The watch's nudge after each part it sends. Its parts and messages
    /// come by background transfer, which iOS holds until jotto next runs;
    /// a live message is what wakes jotto, and the parts waiting arrive
    /// with it. Then the pipeline works through them.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        replyHandler(["ok": true])
        if let kind = message["kind"] as? String, kind == "captureState" || kind == "finish" {
            receiveInfo(message)
            return
        }
        guard message["kind"] as? String == "wake" else { return }
        let reason = message["reason"] as? String ?? "?"
        // The start's own nudge carries the start, ahead of the queued copy.
        let start = (message["session"] as? String).flatMap { id in
            (message["sessionStartedAt"] as? Double).map { (id, Date(timeIntervalSince1970: $0)) }
        }
        Task { @MainActor in
            let left = UIApplication.shared.backgroundTimeRemaining
            PhoneLog.shared.note("wc_wake", "\(reason) left=\(left > 999 ? "-" : "\(Int(left))s")")
            if let (id, started) = start {
                self.watchStarted(id, at: started)
            }
            Pipeline.shared.woken(reason)
            NASBackup.shared.resume()
        }
    }

    /// Live from the watch: its levels, for the Live screen's strip.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        if let kind = message["kind"] as? String, kind == "captureState" || kind == "finish" {
            receiveInfo(message)
            return
        }
        guard message["kind"] as? String == "levels", let id = message["session"] as? String,
              let values = message["levels"] as? [Double] else { return }
        let levels = values.map(Float.init)
        Task { @MainActor in LiveLevels.shared.received(id, levels) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
}

/// Metadata the watch attaches to each recording segment (`WatchTransfer.sendSegment`).
extension WatchAudioSegment {
    init?(_ meta: [String: Any]) {
        guard meta["kind"] as? String == "audio",
              let session = meta["session"] as? String, let index = meta["index"] as? Int,
              let identity = NASBackupSegmentID(recording: session, index: index),
              let started = meta["sessionStartedAt"] as? Double, started.isFinite,
              let offset = meta["offset"] as? Double, offset.isFinite,
              let duration = meta["duration"] as? Double, duration.isFinite else { return nil }
        let absoluteStart = started + offset
        let closed = meta["segmentClosedAt"] as? Double
        let sealed = absoluteStart.isFinite && offset >= 0 && duration > 0 && closed?.isFinite == true
        self.init(session: session, identity: identity, sessionStartedAt: Date(timeIntervalSince1970: started),
                  offset: offset, duration: duration, closedAt: sealed ? closed.map(Date.init(timeIntervalSince1970:)) : nil,
                  watchDigest: meta["audioDigest"] as? Data)
    }
}
