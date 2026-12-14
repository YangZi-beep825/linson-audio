import CryptoKit
import Foundation
import Observation
import WatchConnectivity

/// Queues finished segments for transfer to the phone. WatchConnectivity
/// persists the queue across launches and delivers when the phone is reachable.
@MainActor @Observable
final class WatchTransfer: NSObject {
    static let shared = WatchTransfer()

    private(set) var pendingCount = 0
    /// Parts not yet on the phone, grouped by recording, oldest first.
    private(set) var pending: [PendingRecording] = []
    private(set) var isPhoneReachable = false
    /// A nudge that couldn't go (the phone out of reach): sent when it's back.
    @ObservationIgnored private var wakeWanted: String?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var startOffer: (id: UUID, deadline: ContinuousClock.Instant)?
    @ObservationIgnored private var reservation: ProfileReceipt.Reservation?
    private let outbox = URL.documentsDirectory.appending(path: "Segments")
    @ObservationIgnored private var pendingStates = UserDefaults.standard.dictionary(forKey: "pendingWatchStates") as? [String: [String: Any]] ?? [:] {
        didSet { UserDefaults.standard.set(pendingStates, forKey: "pendingWatchStates") }
    }
    @ObservationIgnored private var unsavedSegments = UserDefaults.standard.dictionary(forKey: "unsavedWatchSegments") as? [String: [String: Any]] ?? [:] {
        didSet { UserDefaults.standard.set(unsavedSegments, forKey: "unsavedWatchSegments") }
    }

    struct PendingRecording: Identifiable {
        let id: String
        let startedAt: Date
        let parts: Int
        let length: TimeInterval
    }

    private override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func invalidateStartOffer() {
        startOffer = nil
    }

    private func handleStart(_ kind: String, ticket: String?, now: ContinuousClock.Instant = .now) -> [String: Any] {
        let recorder = Recorder.shared
        if recorder.state != .idle {
            var info = recorder.sessionInfo
            if let ticket { info["ticket"] = ticket }
            return info
        }
        if kind == "prepareStart" {
            guard !ProfileReceipt.Hold.active() else { return ["ok": false] }
            let id = UUID()
            startOffer = (id, now + .seconds(4))
            return ["ticket": id.uuidString.lowercased()]
        }
        guard let ticket, UUID(uuidString: ticket) != nil else { return ["ok": false] }
        guard let offer = startOffer, ticket == offer.id.uuidString.lowercased() else {
            if kind == "resolveStart" { return ["ticket": ticket, "idle": true, "superseded": true] }
            return ["ok": false]
        }
        invalidateStartOffer()
        if kind == "commitStart" && now < offer.deadline {
            recorder.start(sessionID: offer.id)
        }
        var info = recorder.sessionInfo
        info["ticket"] = ticket
        info["idle"] = recorder.state == .idle
        return info
    }

    /// Audio segment plus what the phone needs to upload it on its own.
    func sendSegment(_ segment: ClosedSegment, session: UUID, sessionStartedAt: Date) {
        let details: [String: Any] = [
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": sessionStartedAt.timeIntervalSince1970,
            "index": segment.index,
            "offset": segment.startedAt.timeIntervalSince(sessionStartedAt),
            "duration": segment.endedAt.timeIntervalSince(segment.startedAt),
            "segmentClosedAt": segment.endedAt.timeIntervalSince1970,
        ]
        enqueueAudio(segment.url, metadata: details)
    }

