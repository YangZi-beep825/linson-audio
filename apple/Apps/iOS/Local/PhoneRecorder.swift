import AVFoundation
import Observation
import UIKit
import WatchConnectivity

@MainActor @Observable
final class PhoneRecorder {
    static let shared = PhoneRecorder()

    private(set) var sessionID: String?
    private(set) var startedAt: Date?
    /// A call or another app has the microphone.
    private(set) var interrupted = false
    var isRecording: Bool { sessionID != nil }
    var idleForRenewal: Bool { !isRecording && writer == nil && closing.isEmpty && !interrupted }

    @ObservationIgnored private var capture: AudioCapture?
    @ObservationIgnored private var writer: SegmentWriter?
    @ObservationIgnored private let meter = LevelMeter()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var closing: [String: UIBackgroundTaskIdentifier] = [:]

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhoneRecorder.shared.capture?.resume() }
        })
    }

    enum StartError: LocalizedError {
        case noMicrophone, couldNotStart(String)
        var errorDescription: String? {
            switch self {
            case .noMicrophone: "jotto needs the microphone to record. Turn it on in Settings → jotto."
            case let .couldNotStart(reason): "Couldn't start recording. \(reason)"
            }
        }
    }

    fileprivate func startWithPermission() throws -> String {
        if let sessionID { return sessionID }
        guard !ProfileReceipt.Hold.active() else { throw ProfileReceipt.Failure.renewing }
        let uuid = UUID()
        let id = uuid.uuidString.lowercased()
        let startedAt = Date.now
        let writer = SegmentWriter(
            directory: URL.temporaryDirectory.appending(path: "PhoneSegments"),
            sessionID: uuid,
            startedAt: startedAt,
            onSegmentClosed: Self.closed(id: id, startedAt: startedAt),
            onError: { [weak self] message in
                DispatchQueue.main.async {
                    PhoneLog.shared.note("phone_writer_error", message)
                    if self?.sessionID == id { self?.stop() }
                }
            }
        )
        let capture = AudioCapture(writer: writer, meter: meter, log: { event, detail in
            PhoneLog.shared.note("phone_\(event)", detail)
        }, changed: { [weak self] paused in
            guard self?.sessionID == id else { return }
            self?.interrupted = paused
            LiveActivities.shared.update(id)
        })
        do { try capture.start() } catch {
            capture.stop()
            try? AVAudioSession.sharedInstance().setActive(false)
            throw StartError.couldNotStart(error.localizedDescription)
        }
        self.capture = capture
        self.writer = writer
        self.sessionID = id
        self.startedAt = startedAt
        interrupted = false
        Library.shared.watchStarted(id, at: startedAt)
        Pipeline.shared.started(id, at: startedAt)
        LocalStore.shared.update(id, startedAt: startedAt) { $0.onPhone = true }
        PhoneLog.shared.note("phone_start", id)
        return id
    }

    func stop() {
        guard let id = sessionID, let startedAt, let writer else { return }
        closing[id] = UIApplication.shared.beginBackgroundTask(withName: "jotto.audio.finish") { [weak self] in
            MainActor.assumeIsolated { self?.endClosing(id) }
        }
        capture?.stop()
        capture = nil
        let endedAt = Date.now
        self.writer = nil
        sessionID = nil
        self.startedAt = nil
        interrupted = false
        writer.finish { [weak self] count in
            Library.shared.watchFinished(id, startedAt: startedAt, endedAt: endedAt, segmentCount: count)
            Pipeline.shared.finished(id, startedAt: startedAt, endedAt: endedAt, segmentCount: count)
            PhoneLog.shared.note("phone_stop", "\(id) parts=\(count)")
            self?.endClosing(id)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func endClosing(_ id: String) {
        guard let task = closing.removeValue(forKey: id), task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
    }

    nonisolated private static func closed(id: String, startedAt: Date) -> @Sendable (ClosedSegment) -> Void {
        { segment in
            Inbox.receivePhoneSegment(segment, session: id, startedAt: startedAt)
        }
    }

    /// The loudest the microphone has been since the last call, 0…1, for
    /// the Live screen's level strip.
    func takeLevel() -> Float { meter.take() }

    func resumeRecording() {
        guard interrupted else { return }
        capture?.resume(user: true)
    }

    func refreshAlerts() {
        capture?.refreshAlerts()
    }
}

/// The record button: the watch records if its app is open and in reach
/// (it has the better microphone, on the wrist); otherwise this iPhone does.
@MainActor enum RecordStarter {
    enum Where { case watch, phone }
    private static var pending: Task<(id: String, on: Where), Error>?
    static var idleForRenewal: Bool { pending == nil && active == nil && PhoneRecorder.shared.idleForRenewal }
    private static var buttonStart: (id: String, request: UUID)?

    static func stopIdentifier(for id: String) -> String {
        guard let buttonStart, buttonStart.id == id else { return "stopRecording" }
        return "stopRecording-\(buttonStart.request.uuidString)"
    }

    private static var active: (id: String, on: Where)? {
        if let id = PhoneRecorder.shared.sessionID { return (id, .phone) }
        guard let live = Library.shared.liveEntry, LocalStore.shared.recordings[live.id]?.onPhone != true else { return nil }
        return (live.id, .watch)
    }

    static func start(request: UUID? = nil) async throws -> (id: String, on: Where) {
        if let pending { return try await pending.value }
        let task = Task { @MainActor () throws -> (id: String, on: Where) in
            if let active { return active }
            guard !ProfileReceipt.Hold.active() else { throw ProfileReceipt.Failure.renewing }
            if let watch = try await Inbox.shared.askWatchToStart() {
                if watch.created, let request { buttonStart = (watch.id, request) }
                return (watch.id, .watch)
            }
            if let active { return active }
            let granted = await AVAudioApplication.requestRecordPermission()
            if let active { return active }
            guard granted else { throw PhoneRecorder.StartError.noMicrophone }
            let id = try PhoneRecorder.shared.startWithPermission()
            if let request { buttonStart = (id, request) }
            return (id, .phone)
        }
        pending = task
        defer { pending = nil }
        return try await task.value
    }
}
