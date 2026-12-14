import AVFoundation
import CryptoKit
import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func check(_ condition: Bool, _ detail: String) throws {
    if !condition { throw TestFailure(detail) }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var closed: [ClosedSegment] = []
    private var failures: [String] = []
    private var times: [UInt64] = []
    let arrived = DispatchSemaphore(value: 0)

    var segments: [ClosedSegment] { lock.withLock { closed } }
    var errors: [String] { lock.withLock { failures } }
    var timestamps: [UInt64] { lock.withLock { times } }

    func receive(_ segment: ClosedSegment) {
        lock.withLock {
            closed.append(segment)
            times.append(DispatchTime.now().uptimeNanoseconds)
        }
        arrived.signal()
    }

    func report(_ message: String) {
        lock.withLock { failures.append(message) }
    }

    func verifyFile(_ segment: ClosedSegment) {
        do {
            let reader = try AVAudioFile(forReading: segment.url)
            defer { reader.close() }
            let length = reader.length
            let format = reader.fileFormat
            try check(length > 0 && format.sampleRate == 16_000 && format.channelCount == 1 &&
                      format.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC, "empty file or wrong format")
            let duration = segment.endedAt.timeIntervalSince(segment.startedAt)
            try check(abs(duration - Double(length) / 16_000) < 1e-6, "metadata disagrees with file length")
            let pcm = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: UInt32(length))!
            try reader.read(into: pcm, frameCount: UInt32(length))
            try check(pcm.frameLength == length, "short decode")
        } catch {
            report("\(error)")
        }
        receive(segment)
    }
}

private final class Samples: @unchecked Sendable {
    private var hash = SHA256()
    private(set) var frames = 0
    var digest: String { hash.finalize().map { String(format: "%02x", $0) }.joined() }

    func add(_ buffer: AVAudioPCMBuffer) {
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        hash.update(bufferPointer: UnsafeRawBufferPointer(samples))
        frames += samples.count
    }

    func write(_ file: AVAudioFile, _ buffer: AVAudioPCMBuffer) throws {
        add(buffer)
        try file.write(from: buffer)
    }
}

@main
struct SegmentWriterTests {
    static func main() async {
        do {
            try await execute()
        } catch {
            print("FAIL \(error)")
            exit(1)
        }
    }

