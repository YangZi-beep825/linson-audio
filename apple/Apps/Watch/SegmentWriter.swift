import AVFoundation

/// A finished segment file, numbered within its recording session.
struct ClosedSegment: Sendable {
    let url: URL
    let index: Int
    let startedAt: Date
    let endedAt: Date
}

final class SegmentWriter: @unchecked Sendable {
    static let cutBy: TimeInterval = 30
    static let cutAfter = cutBy
    private static let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private static let pendingLimit = 32 * 1024 * 1024

    private struct Snapshot: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private enum Failure: Error {
        case invalidBuffer, conversion, incompleteFile
    }

    private let admission = NSLock()
    private var accepting = true
    private var stream: UInt64 = 0
    private var lastInput: ContinuousClock.Instant?
    private var needsTimestamp = false
    var streamID: UInt64 { admission.withLock { stream } }
    var lastFrame: ContinuousClock.Instant? { admission.withLock { lastInput } }
    private var pendingBytes = 0
    private let encoding = DispatchQueue(label: "jotto.audio.encode", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let delivery = DispatchQueue(label: "jotto.audio.deliver", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let delivering = DispatchSpecificKey<Bool>()
    private let directory: URL
    private let sessionID: UUID
    private let framesPerPart: AVAudioFrameCount
    private let writePCM: @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    private let onSegmentClosed: @Sendable (ClosedSegment) -> Void
    private let onError: @Sendable (String) -> Void

    private var failed = false
    private var converter: AVAudioConverter?
    private var inputRemaining = 0
    private let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
    private var file: AVAudioFile?
    private var pendingURL: URL?
    private var partStart: Date
    private var written: AVAudioFrameCount = 0
    private var nextIndex = 0

    init(
        directory: URL,
        sessionID: UUID,
        cutAfter _: TimeInterval = SegmentWriter.cutAfter,
        cutBy: TimeInterval = SegmentWriter.cutBy,
        startedAt: Date = .now,
        writePCM: @escaping @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) },
        onSegmentClosed: @escaping @Sendable (ClosedSegment) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.directory = directory
        self.sessionID = sessionID
        framesPerPart = AVAudioFrameCount(exactly: (cutBy * Self.format.sampleRate).rounded())
            .map { max(1, $0) } ?? AVAudioFrameCount(Self.cutBy * Self.format.sampleRate)
        partStart = startedAt
        self.writePCM = writePCM
        self.onSegmentClosed = onSegmentClosed
        self.onError = onError
        delivery.setSpecific(key: delivering, value: true)
    }

    func sealInterruption() {
        admission.withLock {
            guard accepting else { return }
            stream &+= 1
            lastInput = nil
            needsTimestamp = true
            encoding.async { self.finalize() }
        }
    }