    private func enqueueAudio(_ url: URL, metadata: [String: Any]) {
        var details = metadata
        let name = url.lastPathComponent
        scheduleRetry()
        guard let audio = try? Data(contentsOf: url), !audio.isEmpty else {
            unsavedSegments[name] = details
            SpikeLog.shared.log("outbox_read_failed", name)
            return
        }
        let digest = Data(SHA256.hash(data: audio))
        if let previous = metadata["audioDigest"] as? Data, previous != digest {
            SpikeLog.shared.log("outbox_digest_mismatch", name)
            return
        }
        details["audioDigest"] = digest
        do {
            let encoded = try PropertyListSerialization.data(fromPropertyList: details, format: .binary, options: 0)
            try encoded.write(to: url.appendingPathExtension("pending"), options: .atomic)
            if unsavedSegments[name] != nil { unsavedSegments[name] = nil }
        } catch {
            unsavedSegments[name] = details
            SpikeLog.shared.log("outbox_write_failed", name)
        }
        send(url, kind: "audio", extra: details)
        wakePhone("sealed \(details["index"] as? Int ?? -1)")
    }

    private func scheduleRetry() {
        guard retry == nil else { return }
        retry = Task {
            try? await Task.sleep(for: .seconds(90))
            retry = nil
            retryPending()
        }
    }

