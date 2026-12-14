import AVFoundation
import BackgroundTasks
import Foundation
import Network
import Observation
import Security
import UIKit

@MainActor @Observable
final class NASBackup {
    static let shared = NASBackup()
    static let backgroundID = "\(Bundle.main.bundleIdentifier!).nas-backup"
    nonisolated static let store = NASBackupStore(
        directory: URL.applicationSupportDirectory.appending(path: "NASBackup", directoryHint: .isDirectory),
        recordingsDirectory: AudioFiles.directory
    )

    enum ConnectionTest: Equatable {
        case idle, testing, verified(Date), failed(NASBackupFailure)
    }

    private(set) var snapshot: NASBackupSnapshot?
    private(set) var isUploading = false
    private(set) var storageIssue: NASBackupFailure?
    private(set) var releaseIssue: NASBackupFailure?
    private(set) var audioStatusVersion = 0
    private(set) var captureFailed = false
    private(set) var connectionTest = ConnectionTest.idle

    @ObservationIgnored private let client = NASBackupClient()
    @ObservationIgnored private var upload: Task<Void, Never>?
    @ObservationIgnored private var retryTimer: Task<Void, Never>?
    @ObservationIgnored private var testUpload: Task<Void, Never>?
    @ObservationIgnored private var lease: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var scheduledAt: Date?
    @ObservationIgnored private var resumeAfter = Date.distantPast
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var lastNetwork: NWInterface.InterfaceType?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet, .other]
            let route = path.status == .satisfied ? interfaces.first(where: path.usesInterfaceType) : nil
            Task { @MainActor in self?.networkChanged(route) }
        }
        monitor.start(queue: DispatchQueue(label: "Jotto.NASConnectivity"))
    }

    private func networkChanged(_ route: NWInterface.InterfaceType?) {
        defer { lastNetwork = route }
        guard let route, route != lastNetwork, let state = snapshot, state.waiting > 0,
              let configuration = state.configuration, configuration.enabledSince != nil else { return }
        do {
            try Self.store.retry(destination: configuration.endpoint, connectivityOnly: true)
            resume()
        } catch { storageIssue = .storage }
    }

    func save(address: String, key: String) throws {
        let endpoint = try NASBackupEndpoint(address)
        let old = try Self.store.configuration()
        let changedAddress = old?.endpoint != endpoint
        let newKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if newKey.isEmpty {
            guard !changedAddress else { throw NASBackupFailure.missingKey }
            _ = try NASBackupKey.read(for: endpoint)
        } else {
            try NASBackupKey.save(newKey, for: endpoint)
        }
        if changedAddress {
            try Self.store.saveConfiguration(.init(endpoint: endpoint, enabledSince: nil))
            if let old { NASBackupKey.remove(for: old.endpoint) }
        }
        if changedAddress || !newKey.isEmpty {
            upload?.cancel()
            testUpload?.cancel()
            connectionTest = .idle
            try Self.store.retry(destination: endpoint)
        }
        resumeAfter = .distantPast
        resume()
    }

    func setEnabled(_ enabled: Bool) throws {
        guard var configuration = try Self.store.configuration() else { throw NASBackupFailure.invalidAddress }
        guard (configuration.enabledSince != nil) != enabled else { return }
        if enabled { _ = try NASBackupKey.read(for: configuration.endpoint) }
        configuration.enabledSince = enabled ? .now : nil
        if !enabled { configuration.releaseSince = nil }
        try Self.store.saveConfiguration(configuration)
        if !enabled { upload?.cancel() }
        resumeAfter = .distantPast
        resume()
    }

    func setReleaseEnabled(_ enabled: Bool) throws {
        guard var configuration = try Self.store.configuration(), configuration.enabledSince != nil else {
            throw NASBackupFailure.invalidAddress
        }
        guard (configuration.releaseSince != nil) != enabled else { return }
        configuration.releaseSince = enabled ? .now : nil
        try Self.store.saveConfiguration(configuration)
        resume()
    }

    func retryNow() throws {
        Inbox.shared.recoverWatchFiles()
        if let configuration = try Self.store.configuration(), configuration.enabledSince != nil {
            try Self.store.retry(destination: configuration.endpoint)
        }
        Pipeline.shared.run()
        resumeAfter = .distantPast
        resume()
    }

    func reportCaptureFailure() { captureFailed = true }

    func audioReaderFinished() {
        guard (snapshot?.awaitingRelease ?? 0) > 0 else { return }
        releaseVerifiedAudio()
    }

    func releaseVerifiedAudio() {
        guard snapshot?.configuration?.releaseSince != nil else { return }
        do {
            var issue: NASBackupFailure?
            var changed = false
            let groups = Dictionary(grouping: try Self.store.releaseCandidates(), by: \.sourceSession)
            for jobs in groups.values {
                do {
                    guard let first = jobs.first, let digests = try Pipeline.shared.releaseProof(for: first),
                          try Self.store.verifiedRecording(first, digests: digests) else { continue }
                    for job in jobs {
                        guard (job.onPhone == true) == (first.onPhone == true),
                              let index = Int(job.segment.segment), let digest = digests[index] else {
                            issue = .localAudioMismatch
                            continue
                        }
                        do {
                            if try Self.store.release(job, transcribedSHA256: digest, at: .now) { changed = true }
                        } catch { issue = error as? NASBackupFailure ?? .storage }
                    }
                } catch {
                    issue = error as? NASBackupFailure ?? .storage
                }
            }
            releaseIssue = issue
            if changed {
                audioStatusVersion &+= 1
                snapshot = try Self.store.snapshot()
            }
        } catch {
            releaseIssue = .storage
        }
    }

    func resume(hasProcessingTime: Bool = false) {
        retryTimer?.cancel()
        retryTimer = nil
        let state: NASBackupSnapshot
        do {
            state = try Self.store.snapshot()
            snapshot = state
            if state.awaitingRelease > 0 { releaseVerifiedAudio() }
            if resumeAfter <= .now { storageIssue = nil }
        } catch {
            storageIssue = .storage
            return
        }
        guard let next = state.next else {
            if scheduledAt != nil {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundID)
                scheduledAt = nil
            }
            return
        }
        let due = max(next.at, resumeAfter)
        scheduleBackground(at: due)
        guard upload == nil else { return }
        if due <= .now {
            startUpload(needsLease: !hasProcessingTime)
        } else {
            retryTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(1, due.timeIntervalSinceNow))) }
                catch { return }
                self?.resume()
            }
        }
    }

    private func startUpload(needsLease: Bool) {
        isUploading = true
        if needsLease {
            lease = UIApplication.shared.beginBackgroundTask(withName: "NAS audio backup") { [weak self] in
                Task { @MainActor in self?.expire() }
            }
        }
        upload = Task {
            await drain()
            upload = nil
            isUploading = false
            endLease()
            resume()
        }
    }

    private func drain() async {
        while !Task.isCancelled {
            do {
                let state = try Self.store.snapshot()
                snapshot = state
                guard let configuration = state.configuration, let next = state.next, next.at <= .now else { return }
                let job = next.job
                let verified: NASBackupClient.VerifiedReceipt
                do {
                    let audio = try Self.store.audio(for: job)
                    let key = try NASBackupKey.read(for: configuration.endpoint)
                    verified = try await client.upload(to: configuration.endpoint, key: key,
                                                       segment: job.segment, audio: audio, expected: job.expected)
                    try Task.checkCancellation()
                } catch {
                    guard !Task.isCancelled else { return }
                    try Self.store.failed(job, with: error as? NASBackupFailure ?? .networkError(error), at: .now)
                    continue
                }
                try Self.store.acknowledge(job, verified: verified, at: .now)
                audioStatusVersion &+= 1
                releaseVerifiedAudio()
            } catch {
                // If a receipt could not be saved, the same identity is retried.
                // The endpoint deduplicates an accepted request in that case.
                storageIssue = .storage
                resumeAfter = .now.addingTimeInterval(60)
                return
            }
        }
    }

    private func scheduleBackground(at date: Date) {
        let earliest = max(date, .now.addingTimeInterval(60))
        if let scheduledAt, scheduledAt <= earliest { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(request)
            scheduledAt = earliest
        } catch {
            // Some iOS settings disallow scheduling. The foreground retry and
            // WatchConnectivity wake paths still use the durable queue.
        }
    }

    func backgroundProcessing(_ task: BGProcessingTask) {
        scheduledAt = nil
        resume(hasProcessingTime: true)
        guard let upload else { task.setTaskCompleted(success: storageIssue == nil); return }
        endLease()
        let turn = BackgroundTurn(task)
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.expire()
                turn.complete(success: false)
            }
        }
        Task {
            await upload.value
            turn.complete(success: !upload.isCancelled)
        }
    }

    private func expire() {
        resumeAfter = .now.addingTimeInterval(60)
        upload?.cancel()
        endLease()
    }

    private func endLease() {
        guard lease != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lease)
        lease = .invalid
    }

    /// A deliberate test sends a generated tone, independent of the recording
    /// queue, and verifies the same NAS receipt without taking microphone input.
    func testConnection() {
        guard testUpload == nil, let endpoint = snapshot?.configuration?.endpoint else { return }
        connectionTest = .testing
        testUpload = Task {
            defer { testUpload = nil }
            do {
                let key = try NASBackupKey.read(for: endpoint)
                let tone = try Self.syntheticTone()
                let segment = NASBackupSegmentID(recording: UUID().uuidString, index: 0)!
                let expected = NASBackupReceipt(segment: segment, audio: tone)
                let result = try await client.upload(to: endpoint, key: key, segment: segment, audio: tone, expected: expected)
                PhoneLog.shared.note("nas_tone_verified", "\(segment.storageID) \(result.transport) \(expected.sha256)")
                if !Task.isCancelled { connectionTest = .verified(.now) }
            } catch {
                if !Task.isCancelled { connectionTest = .failed(error as? NASBackupFailure ?? .networkError(error)) }
            }
        }
    }

    static func syntheticTone() throws -> Data {
        let url = URL.temporaryDirectory.appending(path: "NAS-Test-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let sampleRate = 16_000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000),
              let samples = buffer.floatChannelData?[0] else { throw NASBackupFailure.storage }
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = 0.15 * Float(sin(2 * Double.pi * 440 * Double(frame) / sampleRate))
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000,
            ])
            try file.write(from: buffer)
            file.close()
            return try Data(contentsOf: url)
        } catch {
            throw NASBackupFailure.storage
        }
    }

    @MainActor private final class BackgroundTurn {
        private var task: BGProcessingTask?
        init(_ task: BGProcessingTask) { self.task = task }
        func complete(success: Bool) {
            task?.setTaskCompleted(success: success)
            task = nil
        }
    }
}

private enum NASBackupKey {
    static func read(for endpoint: NASBackupEndpoint) throws -> String {
        var query = attributes(for: endpoint)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        try check(status)
        guard let data = value as? Data, let key = String(data: data, encoding: .utf8) else {
            throw NASBackupFailure.missingKey
        }
        return key
    }

    static func save(_ key: String, for endpoint: NASBackupEndpoint) throws {
        guard (1...4096).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw NASBackupFailure.invalidKey
        }
        var query = attributes(for: endpoint)
        let values: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            query.merge(values) { _, new in new }
            try check(SecItemAdd(query as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    static func remove(for endpoint: NASBackupEndpoint) {
        SecItemDelete(attributes(for: endpoint) as CFDictionary)
    }

    private static func attributes(for endpoint: NASBackupEndpoint) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(Bundle.main.bundleIdentifier!).nas-upload-key",
            kSecAttrAccount as String: endpoint.id,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw NASBackupFailure.missingKey
        case errSecInteractionNotAllowed: throw NASBackupFailure.keychainLocked
        default: throw NASBackupFailure.keychain
        }
    }
}