    private static func execute() async throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: "synth-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        if CommandLine.arguments.contains("--paced") {
            try paced(directory)
            return
        }
        try benchmark(directory)
        if CommandLine.arguments.contains("--benchmark") { return }
        for length in [0, 1, 479_999, 480_000, 480_001, 960_000, 1_176_019] {
            try run(directory, rate: 16_000, frames: length)
        }
        try run(directory, rate: 16_000, frames: 1_440_023, chunks: [1_440_023])
        try run(directory, rate: 48_000, frames: 1_440_000)
        try run(directory, rate: 48_000, frames: 1_440_003)
        try run(directory, rate: 48_000, frames: 3_120_000, channels: 2, interleaved: true)
        try run(directory, rate: 44_100, frames: 2_734_200, channels: 2)
        try run(directory, rate: 8_000, frames: 240_001)
        print("PASS slicing, AAC decoding and exact PCM sequence")
        try changeRate(directory)
        try await deliveryOrder(directory)
        try errors(directory)
        try stalledWriter(directory)
        print("PASS all local audio tests")
    }

    private static func stalledWriter(_ directory: URL) throws {
        let events = Events()
        let first = DispatchSemaphore(value: 1)
        defer { first.signal() }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = SegmentWriter(directory: directory, sessionID: UUID(), writePCM: { file, buffer in
            if first.wait(timeout: .now()) == .success {
                started.signal()
                if release.wait(timeout: .now() + 5) != .success { throw TestFailure("append waited on disk") }
            }
            try file.write(from: buffer)
        }, onSegmentClosed: events.verifyFile, onError: events.report)
        let input = signal(frames: 4096)
        writer.append(input)
        try check(started.wait(timeout: .now() + 5) == .success, "write did not start")
        let before = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<2048 { writer.append(input) }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6
        release.signal()
        let count = writer.finish()
        let frames = try events.segments.reduce(0) { $0 + (try AVAudioFile(forReading: $1.url).length) }
        try check(events.errors == ["audio queue full"] && frames == 2048 * 4096 && count == 18,
                  "queue overflow \(events.errors) \(frames) \(count)")
        print("PASS stalled disk accepted=32MiB frames=\(frames) callbacks=\(count) explicit_overflow=1 enqueue_ms=\(elapsed)")
    }

    private static func signal(rate: Int = 16_000, frames: Int) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames))!
        fill(buffer, start: 0, count: frames)
        return buffer
    }

    private static func changeRate(_ directory: URL) throws {
        let events = Events()
        let writer = SegmentWriter(directory: directory, sessionID: UUID(),
                                   onSegmentClosed: events.verifyFile, onError: events.report)
        for rate in [48_000, 44_100, 16_000, 8_000] {
            writer.append(signal(rate: rate, frames: 10 * rate))
        }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            if writer.finish() != 2 { events.report("inconsistent count") }
        }
        let lengths = try events.segments.map { try AVAudioFile(forReading: $0.url).length }
        try check(events.errors.isEmpty && lengths == [480_000, 160_000], "rate change or racing finish \(events.errors) \(lengths)")
        print("PASS rate change 48k -> 44.1k -> 16k -> 8k, concurrent finish x8 decoded=\(lengths)")
    }

    private static func signalled(_ signal: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: signal.wait(timeout: .now() + 3) == .success)
            }
        }
    }

    private static func deliveryOrder(_ directory: URL) async throws {
        let callbacks = Events()
        let watch = Events()
        let phone = Events()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let tailWritten = DispatchSemaphore(value: 0)
        let writer = SegmentWriter(directory: directory, sessionID: UUID(), writePCM: { file, buffer in
            try file.write(from: buffer)
            if buffer.frameLength == 7 { tailWritten.signal() }
        }, onSegmentClosed: { segment in
            if segment.index == 0 {
                started.signal()
                if release.wait(timeout: .now() + 5) != .success { callbacks.report("handoff stalled") }
            }
            callbacks.verifyFile(segment)
            DispatchQueue.main.async { watch.receive(segment) }
            Task { @MainActor in phone.receive(segment) }
        }, onError: callbacks.report)
        writer.append(signal(frames: 480_000))
        try check(await signalled(started), "live handoff did not start")
        writer.append(signal(frames: 480_007))
        let continued = await signalled(tailWritten)
        let late = signal(frames: 5)
        let order = await withCheckedContinuation { continuation in
            writer.finish { count in
                continuation.resume(returning: [callbacks.segments.map(\.index), watch.segments.map(\.index),
                                                phone.segments.map(\.index), [count]])
            }
            writer.append(late)
            release.signal()
        }
        try check(continued && callbacks.errors.isEmpty, "blocked callback stopped encoding \(callbacks.errors)")
        try check(order == [[0, 1, 2], [0, 1, 2], [0, 1, 2], [3]], "finish preceded delivery \(order)")
        let lengths = try callbacks.segments.map { try AVAudioFile(forReading: $0.url).length }
        try check(lengths == [480_000, 480_000, 7], "late append or missing tail")
        print("PASS held callback, encoding continued, callback/main-queue/main-actor/finish=\(order) decoded=\(lengths)")
    }

    private static func errors(_ directory: URL) throws {
        for fault in ["open", "write", "short", "collision"] {
            let id = UUID()
            let folder = directory.appending(path: fault)
            let destination = folder.appending(path: "\(id.uuidString.lowercased())-000.m4a")
            let sentinel = Data("keep".utf8)
            if fault == "open" { try sentinel.write(to: folder) }
            if fault == "collision" {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try sentinel.write(to: destination)
            }
            let events = Events()
            let writer = SegmentWriter(directory: folder, sessionID: id, writePCM: { file, buffer in
                if buffer.frameLength == 37 {
                    if fault == "write" { throw CocoaError(.fileWriteOutOfSpace) }
                    if fault == "short" { return }
                }
                try file.write(from: buffer)
            }, onSegmentClosed: events.verifyFile, onError: events.report)
            writer.append(signal(frames: 480_000))
            writer.append(signal(frames: 1024))
            writer.append(signal(frames: 37))
            let count = writer.finish()
            let published = fault == "write" || fault == "short" ? 1 : 0
            try check(count == published && events.segments.count == count && events.errors.count == 1,
                      "failed file published or failure hidden \(fault) \(count) \(events.errors)")
            try check(writer.finish() == published && events.errors.count == 1, "failure replayed")
            if fault == "open" {
                try check(try Data(contentsOf: folder) == sentinel, "clobbered directory blocker")
            } else {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                try check(names == [destination.lastPathComponent], "partial file leaked \(fault)")
                if fault == "collision" { try check(try Data(contentsOf: destination) == sentinel, "overwrote file") }
            }
            print("PASS injected \(fault) errorCount=1 published=\(count) no extra files")
        }
    }

    private static func paced(_ directory: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let events = Events()
        let writer = SegmentWriter(directory: directory, sessionID: UUID(),
                                   onSegmentClosed: events.receive, onError: events.report)
        let start = DispatchTime.now().uptimeNanoseconds
        let total = 60 * 48_000 + 12_000
        var position = 0
        var latencies = [Double]()
        while position < total {
            let count = min(4096, total - position)
            fill(input, start: position, count: count)
            position += count
            let target = Double(position) / 48_000
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            if target > elapsed { Thread.sleep(forTimeInterval: target - elapsed) }
            let before = DispatchTime.now().uptimeNanoseconds
            writer.append(input)
            latencies.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6)
        }
        let live = events.segments.count
        let stop = DispatchTime.now().uptimeNanoseconds
        let count = writer.finish()
        let finish = Double(DispatchTime.now().uptimeNanoseconds - stop) / 1e6
        let times = events.timestamps.map { Double($0 - start) / 1e9 }
        let lengths = try events.segments.map { try AVAudioFile(forReading: $0.url).length }
        let sizes = try events.segments.map { try $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        latencies.sort()
        let p99 = latencies[latencies.count * 99 / 100]
        print("paced 60.25s 48kHz 4096 frames/tap live=\(live) files=\(count) frames=\(lengths) bytes=\(sizes)")
        print("callback_s=\(times) append_ms p99=\(p99) max=\(latencies.last!) finish_ms=\(finish)")
        try check(events.errors.isEmpty && live == 2 && count == 3 && lengths == [480_000, 480_000, 4000], "paced delivery")
        try check((30...30.5).contains(times[0]) && (60...60.5).contains(times[1]), "paced live latency")
        try check(p99 < 1, "paced enqueue p99")
        try check(finish < 500, "paced finish")
        try check(sizes.allSatisfy { $0 < 200_000 }, "file size")
        print("PASS paced")
    }

    private static func fill(_ buffer: AVAudioPCMBuffer, start: Int, count: Int) {
        buffer.frameLength = UInt32(count)
        for channel in 0..<Int(buffer.format.channelCount) {
            let data = buffer.floatChannelData![channel]
            for index in 0..<count {
                let code = UInt32(truncatingIfNeeded: start + index + 17 * channel) &* 2_654_435_761
                data[index * buffer.stride] = Float(Int32(bitPattern: code ^ (code >> 12))) / 4_294_967_296
            }
        }
    }

    private static func reference(_ format: AVAudioFormat, frames: Int) throws -> Samples {
        let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let result = Samples()
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, Int(format.sampleRate) * 30)
            let full = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count))!
            fill(full, start: offset, count: count)
            if format == target {
                result.add(full)
            } else {
                let converter = AVAudioConverter(from: format, to: target)!
                let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 480_128)!
                var error: NSError?
                var offered = false
                let status = converter.convert(to: output, error: &error) { _, state in
                    if offered {
                        state.pointee = .endOfStream
                        return nil
                    }
                    offered = true
                    state.pointee = .haveData
                    return full
                }
                if let error { throw error }
                try check(status != .error && output.frameLength > 0, "reference conversion failed")
                result.add(output)
            }
            offset += count
        }
        return result
    }

    private static func run(_ directory: URL, rate: Int, frames: Int, channels: UInt32 = 1,
                            interleaved: Bool = false, chunks: [Int] = [4096, 17, 1, 3031, 8193, 709, 1024]) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                                   channels: channels, interleaved: interleaved)!
        let expected = try reference(format, frames: frames)
        let actual = Samples()
        let id = UUID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let events = Events()
        let folder = directory.appending(path: id.uuidString)
        let writer = SegmentWriter(directory: folder, sessionID: id, startedAt: start, writePCM: actual.write,
                                   onSegmentClosed: events.verifyFile, onError: events.report)
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(chunks.max()!))!
        writer.append(input)
        var position = 0
        var chunk = 0
        while position < frames {
            let count = min(frames - position, chunks[chunk % chunks.count])
            fill(input, start: position, count: count)
            writer.append(input)
            for plane in UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList) {
                memset(plane.mData!, 0, Int(plane.mDataByteSize))
            }
            position += count
            chunk += 1
        }
        let live = expected.frames / 480_000
        for _ in 0..<live {
            try check(events.arrived.wait(timeout: .now() + 5) == .success,
                      "missing live segment for \(rate)Hz \(frames) frames \(events.errors)")
        }
        try check(events.segments.count == live, "tail sent early")
        let count = writer.finish()
        input.frameLength = 1
        writer.append(input)
        try check(writer.finish() == count, "repeated finish changed count")
        try check(events.errors.isEmpty, "\(events.errors)")
        try check(count == (expected.frames + 479_999) / 480_000 && count == events.segments.count, "extra or missing part")
        try check(actual.frames == expected.frames && actual.digest == expected.digest,
                  "PCM mismatch \(rate)Hz \(frames) frames actual \(actual.frames) reference \(expected.frames)")
        var lengths = [Int]()
        for (index, segment) in events.segments.enumerated() {
            let name = "\(id.uuidString.lowercased())-\(String(format: "%03d", index)).m4a"
            try check(segment.index == index && segment.url.lastPathComponent == name, "identity or order")
            try check(segment.startedAt == start.addingTimeInterval(Double(index * 30)), "offset drift")
            let length = Int(try AVAudioFile(forReading: segment.url).length)
            try check(length == min(480_000, expected.frames - index * 480_000), "wrong cut \(length)")
            lengths.append(length)
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        try check(files.count == count, "stray file")
        print("PASS \(rate)Hz ch=\(channels) interleaved=\(interleaved) input=\(frames) live=\(live) decoded=\(lengths) PCM_SHA256=\(actual.digest)")
    }

    private static func benchmark(_ directory: URL) throws {
        let events = Events()
        let writer = SegmentWriter(directory: directory, sessionID: UUID(),
                                   onSegmentClosed: events.receive, onError: events.report)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<4096 {
            buffer.floatChannelData![0][index] = Float(sin(Double(index) * 0.11) * 0.4)
        }
        var remaining = 120 * 48_000
        var times = [Double]()
        let start = DispatchTime.now().uptimeNanoseconds
        while remaining > 0 {
            buffer.frameLength = UInt32(min(remaining, 4096))
            let before = DispatchTime.now().uptimeNanoseconds
            writer.append(buffer)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6)
            remaining -= Int(buffer.frameLength)
        }
        let stop = DispatchTime.now().uptimeNanoseconds
        let count = writer.finish()
        let end = DispatchTime.now().uptimeNanoseconds
        times.sort()
        let speed = 120e9 / Double(end - start)
        let p99 = times[times.count * 99 / 100]
        let frames = try events.segments.map { try AVAudioFile(forReading: $0.url).length }
        let bytes = try events.segments.reduce(0) {
            $0 + (try $1.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        print("bench 120s 48000Hz mono framesPerTap=4096 calls=\(times.count) closed=\(count) frames=\(frames) bytes=\(bytes)")
        print(String(format: "append_ms median=%.4f p99=%.4f max=%.4f finish_burst_ms=%.2f speed=%.1fx",
                     times[times.count / 2], p99, times.last!, Double(end - stop) / 1e6, speed))
        try check(events.errors.isEmpty, "\(events.errors)")
        try check(count == 4 && frames == [480_000, 480_000, 480_000, 480_000], "120s count")
        try check(p99 < 1 && speed > 5, "performance budget exceeded")
    }
}