    private func retryPending(reconnected: Bool = false) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        for state in pendingStates.values { transferState(state, reconnected: reconnected) }
        var queued = Set(session.outstandingFileTransfers.map { $0.file.metadata?["name"] as? String ?? $0.file.fileURL.lastPathComponent })
        for (name, metadata) in unsavedSegments where !name.contains("/") && name.hasSuffix(".m4a") {
            scheduleRetry()
            guard queued.insert(name).inserted else { continue }
            enqueueAudio(outbox.appending(path: name), metadata: metadata)
        }
        guard let files = try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            if FileManager.default.fileExists(atPath: outbox.path) { scheduleRetry() }
            return
        }
        for record in files where record.pathExtension == "pending" {
            let audio = record.deletingPathExtension()
            guard unsavedSegments[audio.lastPathComponent] == nil, FileManager.default.fileExists(atPath: audio.path) else { continue }
            scheduleRetry()
            guard !queued.contains(audio.lastPathComponent),
                  let sent = try? record.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  sent.timeIntervalSinceNow <= -60,
                  let data = try? Data(contentsOf: record),
                  let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  metadata["audioDigest"] is Data else { continue }
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: record.path)
            send(audio, kind: "audio", extra: metadata)
            wakePhone("retry")
        }
    }

    private func received(_ id: UUID, index: Int, digest: Data) {
        guard (0...Int(Int32.max)).contains(index) else { return }
        let audio = outbox.appending(path: "\(id.uuidString.lowercased())-\(String(format: "%03d", index)).m4a")
        let record = audio.appendingPathExtension("pending")
        let fallback = unsavedSegments[audio.lastPathComponent]
        let saved = (try? Data(contentsOf: record)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        guard let metadata = saved ?? fallback,
              metadata["session"] as? String == id.uuidString.lowercased(),
              metadata["index"] as? Int == index,
              metadata["audioDigest"] as? Data == digest,
              let bytes = try? Data(contentsOf: audio), Data(SHA256.hash(data: bytes)) == digest else { return }
        do {
            try FileManager.default.removeItem(at: audio)
            if fallback != nil { unsavedSegments[audio.lastPathComponent] = nil }
            if saved != nil { try FileManager.default.removeItem(at: record) }
        } catch { SpikeLog.shared.log("outbox_cleanup_failed", "\(index)") }
    }

    /// Tells the phone a recording started, so it can show it live.
    ///
    /// The nudge goes at once too, carrying the start itself, while jotto
    /// is still in front here: waiting for the queued start to land first
    /// (as the parts' nudges do) took close to a minute once the wrist
    /// went down, by when the phone was out of reach for live messages,
    /// so jotto on the iPhone didn't hear of the recording until the
    /// wrist came up again, half an hour later in a test.
    func sendStart(session: UUID, startedAt: Date) {
        guard WCSession.default.activationState == .activated else { return }
        let start: [String: Any] = [
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": startedAt.timeIntervalSince1970,
        ]
        WCSession.default.transferUserInfo(start.merging(["kind": "start"]) { $1 })
        guard WCSession.default.isReachable else { return }
        Self.sendWake("start, at once", extra: start)
    }

    func sendCaptureState(session: UUID, startedAt: Date, paused: Bool) {
        enqueueState(session, startedAt: startedAt, fields: ["kind": "captureState", "paused": paused])
    }

    private func enqueueState(_ session: UUID, startedAt: Date, fields: [String: Any]) {
        guard WCSession.isSupported() else { return }
        let id = session.uuidString.lowercased()
        guard pendingStates[id]?["kind"] as? String != "finish" else { return }
        let sequence = UserDefaults.standard.integer(forKey: "watchStateSequence") + 1
        UserDefaults.standard.set(sequence, forKey: "watchStateSequence")
        var state = fields
        state["session"] = id
        state["sessionStartedAt"] = startedAt.timeIntervalSince1970
        state["stateSequence"] = sequence
        pendingStates[id] = state
        transferState(state)
    }

    private func transferState(_ state: [String: Any], reconnected: Bool = false) {
        let session = WCSession.default
        guard session.activationState == .activated,
              let id = state["session"] as? String, let sequence = state["stateSequence"] as? Int else { return }
        let queued = session.outstandingUserInfoTransfers.filter { $0.userInfo["session"] as? String == id }
        if !queued.contains(where: { $0.userInfo["stateSequence"] as? Int == sequence }) {
            session.transferUserInfo(state)
            for old in queued where old.userInfo["kind"] as? String == "captureState" &&
                (old.userInfo["stateSequence"] as? Int ?? 0) < sequence {
                old.cancel()
            }
        } else if !reconnected { return }
        if session.isReachable { Self.sendStateNow(state) }
    }

    nonisolated private static func sendStateNow(_ state: [String: Any]) {
        WCSession.default.sendMessage(state, replyHandler: { @Sendable _ in }, errorHandler: { @Sendable error in
            SpikeLog.shared.log("state_message_failed", error.localizedDescription)
        })
    }

    /// A highlight, as seconds from the start of the recording.
    func sendMark(session: UUID, startedAt: Date, offset: TimeInterval) {
        guard WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([
            "kind": "mark",
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": startedAt.timeIntervalSince1970,
            "offset": offset,
        ])
    }

    /// A marked stretch, as seconds from the start of the recording.
    func sendSection(session: UUID, startedAt: Date, start: TimeInterval, end: TimeInterval) {
        guard WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([
            "kind": "section",
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": startedAt.timeIntervalSince1970,
            "offset": start,
            "end": end,
        ])
    }

    /// Tells the phone the recording ended. `transferUserInfo` is queued and
    /// guaranteed like file transfers, and may arrive before the last segment.
    func sendFinish(session: UUID, startedAt: Date, endedAt: Date, segmentCount: Int) {
        enqueueState(session, startedAt: startedAt, fields: [
            "kind": "finish",
            "endedAt": endedAt.timeIntervalSince1970,
            "segmentCount": segmentCount,
        ])
        SpikeLog.shared.log("finish_sent", "\(session.uuidString) segments=\(segmentCount)")
    }

    func send(_ url: URL, kind: String, extra: [String: Any] = [:]) {
        let session = WCSession.default
        guard session.activationState == .activated else {
            if kind == "audio" {
                let record = url.appendingPathExtension("pending")
                do {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: record.path)
                } catch {
                    unsavedSegments[url.lastPathComponent] = extra
                }
            }
            SpikeLog.shared.log("transfer_skipped", "\(kind) session not active")
            return
        }
        var metadata: [String: Any] = ["kind": kind, "name": url.lastPathComponent]
        metadata.merge(extra) { _, new in new }
        session.transferFile(url, metadata: metadata)
        refreshPending()
    }

    /// Parts and messages sent this way don't wake jotto on the iPhone:
    /// iOS hands them over only the next time it runs, which was when it
    /// was opened. A live message does wake it, so every part that lands
    /// there (and the start and the finish) is followed by one, and the
    /// phone transcribes while the recording goes on. Out of reach, the
    /// nudge waits until the phone is back.
    func wakePhone(_ reason: String) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else {
            if wakeWanted == nil { SpikeLog.shared.log("wake_unreachable", reason) }
            wakeWanted = reason
            return
        }
        wakeWanted = nil
        Self.sendWake(reason)
    }

    /// A nudge still owed, now the phone is in reach: for when reach came
    /// back without word of it (just after the session started, it said
    /// out of reach and never said otherwise; checked every minute).
    func wakeIfWanted() {
        guard let reason = wakeWanted, WCSession.default.isReachable else { return }
        wakePhone("\(reason), found in reach")
    }

    /// Outside the main actor, so no handler inherits its isolation on
    /// WatchConnectivity's queue.
    nonisolated private static func sendWake(_ reason: String, extra: [String: Any] = [:]) {
        let message = extra.merging(["kind": "wake", "reason": reason]) { $1 }
        WCSession.default.sendMessage(message, replyHandler: { @Sendable _ in
            SpikeLog.shared.log("wake_ok", reason)
        }, errorHandler: { @Sendable error in
            SpikeLog.shared.log("wake_failed", "\(reason) \(error.localizedDescription)")
            Task { @MainActor in
                if WatchTransfer.shared.wakeWanted == nil { WatchTransfer.shared.wakeWanted = reason }
            }
        })
    }

    /// Whether the phone is in reach for live messages, and how much is
    /// waiting to go, for the log.
    var linkNote: String {
        let session = WCSession.default
        return "reach=\(session.isReachable ? 1 : 0) queued=\(session.outstandingFileTransfers.count)"
    }

    /// Once a recording stops, watchOS can put the app away before its
    /// last part has reached the phone, and the nudge with it. Asks for a
    /// little time until nothing is left to send (half a minute at most).
    func holdUntilSent(_ id: UUID) {
        guard sealing.insert(id).inserted else { return }
        let done = DispatchSemaphore(value: 0)
        let previous = holding
        holding = done
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending the recording to iPhone") { expired in
            if expired {
                done.signal()
                return
            }
            _ = done.wait(timeout: .now() + 30)
        }
        previous?.signal()
    }

    @ObservationIgnored private var holding: DispatchSemaphore?
    @ObservationIgnored private var sealing = Set<UUID>()

    func finishedEnqueuing(_ id: UUID) {
        sealing.remove(id)
        releaseIfDrained()
    }

    private func releaseIfDrained() {
        guard let holding, sealing.isEmpty, pendingStates.isEmpty, unsavedSegments.isEmpty else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.outstandingFileTransfers.isEmpty,
              session.outstandingUserInfoTransfers.isEmpty else { return }
        self.holding = nil
        holding.signal()
    }

    /// Something finished sending: wake the phone for it, and let go of
    /// the time asked for once nothing is left.
    private func sent(_ what: String?) {
        refreshPending()
        if let what { wakePhone(what) }
        releaseIfDrained()
    }

    func refreshPending() {
        let transfers = WCSession.default.outstandingFileTransfers
        pendingCount = transfers.count
        isPhoneReachable = WCSession.default.isReachable
        var groups: [String: (start: Date, parts: Int, length: TimeInterval)] = [:]
        for t in transfers {
            let meta = t.file.metadata ?? [:]
            guard meta["kind"] as? String == "audio",
                  let id = meta["session"] as? String,
                  let started = meta["sessionStartedAt"] as? Double else { continue }
            let g = groups[id] ?? (Date(timeIntervalSince1970: started), 0, 0)
            groups[id] = (g.start, g.parts + 1, g.length + ((meta["duration"] as? Double) ?? 0))
        }
        pending = groups.map { PendingRecording(id: $0.key, startedAt: $0.value.start, parts: $0.value.parts, length: $0.value.length) }
            .sorted { $0.startedAt < $1.startedAt }
    }
}

