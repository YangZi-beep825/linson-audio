import Foundation

struct NASBackupConfiguration: Codable, Equatable, Sendable {
    let endpoint: NASBackupEndpoint
    var enabledSince: Date?
    var releaseSince: Date?
}

struct WatchAudioSegment: Codable, Sendable {
    let session: String
    let identity: NASBackupSegmentID
    let sessionStartedAt: Date
    let offset: Double
    let duration: Double
    let closedAt: Date?
    var onPhone: Bool?
    var watchDigest: Data?

    var index: Int { Int(identity.segment)! }
    var startedAt: Date { sessionStartedAt.addingTimeInterval(offset) }
}

struct NASBackupJob: Codable, Sendable {
    struct Attempt: Codable, Sendable {
        let failure: NASBackupFailure
        let triedAt: Date
        let retryAt: Date?
        let count: Int
    }

    let segment: NASBackupSegmentID
    let expected: NASBackupReceipt
    var destinationID: String?
    let receivedAt: Date
    let sourceSession: String?
    var delivery: WatchAudioSegment?
    var captureFailed: Bool?
    var releaseOptIn: Date?
    var readback: NASBackupReceipt?
    var verifiedAt: Date?
    var attempt: Attempt?
    var releaseStartedAt: Date?
    var releasedAt: Date?
    var onPhone: Bool?
    var verifiedTransport: String?

    var protectsOriginal: Bool { verifiedAt == nil || releaseOptIn != nil || delivery != nil }
}

enum NASAudioStatus: String, Codable, Hashable {
    case verified, released
}

struct NASBackupSnapshot: Sendable {
    let configuration: NASBackupConfiguration?
    let waiting: Int
    let attention: Int
    let parked: Int
    let latestSuccess: Date?
    let latestFailure: NASBackupFailure?
    let awaitingRelease: Int
    let next: (job: NASBackupJob, at: Date)?
}

/// WatchConnectivity must finish taking ownership before its callback returns.
/// The lock also serializes replay, retention and release of the same paths.
final class NASBackupStore: @unchecked Sendable {
    struct Arrival: Sendable {
        let delivery: WatchAudioSegment
        var awaitingRegistration = false
        var captureFailed = false
    }

    private struct Capture: Codable {
        let job: NASBackupJob
        let audio: Data
    }

    private let lock = NSLock()
    private let directory: URL
    private let recordingsDirectory: URL
    private let files = FileManager.default
    private var jobs: [String: NASBackupJob]?

    init(directory: URL, recordingsDirectory: URL) {
        self.directory = directory
        self.recordingsDirectory = recordingsDirectory
    }

    private var configurationFile: URL { directory.appending(path: "Destination.json") }
    private var jobsDirectory: URL { directory.appending(path: "Segments", directoryHint: .isDirectory) }
    private var arrivalsDirectory: URL { directory.appending(path: "Arrivals", directoryHint: .isDirectory) }
    private func captureFile(_ id: String) -> URL { arrivalsDirectory.appending(path: "\(id).plist") }

    func configuration() throws -> NASBackupConfiguration? {
        try lock.withLock { try readConfiguration() }
    }

    func saveConfiguration(_ configuration: NASBackupConfiguration) throws {
        try lock.withLock {
            try prepareDirectory()
            try write(JSONEncoder().encode(configuration), to: configurationFile)
        }
    }

