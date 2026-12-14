import Foundation

/// Where each recording's audio lives on the phone: the watch's segment
/// files, as they arrived, under Documents/Sessions/<id>/000.m4a.
enum AudioFiles {
    nonisolated static let directory = URL.documentsDirectory.appending(path: "Sessions")

    nonisolated static func url(session: String, index: Int) -> URL {
        directory.appending(path: session).appending(path: String(format: "%03d.m4a", index))
    }

    nonisolated static func processingDirectory(session: String, segment: String) -> URL {
        URL.temporaryDirectory.appending(path: "JottoProcessing/\(session)/\(segment)", directoryHint: .isDirectory)
    }

    /// Give derived audio a segment-scoped location so an interrupted processing
    /// step leaves a temporary file that can be reclaimed with that segment.
    nonisolated static func processingFile(for source: URL, named name: String) throws -> URL {
        let session = source.deletingLastPathComponent().lastPathComponent
        let segment = source.deletingPathExtension().lastPathComponent
        guard UUID(uuidString: session) != nil, let index = Int(segment), index >= 0, index <= Int32.max else {
            return URL.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(name)")
        }
        let directory = processingDirectory(session: session, segment: segment)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: name)
    }

    @MainActor private static var uses: [String: Int] = [:]

    @MainActor static func isInUse(_ session: String) -> Bool { uses[session.lowercased()] != nil }

    /// The player keeps its lease through playback and waveform loading. An
    /// export retains one across all of its asynchronous AVFoundation reads.
    @MainActor final class ReadLease {
        private let session: String

        init(_ session: String) {
            self.session = session.lowercased()
            AudioFiles.uses[self.session, default: 0] += 1
        }

        isolated deinit {
            guard let count = AudioFiles.uses[session] else { return }
            if count == 1 {
                AudioFiles.uses[session] = nil
                Task { @MainActor in NASBackup.shared.audioReaderFinished() }
            } else {
                uses[session] = count - 1
            }
        }
    }
}
