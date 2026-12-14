import AVFoundation
import Foundation
import Security
import XCTest
@testable import Jotto

@MainActor
final class NASBackupTests: XCTestCase {
    func testRenewalWaitsForUnregisteredAudioWithoutDestination() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = folder.appending(path: "Queue")
        let recordings = folder.appending(path: "Sessions")
        let store = NASBackupStore(directory: queue, recordingsDirectory: recordings)
        let segment = try XCTUnwrap(NASBackupSegmentID(recording: UUID().uuidString, index: 0))
        let audio = try NASBackup.syntheticTone()
        let incoming = folder.appending(path: "test.m4a")
        try audio.write(to: incoming)
        let delivery = WatchAudioSegment(session: segment.recording, identity: segment, sessionStartedAt: .now,
                                         offset: 0, duration: 1, closedAt: .now)
        XCTAssertTrue(try store.isIdleForRenewal())
        XCTAssertNotNil(try store.receive(incoming, delivery: delivery, at: .now))
        XCTAssertEqual(try store.snapshot().waiting, 0)
        XCTAssertFalse(try store.isIdleForRenewal())
        let reopened = NASBackupStore(directory: queue, recordingsDirectory: recordings)
        XCTAssertFalse(try reopened.isIdleForRenewal())
        try reopened.registered(delivery)
        XCTAssertTrue(try reopened.isIdleForRenewal())
        let retained = recordings.appending(path: segment.recording).appending(path: segment.filename)
        XCTAssertEqual(try Data(contentsOf: retained), audio)
        try Data("invalid".utf8).write(to: queue.appending(path: "Destination.json"))
        XCTAssertThrowsError(try reopened.isIdleForRenewal())
    }

    func testRenewalHoldExpiresWithoutUserAction() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let date = Date(timeIntervalSince1970: 1800000000)
        XCTAssertFalse(ProfileReceipt.Hold.active(at: date, defaults: store))
        ProfileReceipt.Hold.begin(at: date, defaults: store)
        let restored = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(ProfileReceipt.Hold.active(at: date, defaults: restored))
        XCTAssertTrue(ProfileReceipt.Hold.active(at: date.addingTimeInterval(29.99), defaults: restored))
        XCTAssertFalse(ProfileReceipt.Hold.active(at: date.addingTimeInterval(30), defaults: restored))
        XCTAssertFalse(ProfileReceipt.Hold.active(at: date.addingTimeInterval(-100), defaults: restored))
    }

    func testTranscriptionReadsExactAACFramesAndRejectsTruncation() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Segment.m4a")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        for frames: AVAudioFrameCount in [8_000, 16_384, 99_200, 479_999, 480_000] {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            for index in 0..<Int(frames) {
                samples[index] = 0.2 * sin(Float(index) * 0.17)
            }
            let writer = try AVAudioFile(forWriting: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000
            ])
            try writer.write(from: buffer)
            writer.close()
            let decoded = try QwenTranscriber.load(file)
            XCTAssertEqual(decoded.count, Int(frames))
            XCTAssertTrue(decoded.suffix(128).contains { abs($0) > 0.01 })
        }
        let payload = try Data(contentsOf: file)
        try payload.prefix(32).write(to: file, options: .atomic)
        XCTAssertThrowsError(try QwenTranscriber.load(file))
    }

    func testOptInPersistentJobsAndDestinationIsolation() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queueDirectory = directory.appending(path: "Backup")
        let recordings = directory.appending(path: "Sessions", directoryHint: .isDirectory)
        let id = NASBackupSegmentID(recording: UUID().uuidString, index: 6)!
        let file = recordings.appending(path: id.recording).appending(path: id.filename)
        let audio = try NASBackup.syntheticTone()
        let incoming = directory.appending(path: "Synthetic.m4a")
        try audio.write(to: incoming)
        let store = NASBackupStore(directory: queueDirectory, recordingsDirectory: recordings)
        let enabled = Date.now
        let started = enabled.addingTimeInterval(1)
        let closed = started.addingTimeInterval(1)
        let destination = try NASBackupEndpoint("https://localhost:38765/destination-a")
        let other = try NASBackupEndpoint("https://localhost:38765/destination-b")
        func receive(_ segment: NASBackupSegmentID, started: Date, closed: Date, received: Date) throws {
            let delivery = WatchAudioSegment(session: segment.recording, identity: segment, sessionStartedAt: started,
                                             offset: 0, duration: 1, closedAt: closed)
            XCTAssertNotNil(try store.receive(incoming, delivery: delivery, at: received))
            try store.registered(delivery)
        }
        let historical = NASBackupSegmentID(recording: UUID().uuidString, index: 0)!
        try receive(historical, started: started, closed: closed, received: closed)
        try store.saveConfiguration(.init(endpoint: destination, enabledSince: enabled))
        for (begin, end, receiveAt) in [(enabled.addingTimeInterval(-1), closed, closed),
                                        (started, closed, enabled.addingTimeInterval(-1)), (started, enabled, closed)] {
            try receive(NASBackupSegmentID(recording: UUID().uuidString, index: 0)!, started: begin, closed: end, received: receiveAt)
        }
        try receive(historical, started: started, closed: closed, received: closed)
        XCTAssertEqual(try store.snapshot().waiting, 0)
        try receive(id, started: started, closed: closed, received: closed)
        XCTAssertFalse(try store.isIdleForRenewal())
        let delivery = WatchAudioSegment(session: id.recording, identity: id, sessionStartedAt: started, offset: 0,
                                         duration: 1, closedAt: closed)
        XCTAssertNil(try store.receive(incoming, delivery: delivery, at: closed))

        let reopened = NASBackupStore(directory: queueDirectory, recordingsDirectory: recordings)
        let first = try XCTUnwrap(reopened.snapshot().next?.job)
        XCTAssertEqual(first.segment.segment, "006")
        XCTAssertEqual(first.expected, NASBackupReceipt(segment: id, audio: audio))
        XCTAssertEqual(try reopened.audio(for: first), audio)
        try reopened.saveConfiguration(.init(endpoint: destination, enabledSince: nil))
        XCTAssertNil(try reopened.snapshot().next)
        XCTAssertEqual(try reopened.snapshot().waiting, 1)
        try reopened.saveConfiguration(.init(endpoint: other, enabledSince: closed))
        XCTAssertNil(try reopened.snapshot().next)
        XCTAssertEqual(try reopened.snapshot().parked, 1)
        XCTAssertFalse(try reopened.isIdleForRenewal())
        XCTAssertNil(try reopened.receive(incoming, delivery: delivery, at: closed))
        try reopened.saveConfiguration(.init(endpoint: destination, enabledSince: closed))

        try reopened.failed(first, with: .offline, at: closed)
        let afterFailure = NASBackupStore(directory: queueDirectory, recordingsDirectory: recordings)
        let delayed = try XCTUnwrap(afterFailure.snapshot().next)
        XCTAssertGreaterThan(delayed.at, closed)
        XCTAssertEqual(try afterFailure.snapshot().latestFailure, .offline)
        XCTAssertNil(try afterFailure.snapshot().latestSuccess)
        let body = try JSONEncoder().encode(first.expected)
        let created = HTTPURLResponse(url: destination.url, statusCode: 201, httpVersion: nil, headerFields: nil)!
        XCTAssertNil(try NASBackupClient.verifyReceipt(body, response: created, endpoint: destination, expected: first.expected))
        XCTAssertEqual(try afterFailure.audio(for: first), audio)
        let response = HTTPURLResponse(url: destination.url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let verified = try XCTUnwrap(NASBackupClient.verifyReceipt(body, response: response, endpoint: destination, expected: first.expected))
        try afterFailure.acknowledge(delayed.job, verified: verified, at: closed)
        let afterReceipt = NASBackupStore(directory: queueDirectory, recordingsDirectory: recordings)
        XCTAssertEqual(try afterReceipt.snapshot().latestSuccess, closed)
        XCTAssertEqual(try afterReceipt.snapshot().waiting, 0)
        XCTAssertTrue(try afterReceipt.isIdleForRenewal())
        XCTAssertNil(try afterReceipt.snapshot().next)
        XCTAssertNil(try afterReceipt.receive(incoming, delivery: delivery, at: closed))
        XCTAssertThrowsError(try afterReceipt.audio(for: first))
        XCTAssertEqual(try Data(contentsOf: file), audio)
    }

    func testReadbackKeepsQueueCopyIfLibraryFileChanged() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recordings = directory.appending(path: "Sessions", directoryHint: .isDirectory)
        let queue = directory.appending(path: "Queue", directoryHint: .isDirectory)
        let id = NASBackupSegmentID(recording: UUID().uuidString, index: 0)!
        let session = recordings.appending(path: id.recording, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let file = session.appending(path: id.filename)
        let audio = try NASBackup.syntheticTone()
        let incoming = directory.appending(path: "Synthetic.m4a")
        try audio.write(to: incoming)
        let endpoint = try NASBackupEndpoint("https://localhost:38765/local-check")
        let store = NASBackupStore(directory: queue, recordingsDirectory: recordings)
        let now = Date.now
        try store.saveConfiguration(.init(endpoint: endpoint, enabledSince: now))
        let delivery = WatchAudioSegment(session: id.recording, identity: id, sessionStartedAt: now, offset: 0,
                                         duration: 0.5, closedAt: now.addingTimeInterval(0.5))
        XCTAssertNotNil(try store.receive(incoming, delivery: delivery, at: now.addingTimeInterval(0.5)))
        try store.registered(delivery)
        let job = try XCTUnwrap(store.snapshot().next?.job)
        let response = HTTPURLResponse(url: endpoint.url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let body = try JSONEncoder().encode(job.expected)
        let verified = try XCTUnwrap(NASBackupClient.verifyReceipt(body, response: response, endpoint: endpoint, expected: job.expected))
        let changed = audio + Data([0])
        try changed.write(to: file)
        try store.acknowledge(job, verified: verified, at: now)
        let reopened = NASBackupStore(directory: queue, recordingsDirectory: recordings)
        XCTAssertEqual(try reopened.snapshot().latestSuccess, now)
        XCTAssertEqual(try reopened.audio(for: job), audio)
        XCTAssertEqual(try Data(contentsOf: file), changed)
    }

    func testHTTPSAndReceiptVerification() throws {
        for invalid in ["http://localhost/path", "https://user:password@localhost/path",
                        "https://localhost/path?key=x", "https://localhost/path#fragment", "https://localhost:65536/path"] {
            XCTAssertThrowsError(try NASBackupEndpoint(invalid))
        }
        let endpoint = try NASBackupEndpoint(" https://LOCALHOST:443/segments ")
        XCTAssertEqual(endpoint.url.absoluteString, "https://localhost/segments")
        let id = NASBackupSegmentID(recording: UUID().uuidString, index: 0)!
        let expected = NASBackupReceipt(segment: id, audio: try NASBackup.syntheticTone())
        let valid = try JSONEncoder().encode(expected)
        let validFields = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: String])
        for code in [200, 201] {
            let response = HTTPURLResponse(url: endpoint.url, statusCode: code, httpVersion: nil, headerFields: nil)!
            let verified = try NASBackupClient.verifyReceipt(valid, response: response, endpoint: endpoint, expected: expected)
            XCTAssertEqual(verified?.receipt, code == 200 ? expected : nil)
            for field in validFields.keys {
                var changed = validFields
                changed[field] = "mismatch"
                let wrong = try JSONSerialization.data(withJSONObject: changed)
                XCTAssertThrowsError(try NASBackupClient.verifyReceipt(wrong, response: response, endpoint: endpoint, expected: expected))
                changed.removeValue(forKey: field)
                let missing = try JSONSerialization.data(withJSONObject: changed)
                XCTAssertThrowsError(try NASBackupClient.verifyReceipt(missing, response: response, endpoint: endpoint, expected: expected))
            }
        }
        for code in [202, 204, 206, 301, 307, 401, 409, 503] {
            let response = HTTPURLResponse(url: endpoint.url, statusCode: code, httpVersion: nil, headerFields: nil)!
            XCTAssertThrowsError(try NASBackupClient.verifyReceipt(valid, response: response, endpoint: endpoint, expected: expected))
        }
    }

    func testLiveTLSRejectsRedirectAndWrongHash() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LINSON_TLS_FIXTURE"] == "1")
        let client = NASBackupClient()
        let audio = try NASBackup.syntheticTone()
        let segment = NASBackupSegmentID(recording: UUID().uuidString, index: 0)!
        let expected = NASBackupReceipt(segment: segment, audio: audio)
        let failures: [(String, NASBackupFailure)] = [
            ("redirect", .redirected), ("bad-receipt", .invalidReceipt),
            ("missing-receipt", .invalidReceipt), ("other-2xx", .http(202)),
            ("created-only", .awaitingReadback),
        ]
        for (path, failure) in failures {
            let endpoint = try NASBackupEndpoint("https://localhost:38765/\(path)")
            do {
                _ = try await client.upload(to: endpoint, key: Self.fixtureKey, segment: segment, audio: audio, expected: expected)
                XCTFail("Unexpected acceptance of an invalid receipt")
            } catch let error as NASBackupFailure {
                XCTAssertEqual(error, failure)
            }
        }
        let url = URL(string: "https://localhost:38765/results")!
        let (data, _) = try await URLSession.shared.data(from: url)
        let counts = try JSONDecoder().decode([String: Int].self, from: data)
        XCTAssertGreaterThan(counts["redirects_offered", default: 0], 0)
        XCTAssertEqual(counts["redirect_target_hits", default: 0], 0)
    }

    func testPrivateTLSRouteRejectsOtherTrustedKeyBeforePOST() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LINSON_TLS_FIXTURE"] == "1")
        let endpoint = try NASBackupEndpoint("https://localhost:38765/pin")
        let certURL = URL(string: "https://localhost:38765/test-certificate")!
        let (certificateData, _) = try await URLSession.shared.data(from: certURL)
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, certificateData as CFData))
        let key = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let keyBytes = try XCTUnwrap(SecKeyCopyExternalRepresentation(key, nil)) as Data
        let match = NASBackupReceipt.sha256(keyBytes)
        let audio = try NASBackup.syntheticTone()
        let segment = NASBackupSegmentID(recording: UUID().uuidString, index: 0)!
        let expected = NASBackupReceipt(segment: segment, audio: audio)
        let startingCount = try await fixtureCounts()["unique_segments", default: 0]

        let mismatch = NASBackupClient(pinnedHosts: ["localhost": String(repeating: "0", count: 64)])
        do {
            _ = try await mismatch.upload(to: endpoint, key: Self.fixtureKey, segment: segment, audio: audio, expected: expected)
            XCTFail("The TLS peer did not match the configured key")
        } catch {
            XCTAssertEqual(NASBackupFailure.networkError(error), .tls)
        }
        let afterRejection = try await fixtureCounts()
        XCTAssertEqual(afterRejection["unique_segments", default: 0], startingCount)

        let trusted = NASBackupClient(pinnedHosts: ["localhost": match])
        let verified = try await trusted.upload(to: endpoint, key: Self.fixtureKey, segment: segment, audio: audio, expected: expected)
        XCTAssertEqual(verified.receipt, expected)
        let afterAcceptance = try await fixtureCounts()
        XCTAssertEqual(afterAcceptance["unique_segments", default: 0], startingCount + 1)
        XCTAssertEqual(afterAcceptance["verified_readbacks", default: 0], afterRejection["verified_readbacks", default: 0] + 1)
    }

    private func fixtureCounts() async throws -> [String: Int] {
        let url = URL(string: "https://localhost:38765/results")!
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode([String: Int].self, from: data)
    }

    func testIncomingWatchFileRetriesLostReceiptWithoutDuplicateBackup() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LINSON_TLS_FIXTURE"] == "1")
        let backup = NASBackup.shared
        let recording = UUID().uuidString.lowercased()
        let endpoint = "https://localhost:38765/readback-retry/\(recording)"
        try backup.save(address: endpoint, key: Self.fixtureKey)
        XCTAssertNil(backup.snapshot?.configuration?.enabledSince)
        try backup.setEnabled(true)
        defer { try? backup.setEnabled(false) }
        let started = Date.now
        let id = NASBackupSegmentID(recording: recording, index: 0)!
        let tone = try NASBackup.syntheticTone()
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Incoming.m4a")
        let duplicate = directory.appending(path: "Duplicate.m4a")
        try tone.write(to: file)
        try tone.write(to: duplicate)
        let metadata: [String: Any] = ["kind": "audio", "session": recording, "index": 0,
                                       "sessionStartedAt": started.timeIntervalSince1970,
                                       "offset": 0.0, "duration": 0.5,
                                       "segmentClosedAt": started.addingTimeInterval(0.5).timeIntervalSince1970]
        Inbox.shared.receiveWatchFile(file, metadata: metadata, receivedAt: started.addingTimeInterval(1))
        XCTAssertEqual(try NASBackup.store.snapshot().waiting, 1)
        Inbox.shared.receiveWatchFile(duplicate, metadata: metadata, receivedAt: started.addingTimeInterval(1))
        XCTAssertEqual(try NASBackup.store.snapshot().waiting, 1)
        let original = AudioFiles.url(session: id.recording, index: 0)
        let failureDeadline = Date.now.addingTimeInterval(10)
        while backup.snapshot?.latestFailure == nil, Date.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNotNil(backup.snapshot?.latestFailure)
        XCTAssertNil(backup.snapshot?.latestSuccess)
        let pending = try XCTUnwrap(NASBackup.store.snapshot().next?.job)
        XCTAssertEqual(try NASBackup.store.audio(for: pending), tone)
        XCTAssertEqual(try Data(contentsOf: original), tone)

        let deadline = Date.now.addingTimeInterval(30)
        while backup.snapshot?.latestSuccess == nil, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNotNil(backup.snapshot?.latestSuccess)
        XCTAssertEqual(backup.snapshot?.waiting, 0)
        XCTAssertThrowsError(try NASBackup.store.audio(for: pending))
        XCTAssertEqual(try Data(contentsOf: original), tone)
        let url = URL(string: "https://localhost:38765/results")!
        let (data, _) = try await URLSession.shared.data(from: url)
        let counts = try JSONDecoder().decode([String: Int].self, from: data)
        XCTAssertGreaterThan(counts["lost_receipts", default: 0], 0)
        XCTAssertGreaterThan(counts["repeat_requests", default: 0], 0)
        XCTAssertEqual(counts["invalid_contract", default: 0], 0)
    }

    private static let fixtureKey = "Jotto-Simulator-Fixture-Only"
}