    /// Publish the delivery metadata and bytes together before returning WC's
    /// temporary file. An unavailable queue does not prevent taking ownership.
    func receive(_ file: URL, delivery: WatchAudioSegment, at receivedAt: Date) throws -> Arrival? {
        try lock.withLock {
            let segment = delivery.identity
            let id = segment.storageID
            let queueReadable = (try? loadJobs()) != nil
            let previous = jobs?[id]
            if let digest = delivery.watchDigest {
                let claimed = digest.map { String(format: "%02x", $0) }.joined()
                guard let incoming = try readAudio(file), NASBackupReceipt.sha256(incoming) == claimed,
                      previous == nil || previous?.expected.sha256 == claimed else {
                    throw NASBackupFailure.localAudioMismatch
                }
            }
            if let previous, previous.delivery == nil { return nil }
            guard let original = sourceFile(for: segment, session: delivery.session) else {
                throw NASBackupFailure.unreadableSegment
            }
            let inbox = captureFile(id)
            if try kind(of: inbox) == nil {
                if queueReadable, previous == nil, try kind(of: original) != nil {
                    if delivery.watchDigest != nil, try readAudio(original) != readAudio(file) {
                        throw NASBackupFailure.localAudioMismatch
                    }
                    return Arrival(delivery: delivery)
                }
                guard let audio = try readAudio(file), !audio.isEmpty else { throw NASBackupFailure.unreadableSegment }
                let expected = NASBackupReceipt(segment: segment, audio: audio)
                let job: NASBackupJob
                if let previous {
                    guard previous.expected == expected else { throw NASBackupFailure.unreadableSegment }
                    job = previous
                } else {
                    job = newDelivery(delivery, expected: expected, receivedAt: receivedAt)
                }
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try prepareDirectory()
                try write(encoder.encode(Capture(job: job, audio: audio)), to: inbox, synchronize: true)
                #if DEBUG && targetEnvironment(simulator)
                NASBackupSimulatorSmoke.interrupt(at: "captured")
                #endif
            }
            try loadJobs()
            let result = try install(id)
            if (delivery.onPhone == true || delivery.watchDigest != nil), result != nil,
               try readAudio(original) != readAudio(file) { throw NASBackupFailure.localAudioMismatch }
            return result
        }
    }

    private func newDelivery(_ delivery: WatchAudioSegment, expected: NASBackupReceipt, receivedAt: Date) -> NASBackupJob {
        var job = NASBackupJob(segment: delivery.identity, expected: expected, destinationID: nil,
                               receivedAt: receivedAt, sourceSession: delivery.session, delivery: delivery)
        job.onPhone = delivery.onPhone
        do {
            if let configuration = try readConfiguration(), let since = configuration.enabledSince,
               let closedAt = delivery.closedAt, delivery.startedAt >= since,
               closedAt >= delivery.startedAt, receivedAt >= since {
                job.destinationID = configuration.endpoint.id
                job.releaseOptIn = configuration.releaseSince.flatMap {
                    delivery.startedAt >= $0 && receivedAt >= $0 ? $0 : nil
                }
            }
        } catch {
            job.captureFailed = true
        }
        return job
    }

    func recoverDeliveries() throws -> (arrivals: [Arrival], failed: Bool) {
        try lock.withLock {
            try loadJobs()
            var pending = Set(jobs?.values.filter { $0.delivery != nil }.map { $0.segment.storageID } ?? [])
            do {
                let inbox = try files.contentsOfDirectory(at: arrivalsDirectory, includingPropertiesForKeys: nil)
                pending.formUnion(inbox.filter { $0.pathExtension == "plist" }.map { $0.deletingPathExtension().lastPathComponent })
            } catch let error as CocoaError where Self.isMissing(error) {}
            var arrivals: [Arrival] = []
            var failed = false
            for id in pending {
                do {
                    if let arrival = try install(id) { arrivals.append(arrival) }
                    else if jobs?[id]?.delivery != nil { failed = true }
                } catch { failed = true }
            }
            return (arrivals, failed)
        }
    }

    func registered(_ delivery: WatchAudioSegment, discardedByUser: Bool = false) throws {
        try lock.withLock {
            let id = delivery.identity.storageID
            if discardedByUser, let original = sourceFile(for: delivery.identity, session: delivery.session) {
                try removeIfPresent(original)
            }
            try removeIfPresent(captureFile(id))
            if var job = jobs?[id], job.delivery != nil {
                job.delivery = nil
                if discardedByUser {
                    job.destinationID = nil
                    job.releaseOptIn = nil
                    try removeIfPresent(audioFile(in: folder(id)))
                }
                try persist(job)
            }
        }
    }

