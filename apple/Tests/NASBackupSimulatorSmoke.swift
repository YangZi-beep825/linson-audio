#if DEBUG && targetEnvironment(simulator)
import Darwin
import Foundation

/// Drives the running simulator app when Xcode's XCTest host is unavailable.
/// The driver only accepts its fixed loopback endpoint and generated audio.
@MainActor enum NASBackupSimulatorSmoke {
    private static let environment = "JOTTO_NAS_SIMULATOR_SMOKE"
    private static let address = "https://localhost:38765/release"
    private static let key = "Jotto-Simulator-Fixture-Only"
    private static let directory = URL.documentsDirectory.appending(path: "NAS-QA")
    private static var player: RecordingPlayer?

    static var requested: Bool { ProcessInfo.processInfo.environment[environment] == "drive" }

    nonisolated static func interrupt(at point: String) {
        let environment = ProcessInfo.processInfo.environment
        if environment["JOTTO_NAS_SIMULATOR_SMOKE"] == "drive", environment["JOTTO_NAS_INTERRUPT"] == point {
            _exit(88)
        }
    }

    private struct Command: Decodable {
        let token: Int
        let action: String
        var recording: String?
        var started: Double?
        var index: Int?
        var count: Int?
        var on: Bool?
        var sealed: Bool?
    }

    static func run() async {
        guard requested else { return }
        let backup = NASBackup.shared
        let existing = backup.snapshot?.configuration?.endpoint.url
        guard existing == nil || (existing?.host() == "localhost" && existing?.port == 38765) else { return }
        let commandFile = directory.appending(path: "Command.json")
        let resultFile = directory.appending(path: "Result.json")
        while !Task.isCancelled {
            if let bytes = try? Data(contentsOf: commandFile),
               let command = try? JSONDecoder().decode(Command.self, from: bytes) {
                // Consume the instruction before running it so interruption
                // never injects it again on relaunch.
                do {
                    try FileManager.default.removeItem(at: commandFile)
                    var result: [String: Any] = ["token": command.token, "ok": true]
                    do { try await execute(command, result: &result) }
                    catch {
                        result["ok"] = false
                        result["error"] = String(describing: error)
                    }
                    try JSONSerialization.data(withJSONObject: result).write(to: resultFile, options: .atomic)
                } catch { return }
            }
            try? await Task.sleep(for: .milliseconds(75))
        }
    }