/// WatchConnectivity's reply handler, carried to the main actor.
private struct Reply: @unchecked Sendable {
    let send: ([String: Any]) -> Void
}

extension WatchTransfer: WCSessionDelegate {
    private func idleProfiles() -> Data? {
        let session = WCSession.default
        guard session.activationState == .activated, session.isCompanionAppInstalled,
              Recorder.shared.state == .idle, sealing.isEmpty, holding == nil,
              startOffer.map({ $0.deadline <= .now }) ?? true,
              pendingStates.isEmpty, unsavedSegments.isEmpty,
              session.outstandingFileTransfers.isEmpty, session.outstandingUserInfoTransfers.isEmpty else { return nil }
        do {
            guard try FileManager.default.contentsOfDirectory(atPath: outbox.path).isEmpty else { return nil }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            return nil
        }
        guard let profile = try? ProfileReceipt.pair(at: Bundle.main.bundleURL, watchSide: true) else { return nil }
        return try? JSONEncoder().encode(profile)
    }

    private func reserve(ticket: String, issued: Date) -> Data? {
        let now = Date.now
        guard UUID(uuidString: ticket) != nil, (-2...10).contains(now.timeIntervalSince(issued)),
              let profiles = idleProfiles() else { return nil }
        if ProfileReceipt.Hold.active(at: now) {
            guard let reservation, ticket == reservation.ticket, reservation.profiles == profiles else { return nil }
            return try? JSONEncoder().encode(reservation)
        }
        let value = ProfileReceipt.Reservation(ticket: ticket, issued: now, profiles: profiles)
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        reservation = value
        ProfileReceipt.Hold.begin(at: now)
        return data
    }