    private func install(_ id: String) throws -> Arrival? {
        let inbox = captureFile(id)
        let capture = try readAudio(inbox).map { try PropertyListDecoder().decode(Capture.self, from: $0) }
        guard var job = jobs?[id] ?? capture?.job else { return nil }
        try validate(job, storageID: id)
        if let capture, NASBackupReceipt(segment: job.segment, audio: capture.audio) != job.expected {
            throw NASBackupFailure.unreadableSegment
        }
        guard let delivery = job.delivery else {
            // A replay captured while the upload journal was unreadable.
            try removeIfPresent(inbox)
            return nil
        }
        guard let original = sourceFile(for: job.segment, session: job.sourceSession) else { throw NASBackupFailure.storage }
        let box = folder(id)
        let queue = audioFile(in: box)
        let installed = try readAudio(original)
        if jobs?[id] == nil {
            // An older original may already be present when the queue recovers.
            if installed != nil {
                job.destinationID = nil
                job.releaseOptIn = nil
            }
            if job.destinationID != nil {
                try files.createDirectory(at: box, withIntermediateDirectories: true)
                try persist(job, synchronize: true)
            }
        }
        guard let audio = try capture?.audio ?? readAudio(queue) ?? installed else { return nil }
        guard NASBackupReceipt(segment: job.segment, audio: audio) == job.expected,
              installed == nil || installed == audio else { throw NASBackupFailure.unreadableSegment }
        if installed == nil {
            try files.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(audio, to: original, synchronize: true)
        }
        if job.destinationID != nil, try kind(of: queue) == nil {
            try write(audio, to: queue, synchronize: true)
        }
        return Arrival(delivery: delivery, awaitingRegistration: true, captureFailed: job.captureFailed == true)
    }

    func isIdleForRenewal() throws -> Bool {
        try lock.withLock {
            _ = try readConfiguration()
            try loadJobs()
            guard let jobs, !jobs.values.contains(where: {
                $0.delivery != nil || ($0.destinationID != nil && $0.verifiedAt == nil) ||
                ($0.releaseStartedAt != nil && $0.releasedAt == nil)
            }) else { return false }
            do {
                return try !files.contentsOfDirectory(at: arrivalsDirectory, includingPropertiesForKeys: nil)
                    .contains { $0.pathExtension == "plist" }
            } catch let error as CocoaError where Self.isMissing(error) {
                return true
            }
        }
    }

    func snapshot() throws -> NASBackupSnapshot {
        try lock.withLock {
            let configuration = try readConfiguration()
            let destination = configuration?.endpoint.id
            try loadJobs()
            let all = jobs?.values.filter { $0.destinationID != nil } ?? []
            let matching = all.filter { $0.destinationID == destination }
            let pending = matching.filter { $0.verifiedAt == nil }
            let sendable = pending.filter { $0.delivery == nil && $0.attempt?.failure.needsManualRetry != true }
            // A network/service failure also delays other calls to that address.
            let cooldown = sendable.compactMap { job in
                job.attempt?.failure.isConnectionFailure == true ? job.attempt?.retryAt : nil
            }.max() ?? .distantPast
            let candidate = sendable.min {
                let lhs = $0.attempt?.retryAt ?? .distantPast
                let rhs = $1.attempt?.retryAt ?? .distantPast
                return lhs == rhs ? $0.receivedAt < $1.receivedAt : lhs < rhs
            }
            let next = candidate.map { ($0, max(cooldown, $0.attempt?.retryAt ?? .distantPast)) }
            return NASBackupSnapshot(configuration: configuration,
                                     waiting: pending.count,
                                     attention: pending.count - sendable.count,
                                     parked: all.count { $0.destinationID != destination && $0.verifiedAt == nil },
                                     latestSuccess: matching.compactMap(\.verifiedAt).max(),
                                     latestFailure: pending.compactMap(\.attempt).max { $0.triedAt < $1.triedAt }?.failure,
                                     awaitingRelease: matching.count { $0.releaseOptIn != nil && $0.verifiedAt != nil && $0.releasedAt == nil },
                                     next: configuration?.enabledSince == nil ? nil : next)
        }
    }

    func audio(for job: NASBackupJob) throws -> Data {
        try lock.withLock {
            guard let audio = try readAudio(audioFile(in: folder(job.segment.storageID))) else {
                throw NASBackupFailure.unreadableSegment
            }
            return audio
        }
    }