    private static func execute(_ c: Command, result: inout [String: Any]) async throws {
        let backup = NASBackup.shared
        if c.action == "configure" {
            try backup.save(address: address, key: key)
            try backup.setEnabled(false)
            AppConfig.shared.cloudService = .compatible
            AppConfig.shared.cloudBaseURL = "https://localhost:38765/model"
            AppConfig.shared.compatibleTranscribeModel = "fixture-asr"
            AppConfig.shared.compatibleWriteModel = "fixture-writer"
            Keychain.save(key, account: Cloud.Service.compatible.rawValue)
            AppConfig.shared.usesOwnKey = true
            AppConfig.shared.notifiesWhenReady = false
            try NASBackup.syntheticTone().write(to: directory.appending(path: "Tone.m4a"), options: .atomic)
            backup.testConnection()
            return
        }
        guard backup.snapshot?.configuration?.endpoint.url.absoluteString == address else { throw NASBackupFailure.invalidAddress }
        switch c.action {
        case "language":
            if let chinese = c.on {
                let selected: InterfaceLanguage = chinese ? .chinese : .english
                UserDefaults.standard.set(selected.rawValue, forKey: InterfaceLanguage.key)
            } else {
                UserDefaults.standard.removeObject(forKey: InterfaceLanguage.key)
            }
            return
        case "backup": try backup.setEnabled(c.on == true); return
        case "release": try backup.setReleaseEnabled(c.on == true); return
        case "retry": try backup.retryNow(); return
        case "stop": player?.stop(); player = nil; return
        case "status":
            result["language"] = UserDefaults.standard.string(forKey: InterfaceLanguage.key) ?? ""
            result["pending"] = backup.snapshot?.waiting
            result["awaitingRelease"] = backup.snapshot?.awaitingRelease
            result["enabled"] = backup.snapshot?.configuration?.enabledSince != nil
            result["releaseEnabled"] = backup.snapshot?.configuration?.releaseSince != nil
            result["verifiedConnection"] = if case .verified = backup.connectionTest { true } else { false }
            result["localMismatch"] = backup.releaseIssue == .localAudioMismatch
            result["processing"] = Pipeline.shared.running
            return
        default: break
        }
        guard let recording = c.recording, UUID(uuidString: recording) != nil else { throw NASBackupFailure.storage }
        if c.action == "inspect" {
            let detail = try LocalStore.shared.session(recording)
            await Library.shared.refresh()
            result["live"] = Library.shared.entries.contains { $0.id == recording && $0.state == .live }
            result["paused"] = Inbox.shared.isWatchPaused(recording)
            result["status"] = detail.status
            result["title"] = detail.title
            result["text"] = detail.blocks.map { $0.clean ?? $0.text }.joined(separator: " ")
            result["segments"] = detail.segments.map { ["hasAudio": $0.hasAudio, "nasAudio": $0.nasAudio?.rawValue ?? ""] }
            result["canTranscribeAgain"] = detail.canTranscribeAgain
            return
        }
        if c.action == "show" {
            _ = try LocalStore.shared.session(recording)
            Notifier.shared.opening = recording
            return
        }
        if c.action == "age" {
            guard let r = LocalStore.shared.recordings[recording] else { throw NASBackupFailure.storage }
            let old = Date.now.addingTimeInterval(-31 * 60)
            LocalStore.shared.update(recording, startedAt: r.startedAt) {
                $0.heardAt = old
                if $0.endedAt != nil { $0.endedAt = old }
            }
            Pipeline.shared.run()
            return
        }
        if c.action == "play" {
            let loaded = RecordingPlayer()
            player = loaded
            await loaded.load(try LocalStore.shared.session(recording))
            guard loaded.availability == .ready else { throw NASBackupFailure.unreadableSegment }
            loaded.toggle()
            result["playing"] = loaded.isPlaying
            return
        }
        if c.action == "purge" {
            guard let r = LocalStore.shared.recordings[recording], r.polishedAt != nil else { throw NASBackupFailure.storage }
            LocalStore.shared.update(recording, startedAt: r.startedAt) { $0.polishedAt = .now.addingTimeInterval(-31 * 86400) }
            LocalStore.shared.purgeAudio(keepingDays: 30)
            return
        }
        guard let started = c.started else { throw NASBackupFailure.storage }
        let date = Date(timeIntervalSince1970: started)
        switch c.action {
        case "capture":
            guard let sequence = c.count, let paused = c.on else { throw NASBackupFailure.storage }
            Inbox.shared.simulateCapture(recording, startedAt: date, sequence: sequence, paused: paused)
        case "phonePart":
            let index = c.index ?? 0
            let start = date.addingTimeInterval(Double(index) * 0.5)
            let url = directory.appending(path: "\(recording)-\(index).m4a")
            try FileManager.default.copyItem(at: directory.appending(path: "Tone.m4a"), to: url)
            let segment = ClosedSegment(url: url, index: index, startedAt: start, endedAt: start.addingTimeInterval(0.5))
            Inbox.receivePhoneSegment(segment, session: recording, startedAt: date)
        case "phoneStop":
            Pipeline.shared.finished(recording, startedAt: date, endedAt: date.addingTimeInterval(5), segmentCount: c.count ?? 1)
        case "receive":
            let index = c.index ?? 0
            let offset = Double(index) * 0.5
            var metadata: [String: Any] = [
                "kind": "audio", "session": recording, "index": index,
                "sessionStartedAt": started, "offset": offset, "duration": 0.5,
            ]
            if c.sealed != false { metadata["segmentClosedAt"] = started + offset + 0.5 }
            Inbox.shared.receiveWatchFile(directory.appending(path: "Tone.m4a"), metadata: metadata, receivedAt: .now)
        case "finish":
            Inbox.shared.recordingFinished(recording, startedAt: date, endedAt: date.addingTimeInterval(5), segmentCount: c.count ?? 1)
        default: throw NASBackupFailure.storage
        }
    }
}
#endif
