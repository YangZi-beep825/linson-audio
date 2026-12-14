import Foundation
import Observation

/// Every recording, as the phone keeps it, and the reads the screens
/// make through `API`.
@MainActor @Observable
final class LocalStore {
    static let shared = LocalStore()

    private(set) var recordings: [String: LocalRecording] = [:]

    nonisolated static let directory = URL.documentsDirectory.appending(path: "Recordings")

    private init() {
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        loadUncachedRecordings()
    }

    // A background launch can precede the first unlock after a reboot.
    func loadUncachedRecordings() {
        let decoder = JSONDecoder()
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard recordings[id] == nil, !isDeleted(id), let data = try? Data(contentsOf: url),
                  let r = try? decoder.decode(LocalRecording.self, from: data), r.id == id else { continue }
            recordings[id] = r
        }
    }

    // MARK: - Writing

    @discardableResult
    func update(_ id: String, startedAt: Date, _ change: (inout LocalRecording) -> Void) -> Bool {
        // Deleted here: whatever the watch still sends about it is dropped,
        // or a part arriving late would bring it back as a recording that never ends.
        guard !isDeleted(id) else { return false }
        let url = file(for: id)
        var r: LocalRecording
        if let cached = recordings[id] {
            r = cached
        } else {
            do {
                r = try JSONDecoder().decode(LocalRecording.self, from: Data(contentsOf: url))
                guard r.id == id else { return false }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                r = LocalRecording(id: id, startedAt: startedAt)
            } catch { return false }
        }
        change(&r)
        recordings[id] = r
        do {
            let data = try JSONEncoder().encode(r)
            // Readable after first unlock, also for work while locked.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }

    private func file(for id: String) -> URL { Self.directory.appending(path: "\(id).json") }

    /// Early storage failures must not make an in-memory transcript sufficient
    /// to erase its input. Read the saved recording back and flush it first.
    func confirmSaved(_ expected: LocalRecording) throws {
        let url = file(for: expected.id)
        let saved = try JSONDecoder().decode(LocalRecording.self, from: Data(contentsOf: url))
        guard saved == expected else { throw NASBackupFailure.storage }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    // MARK: - The API the screens use

    func sessions() -> [SessionSummary] {
        recordings.values.sorted { $0.startedAt > $1.startedAt }.map { r in
            SessionSummary(
                id: r.id, startedAt: r.startedAt, endedAt: r.endedAt, status: r.status,
                title: r.title, summary: r.summary, segmentCount: r.segmentCount, missingSegments: r.missing,
                segmentsDone: r.transcribed.count, segmentsReceived: r.segments.count,
                lastLine: Self.transcript(r).last { $0.backchannel != true }?.text,
                highlights: r.marks.count + (r.sections?.count ?? 0),
                formatting: Pipeline.shared.tidyProgress(r),
                naming: Pipeline.shared.describingNow == r.id,
                place: Places.label(r.places)
            )
        }
    }

    func session(_ id: String) throws -> SessionDetail {
        guard let r = recordings[id] else { throw CocoaError(.fileNoSuchFile) }
        let segments = r.segments.values.sorted { $0.index < $1.index }.map { s in
            SessionDetail.Segment(
                index: s.index,
                status: s.phrases != nil ? "done" : s.failed != nil ? "failed" : "pending",
                offset: s.offset, duration: s.duration,
                hasAudio: FileManager.default.fileExists(atPath: AudioFiles.url(session: id, index: s.index).path),
                nasAudio: NASBackup.store.audioStatus(session: id, index: s.index)
            )
        }
        let blocks = Self.transcript(r)
        return SessionDetail(
            id: r.id, status: r.status, startedAt: r.startedAt, endedAt: r.endedAt,
            title: r.title, titleByUser: r.titleByUser, titleSuggestions: r.titleSuggestions,
            summary: r.summary, segmentCount: r.segmentCount, missingSegments: r.missing,
            segments: segments, blocks: blocks, highlights: r.highlights, language: r.locale,
            tidying: Pipeline.shared.tidyProgress(r), places: r.places
        )
    }

    /// Changes whenever `session(id)` would come out different, for a
    /// screen that polls it: building a long recording's page again
    /// every two seconds, while it waited for Apple's model, made it
    /// stutter under the finger.
    func sessionStamp(_ id: String) -> Int? {
        guard let r = recordings[id] else { return nil }
        var hasher = Hasher()
        hasher.combine(r)
        hasher.combine(Pipeline.shared.tidyState(id))
        return hasher.finalize()
    }

    func rename(_ id: String, to title: String) {
        guard let r = recordings[id] else { return }
        update(id, startedAt: r.startedAt) { $0.title = title; $0.titleByUser = true }
    }

    /// Recordings deleted on this iPhone, so late news from the watch about
    /// them is ignored. Kept a month.
    private var deleted: [String: Date] = UserDefaults.standard.dictionary(forKey: "deletedRecordings") as? [String: Date] ?? [:]

    func isDeleted(_ id: String) -> Bool { deleted[id] != nil }

    func delete(_ id: String) {
        recordings[id] = nil
        LiveActivities.shared.end(id)
        let monthAgo = Date.now.addingTimeInterval(-30 * 86_400)
        deleted = deleted.filter { $0.value > monthAgo }
        deleted[id] = .now
        UserDefaults.standard.set(deleted, forKey: "deletedRecordings")
        Inbox.shared.syncHistory()
        try? FileManager.default.removeItem(at: file(for: id))
        NASBackup.store.removeRecordingAudio(id)
    }

    /// Deletes the audio of recordings that were transcribed more than
    /// `days` ago. The text stays. 0 keeps everything.
    func purgeAudio(keepingDays days: Int) {
        guard days > 0 else { return }
        let cutoff = Date.now.addingTimeInterval(-Double(days) * 86_400)
        for r in recordings.values {
            guard let done = r.polishedAt, done < cutoff else { continue }
            let expired = r.segments.values.filter { $0.phrases != nil && $0.protectAudio != true }.map(\.index)
            NASBackup.store.expireAudio(session: r.id, indices: expired)
        }
    }

    func search(_ query: String) -> SearchResults {
        var sessions: [SearchResults.Session] = []
        var matches = 0
        for r in recordings.values.sorted(by: { $0.startedAt > $1.startedAt }) {
            var hits: [SearchResults.Hit] = []
            for b in Self.transcript(r) where b.backchannel != true {
                let text = b.clean ?? b.text
                if text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    hits.append(.init(start: b.start, text: text))
                }
            }
            let titleHit = r.title?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            guard !hits.isEmpty || titleHit else { continue }
            matches += max(hits.count, 1)
            sessions.append(.init(id: r.id, title: r.title, startedAt: r.startedAt, endedAt: r.endedAt, hits: Array(hits.prefix(5))))
        }
        return SearchResults(query: query, matches: matches, sessions: sessions)
    }

    func stats() -> Stats {
        let lengths = recordings.values.compactMap { r in r.endedAt.map { ($0, $0.timeIntervalSince(r.startedAt)) } }
        let weekAgo = Date.now.addingTimeInterval(-7 * 86400)
        let recent = lengths.filter { $0.0 > weekAgo }
        return Stats(
            recordings: recordings.count,
            seconds: Int(lengths.map(\.1).reduce(0, +)),
            lastSevenDays: .init(recordings: recent.count, seconds: Int(recent.map(\.1).reduce(0, +))),
            audioRetentionDays: AppConfig.shared.keepAudioDays
        )
    }

    // MARK: - Paragraphs

    static func blocks(_ r: LocalRecording) -> [Paragraphs.Block] {
        Paragraphs.blocks(Paragraphs.stitch(r.transcribed))
    }

    /// What the screens show: the server's transcript for an imported
    /// recording, else the phone's own paragraphs with their clean text.
    static func transcript(_ r: LocalRecording) -> [TranscriptBlock] {
        if let imported = r.imported { return imported }
        return blocks(r).map { b in
            TranscriptBlock(
                id: b.id, section: b.section, speaker: b.speaker, start: b.start, end: b.end, text: b.text,
                clean: b.backchannel ? b.text : (r.tidy?[b.text] ?? r.clean[b.text]), backchannel: b.backchannel,
                trimmed: r.clean[b.text]
            )
        }
    }
}