    /// Only the HTTPS client can supply a verified 200 with all three fields.
    func acknowledge(_ job: NASBackupJob, verified: NASBackupClient.VerifiedReceipt, at date: Date) throws {
        try lock.withLock {
            guard var done = jobs?[job.segment.storageID], done.expected == verified.receipt,
                  done.destinationID == verified.endpoint.id else { throw NASBackupFailure.invalidReceipt }
            guard done.verifiedAt == nil else { return }
            done.verifiedAt = date
            done.readback = verified.receipt
            done.verifiedTransport = verified.transport
            done.attempt = nil
            try persist(done, synchronize: true)

            // Backup-only jobs still release their redundant upload copy.
            guard done.releaseOptIn == nil else { return }
            let queued = audioFile(in: folder(done.segment.storageID))
            if let original = sourceFile(for: done.segment, session: done.sourceSession),
               let audio = try? readAudio(original), NASBackupReceipt.sha256(audio) == verified.receipt.sha256,
               (try? readAudio(queued)) == audio {
                try? files.removeItem(at: queued)
            }
        }
    }

    func requiresSuccessfulProcessing(session: String) -> Bool {
        lock.withLock {
            guard (try? loadJobs()) != nil else { return true }
            return jobs?.values.contains { $0.sourceSession == session && $0.releaseOptIn != nil && $0.releasedAt == nil } ?? false
        }
    }

    func releaseCandidates() throws -> [NASBackupJob] {
        try lock.withLock {
            try loadJobs()
            guard let configuration = try readConfiguration(), configuration.enabledSince != nil,
                  configuration.releaseSince != nil else { return [] }
            let destination = configuration.endpoint.id
            return jobs?.values.filter { canRelease($0, to: destination) } ?? []
        }
    }

    private func canRelease(_ job: NASBackupJob, to destination: String) -> Bool {
        job.destinationID == destination && job.releaseOptIn != nil && job.delivery == nil &&
            job.verifiedAt != nil && job.readback == job.expected && job.releasedAt == nil
    }

    func verifiedRecording(_ first: NASBackupJob, digests: [Int: String]) throws -> Bool {
        try lock.withLock {
            guard let session = first.sourceSession, !digests.isEmpty,
                  let destination = try readConfiguration()?.endpoint.id else { return false }
            for index in 0..<digests.count {
                guard let segment = NASBackupSegmentID(recording: session, index: index),
                      let job = jobs?[segment.storageID], job.sourceSession == session,
                      job.segment == segment, job.destinationID == destination,
                      (job.onPhone == true) == (first.onPhone == true),
                      job.verifiedAt != nil, job.delivery == nil, job.readback == job.expected,
                      digests[index] == job.expected.sha256 else { return false }
            }
            return true
        }
    }

    /// Called synchronously on the processing actor with durable transcript
    /// proof and no audio readers. Validate every raw copy before unlinking
    /// any. Only a committed release may resume with an already absent original.
    @MainActor func release(_ job: NASBackupJob, transcribedSHA256: String, at date: Date) throws -> Bool {
        try lock.withLock {
            guard var current = jobs?[job.segment.storageID], let configuration = try readConfiguration(),
                  configuration.enabledSince != nil, configuration.releaseSince != nil,
                  canRelease(current, to: configuration.endpoint.id),
                  let session = current.sourceSession,
                  !AudioFiles.isInUse(session),
                  let original = sourceFile(for: current.segment, session: session) else { return false }
            guard transcribedSHA256 == current.expected.sha256 else { throw NASBackupFailure.localAudioMismatch }

            let box = folder(current.segment.storageID)
            let copies = [original, incomingFile(in: box), libraryStage(in: box), audioFile(in: box)]
            guard try kind(of: captureFile(current.segment.storageID)) == nil else { return false }
            if let parent = try kind(of: original.deletingLastPathComponent()), parent != .typeDirectory {
                throw NASBackupFailure.localAudioMismatch
            }
            for url in copies {
                if let audio = try readAudio(url) {
                    guard NASBackupReceipt.sha256(audio) == current.expected.sha256 else {
                        throw NASBackupFailure.localAudioMismatch
                    }
                } else if url == original, current.releaseStartedAt == nil {
                    throw NASBackupFailure.localAudioMismatch
                }
            }
            if current.releaseStartedAt == nil {
                current.releaseStartedAt = date
                try persist(current, synchronize: true)
            }
            try removeIfPresent(AudioFiles.processingDirectory(session: session, segment: current.segment.segment))
            for url in copies {
                try removeIfPresent(url)
                #if DEBUG && targetEnvironment(simulator)
                if url == original { NASBackupSimulatorSmoke.interrupt(at: "unlinked") }
                #endif
            }
            current.releasedAt = date
            try persist(current)
            return true
        }
    }