    func handleBackgroundDelivery() async {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        let deadline = ContinuousClock.now + .seconds(5)
        while !Task.isCancelled && .now < deadline {
            if session.activationState == .activated {
                Self.publishProfiles(session)
                answerIdleRequest()
                if !session.hasContentPending { return }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func answerIdleRequest() {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        let request = session.receivedApplicationContext
        var response = session.applicationContext
        guard let ticket = request[ProfileReceipt.idleRequest] as? String, UUID(uuidString: ticket) != nil,
              let issued = request["idleIssued"] as? Date, (-2...10).contains(Date.now.timeIntervalSince(issued)),
              response[ProfileReceipt.idleRequest] as? String != ticket else { return }
        response[ProfileReceipt.idleRequest] = ticket
        response["idleProfiles"] = reserve(ticket: ticket, issued: issued) ?? Data()
        do { try session.updateApplicationContext(response) }
        catch { SpikeLog.shared.log("renewal_reply_deferred") }
    }

    private static func publishProfiles(_ session: WCSession) {
        guard session.activationState == .activated, session.isCompanionAppInstalled else { return }
        do {
            let receipt = try ProfileReceipt.pair(at: Bundle.main.bundleURL, watchSide: true)
            var context = session.applicationContext
            if let data = context[ProfileReceipt.key] as? Data,
               (try? JSONDecoder().decode(ProfileReceipt.Pair.self, from: data)) == receipt { return }
            context[ProfileReceipt.key] = try JSONEncoder().encode(receipt)
            try session.updateApplicationContext(context)
            SpikeLog.shared.log("profiles_queued", "build=\(receipt.build)")
        } catch {
            SpikeLog.shared.log("profiles_unavailable", "pending")
        }
    }

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        SpikeLog.shared.log("wc_activated", "state=\(activationState.rawValue) \(error?.localizedDescription ?? "")")
        let sent = History.parse(session.receivedApplicationContext)
        Task { @MainActor in
            self.refreshPending()
            self.retryPending()
            if activationState == .activated {
                Self.publishProfiles(WCSession.default)
                self.answerIdleRequest()
            }
            History.shared.phoneSent(sent)
        }
    }

    /// The phone asks: "stop" from its Live screen, or says it marked a
    /// moment or a section there. Live message when the watch app is
    /// reachable (with or without a reply wanted), else queued user info.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        if message["kind"] as? String == ProfileReceipt.idleRequest, let ticket = message["ticket"] as? String,
           let issued = message["idleIssued"] as? Date {
            let reply = Reply(send: replyHandler)
            Task { @MainActor in
                reply.send(["ticket": ticket, "idleProfiles": self.reserve(ticket: ticket, issued: issued) ?? Data()])
            }
            return
        }
        if let kind = message["kind"] as? String, ["prepareStart", "commitStart", "resolveStart"].contains(kind) {
            let ticket = message["ticket"] as? String
            let reply = Reply(send: replyHandler)
            Task { @MainActor in
                reply.send(self.handleStart(kind, ticket: ticket))
            }
            return
        }
        let command = (message["kind"] as? String, message["session"] as? String)
        Task { @MainActor in Self.handle(command) }
        replyHandler(["ok": true])
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let command = (message["kind"] as? String, message["session"] as? String)
        Task { @MainActor in Self.handle(command) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if userInfo["kind"] as? String == "stored",
           let sessionID = userInfo["session"] as? String, let id = UUID(uuidString: sessionID),
           let index = userInfo["index"] as? Int, let digest = userInfo["audioDigest"] as? Data {
            Task { @MainActor in self.received(id, index: index, digest: digest) }
            return
        }
        let command = (userInfo["kind"] as? String, userInfo["session"] as? String)
        Task { @MainActor in Self.handle(command) }
    }

    private static func handle(_ command: (kind: String?, session: String?)) {
        guard let session = command.session else { return }
        switch command.kind {
        case "stop": Recorder.shared.stopFromPhone(session: session)
        case "mark": Recorder.shared.markedOnPhone(session: session, section: false)
        case "section": Recorder.shared.markedOnPhone(session: session, section: true)
        case "levels": Recorder.shared.phoneWantsLevels(session: session)
        default: break
        }
    }

    /// Levels for the phone's Live screen: live only, nothing queued, since
    /// they're stale a moment later. Outside the main actor, so no handler
    /// inherits its isolation on WatchConnectivity's queue.
    nonisolated static func sendLevels(_ levels: [Float], session id: String) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(["kind": "levels", "session": id, "levels": levels.map(Double.init)],
                            replyHandler: nil, errorHandler: nil)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let sent = History.parse(context)
        Task { @MainActor in
            self.answerIdleRequest()
            History.shared.phoneSent(sent)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.refreshPending()
            if reachable { Self.publishProfiles(WCSession.default) }
            if reachable { self.retryPending(reconnected: true) }
            if reachable, let reason = self.wakeWanted { self.wakePhone("\(reason), back in reach") }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let url = fileTransfer.file.fileURL
        let meta = fileTransfer.file.metadata ?? [:]
        var wake: String?
        if let error {
            SpikeLog.shared.log("transfer_failed", "\(url.lastPathComponent) \(error.localizedDescription)")
        } else {
            if meta["kind"] as? String == "log" { try? FileManager.default.removeItem(at: url) }
            if meta["kind"] as? String == "audio" { wake = "part \(meta["index"] as? Int ?? -1)" }
        }
        let retryAudio = error != nil && meta["kind"] as? String == "audio"
        Task { @MainActor in
            if retryAudio { self.scheduleRetry() }
            self.sent(wake)
        }
    }

    /// The start and the finish wake the phone too: the start so the
    /// timeline shows the recording going, the finish so the last of it
    /// is put together without waiting to be opened.
    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        let kind = userInfoTransfer.userInfo["kind"] as? String
        if let error { SpikeLog.shared.log("info_failed", "\(kind ?? "?") \(error.localizedDescription)") }
        let id = userInfoTransfer.userInfo["session"] as? String
        let sequence = userInfoTransfer.userInfo["stateSequence"] as? Int
        let failed = error != nil
        let wake = !failed && (kind == "start" || kind == "finish" || kind == "captureState") ? kind : nil
        Task { @MainActor in
            if let id, let sequence, self.pendingStates[id]?["stateSequence"] as? Int == sequence {
                if failed { self.scheduleRetry() }
                else { self.pendingStates[id] = nil }
            }
            self.sent(wake)
        }
    }
}