    @discardableResult
    func append(_ buffer: AVAudioPCMBuffer, streamID: UInt64? = nil, at end: Date = .now) -> Bool {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return false }
        admission.lock()
        defer { admission.unlock() }
        guard accepting, streamID == nil || streamID == stream else { return false }
        let bytes = Int(buffer.frameLength) * Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
            * (buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount))
        guard bytes <= Self.pendingLimit - pendingBytes else {
            accepting = false
            encoding.async { self.finalize(failure: "audio queue full") }
            return false
        }
        guard let copy = Self.copy(buffer, offset: 0, count: buffer.frameLength) else {
            accepting = false
            encoding.async { self.finalize(failure: "audio input copy failed") }
            return false
        }
        let now = ContinuousClock.now
        let stalled = streamID != nil && lastInput.map { $0.duration(to: now) >= .seconds(4) } == true
        if stalled || needsTimestamp {
            let start = end.addingTimeInterval(-Double(buffer.frameLength) / buffer.format.sampleRate)
            encoding.async {
                if stalled { self.finalize() }
                self.partStart = max(self.partStart, start)
            }
            needsTimestamp = false
        }
        lastInput = now
        pendingBytes += bytes
        let snapshot = Snapshot(buffer: copy)
        encoding.async {
            defer { self.admission.withLock { self.pendingBytes -= bytes } }
            guard !self.failed else { return }
            do {
                try self.consume(snapshot.buffer)
            } catch {
                self.fail("audio write failed", error: error)
            }
        }
        return true
    }

    private static func copy(_ buffer: AVAudioPCMBuffer, offset: AVAudioFrameCount,
                             count: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: count) else { return nil }
        copy.frameLength = count
        let stride = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let input = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard stride > 0, input.count == output.count else { return nil }
        for channel in input.indices {
            guard let source = input[channel].mData, let target = output[channel].mData,
                  Int(input[channel].mDataByteSize) >= Int(offset + count) * stride,
                  Int(output[channel].mDataByteSize) >= Int(count) * stride else { return nil }
            target.copyMemory(from: source.advanced(by: Int(offset) * stride), byteCount: Int(count) * stride)
        }
        return copy
    }

    private func slice(_ buffer: AVAudioPCMBuffer, offset: AVAudioFrameCount,
                       count: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        if count == buffer.frameLength { return buffer }
        guard let part = Self.copy(buffer, offset: offset, count: count) else { throw Failure.invalidBuffer }
        return part
    }

    private func consume(_ buffer: AVAudioPCMBuffer) throws {
        if let converter, converter.inputFormat != buffer.format { try convert(nil, end: true) }
        if buffer.format == Self.format {
            try write(buffer)
            return
        }
        var offset: AVAudioFrameCount = 0
        while offset < buffer.frameLength {
            if converter == nil {
                converter = AVAudioConverter(from: buffer.format, to: Self.format)
                let ratio = buffer.format.sampleRate / Self.format.sampleRate
                inputRemaining = max(1, Int((Double(framesPerPart - written) * ratio).rounded()))
            }
            let count = min(buffer.frameLength - offset, AVAudioFrameCount(inputRemaining))
            inputRemaining -= Int(count)
            try convert(slice(buffer, offset: offset, count: count), end: inputRemaining == 0)
            offset += count
        }
    }

    private func convert(_ input: AVAudioPCMBuffer?, end: Bool) throws {
        guard let converter else { throw Failure.conversion }
        var pending = input
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if let buffer = pending {
                    pending = nil
                    state.pointee = .haveData
                    return buffer
                }
                state.pointee = end ? .endOfStream : .noDataNow
                return nil
            }
            if let error { throw error }
            guard status != .error else { throw Failure.conversion }
            if output.frameLength > 0 { try write(output) }
            if status == .endOfStream {
                self.converter = nil
                return
            }
            if status == .inputRanDry && !end { return }
            guard output.frameLength > 0 else { throw Failure.conversion }
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) throws {
        var offset: AVAudioFrameCount = 0
        while offset < buffer.frameLength {
            if file == nil {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appending(path: ".\(UUID()).m4a")
                pendingURL = url
                file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.format.sampleRate,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000
                ], commonFormat: .pcmFormatFloat32, interleaved: false)
            }
            guard let file else { throw Failure.incompleteFile }
            let count = min(buffer.frameLength - offset, framesPerPart - written)
            try writePCM(file, slice(buffer, offset: offset, count: count))
            written += count
            offset += count
            if written == framesPerPart { try closeCurrent() }
        }
    }

    private func closeCurrent() throws {
        guard let file, let pendingURL, written > 0 else { return }
        file.close()
        self.file = nil
        let check = try AVAudioFile(forReading: pendingURL)
        let valid = check.length == AVAudioFramePosition(written)
        check.close()
        guard valid else { throw Failure.incompleteFile }
        let name = "\(sessionID.uuidString.lowercased())-\(String(format: "%03d", nextIndex)).m4a"
        let url = directory.appending(path: name)
        try FileManager.default.moveItem(at: pendingURL, to: url)
        self.pendingURL = nil
        let end = partStart.addingTimeInterval(Double(written) / Self.format.sampleRate)
        let segment = ClosedSegment(url: url, index: nextIndex, startedAt: partStart, endedAt: end)
        nextIndex += 1
        partStart = end
        written = 0
        delivery.async { self.onSegmentClosed(segment) }
    }

    private func fail(_ message: String, error: Error? = nil) {
        failed = true
        admission.withLock { accepting = false }
        file?.close()
        file = nil
        if let pendingURL { try? FileManager.default.removeItem(at: pendingURL) }
        pendingURL = nil
        let detail = error.map { " \(($0 as NSError).domain) \(($0 as NSError).code)" } ?? ""
        delivery.async { self.onError(message + detail) }
    }

    private func finalize(failure: String? = nil) {
        guard !failed else { return }
        do {
            if converter != nil { try convert(nil, end: true) }
            try closeCurrent()
            if let failure { fail(failure) }
        } catch {
            fail("audio finish failed", error: error)
        }
    }

    private func stopInput() {
        admission.withLock {
            guard accepting else { return }
            accepting = false
            encoding.async { self.finalize() }
        }
    }

    @discardableResult
    func finish() -> Int {
        stopInput()
        let count = encoding.sync { nextIndex }
        if DispatchQueue.getSpecific(key: delivering) == nil { delivery.sync {} }
        return count
    }

    func finish(_ completion: @escaping @MainActor @Sendable (Int) -> Void) {
        stopInput()
        encoding.async {
            let count = self.nextIndex
            self.delivery.async { DispatchQueue.main.async { completion(count) } }
        }
    }
}

/// Peak level of the audio since it was last read, for the level bars on
/// the watch and the phone's Live screen. Written on the audio thread,
/// read on the main actor.
final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Float = 0

    func add(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        var sum: Float = 0
        let n = Int(buffer.frameLength)
        for i in stride(from: 0, to: n, by: 2) { sum += samples[i] * samples[i] }
        let rms = sqrt(sum / Float(max(1, n / 2)))
        lock.lock()
        peak = max(peak, rms)
        lock.unlock()
    }

    /// 0…1 on a rough speech scale (−50 dB … −10 dB).
    func take() -> Float {
        lock.lock()
        let value = peak
        peak = 0
        lock.unlock()
        let db = 20 * log10(max(value, 1e-6))
        return min(1, max(0, (db + 50) / 40))
    }
}