    func audioStatus(session: String, index: Int) -> NASAudioStatus? {
        lock.withLock {
            guard let segment = NASBackupSegmentID(recording: session, index: index),
                  (try? loadJobs()) != nil,
                  let job = jobs?[segment.storageID], job.sourceSession == session, job.verifiedAt != nil else { return nil }
            return job.releasedAt == nil ? .verified : .released
        }
    }

    func releaseDigest(session: String, index: Int) -> String? {
        lock.withLock {
            guard let segment = NASBackupSegmentID(recording: session, index: index),
                  (try? loadJobs()) != nil, let job = jobs?[segment.storageID],
                  job.releaseOptIn != nil, job.sourceSession == session,
                  let original = sourceFile(for: segment, session: session),
                  let audio = try? readAudio(original) else { return nil }
            return NASBackupReceipt.sha256(audio)
        }
    }

    func keepsShortWatchRecording(_ session: String, endedAt: Date) -> Bool {
        lock.withLock {
            do {
                try loadJobs()
                let recording = UUID(uuidString: session)?.uuidString.lowercased()
                if jobs?.values.contains(where: { $0.segment.recording == recording }) == true { return true }
                return try readConfiguration()?.enabledSince.map { $0 <= endedAt } ?? false
            } catch { return true }
        }
    }

    @MainActor func expireAudio(session: String, indices: [Int]) {
        lock.withLock {
            guard !AudioFiles.isInUse(session), (try? loadJobs()) != nil else { return }
            for index in indices {
                guard let segment = NASBackupSegmentID(recording: session, index: index),
                      jobs?[segment.storageID]?.protectsOriginal != true,
                      (try? noCapture(for: segment)) == true,
                      let original = sourceFile(for: segment, session: session) else { continue }
                try? removeIfPresent(original)
            }
        }
    }

    @MainActor func discardUnenrolledAudio(session: String, index: Int) {
        lock.withLock {
            guard !AudioFiles.isInUse(session), (try? loadJobs()) != nil,
                  let segment = NASBackupSegmentID(recording: session, index: index), jobs?[segment.storageID] == nil,
                  let original = sourceFile(for: segment, session: session) else { return }
            try? removeIfPresent(original)
        }
    }

    private func noCapture(for segment: NASBackupSegmentID) throws -> Bool {
        try kind(of: captureFile(segment.storageID)) == nil
    }

    @MainActor func installRepair(_ repair: URL, replacing original: URL, session: String) throws -> Bool {
        try lock.withLock {
            guard !AudioFiles.isInUse(session), try kind(of: original) == .typeRegular else { return false }
            _ = try files.replaceItemAt(original, withItemAt: repair)
            return true
        }
    }

    func removeRecordingAudio(_ session: String) {
        lock.withLock {
            guard UUID(uuidString: session) != nil else { return }
            try? removeIfPresent(recordingsDirectory.appending(path: session))
        }
    }

    func failed(_ job: NASBackupJob, with failure: NASBackupFailure, at date: Date) throws {
        try lock.withLock {
            guard var waiting = jobs?[job.segment.storageID], waiting.verifiedAt == nil else { return }
            let count = (waiting.attempt?.count ?? 0) + 1
            let delay = min(900, 15 * pow(2, Double(min(count - 1, 6))))
            waiting.attempt = .init(failure: failure, triedAt: date,
                                    retryAt: failure.needsManualRetry ? nil : date.addingTimeInterval(delay),
                                    count: count)
            try persist(waiting)
        }
    }

    func retry(destination: NASBackupEndpoint, connectivityOnly: Bool = false) throws {
        try lock.withLock {
            try loadJobs()
            let pending = jobs?.values.filter { $0.destinationID == destination.id && $0.attempt != nil } ?? []
            for var job in pending {
                if connectivityOnly && job.attempt?.failure != .network && job.attempt?.failure != .offline { continue }
                job.attempt = nil
                try persist(job)
            }
        }
    }

    private func loadJobs() throws {
        guard jobs == nil else { return }
        let urls: [URL]
        do { urls = try files.contentsOfDirectory(at: jobsDirectory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where Self.isMissing(error) {
            jobs = [:]
            return
        }
        var loaded: [String: NASBackupJob] = [:]
        for url in urls where !url.lastPathComponent.hasPrefix(".") {
            let metadata = metadataFile(in: url)
            // A crash after making the directory but before committing Job.json
            // leaves no owned audio in that directory.
            guard try kind(of: metadata) != nil else { continue }
            let job = try JSONDecoder().decode(NASBackupJob.self, from: Data(contentsOf: metadata))
            try validate(job, storageID: url.lastPathComponent)
            loaded[job.segment.storageID] = job
        }
        jobs = loaded
    }

    private func validate(_ job: NASBackupJob, storageID: String) throws {
        guard let index = Int(job.segment.segment),
              NASBackupSegmentID(recording: job.segment.recording, index: index) == job.segment,
              job.segment.storageID == storageID,
              job.expected.recordingID == job.segment.recording, job.expected.segmentID == job.segment.segment,
              job.delivery.map({ $0.identity == job.segment && $0.session == job.sourceSession }) ?? true else {
            throw NASBackupFailure.storage
        }
    }

    private func readConfiguration() throws -> NASBackupConfiguration? {
        do { return try JSONDecoder().decode(NASBackupConfiguration.self, from: Data(contentsOf: configurationFile)) }
        catch let error as CocoaError where Self.isMissing(error) { return nil }
    }

    private func prepareDirectory() throws {
        var folder = directory
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try files.createDirectory(at: arrivalsDirectory, withIntermediateDirectories: true)
    }

    private func persist(_ job: NASBackupJob, synchronize: Bool = false) throws {
        let url = metadataFile(in: folder(job.segment.storageID))
        try write(JSONEncoder().encode(job), to: url, synchronize: synchronize)
        jobs?[job.segment.storageID] = job
    }

    private func write(_ data: Data, to url: URL, synchronize: Bool = false) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        if synchronize {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.synchronize()
        }
    }

    private func kind(of url: URL) throws -> FileAttributeType? {
        do { return try files.attributesOfItem(atPath: url.path(percentEncoded: false))[.type] as? FileAttributeType }
        catch let error as CocoaError where Self.isMissing(error) { return nil }
    }

    private func readAudio(_ url: URL) throws -> Data? {
        guard let kind = try kind(of: url) else { return nil }
        guard kind == .typeRegular else { throw NASBackupFailure.unreadableSegment }
        return try Data(contentsOf: url)
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try files.removeItem(at: url) }
        catch let error as CocoaError where Self.isMissing(error) { return }
    }

    private static func isMissing(_ error: CocoaError) -> Bool {
        error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    private func sourceFile(for segment: NASBackupSegmentID, session: String?) -> URL? {
        guard let session, UUID(uuidString: session)?.uuidString.lowercased() == segment.recording else { return nil }
        return recordingsDirectory.appending(path: session, directoryHint: .isDirectory).appending(path: segment.filename)
    }

    private func folder(_ id: String) -> URL { jobsDirectory.appending(path: id, directoryHint: .isDirectory) }
    private func metadataFile(in folder: URL) -> URL { folder.appending(path: "Job.json") }
    private func audioFile(in folder: URL) -> URL { folder.appending(path: "Original.m4a") }
    private func incomingFile(in folder: URL) -> URL { folder.appending(path: "Incoming.m4a") }
    private func libraryStage(in folder: URL) -> URL { folder.appending(path: "Library.m4a") }
}
