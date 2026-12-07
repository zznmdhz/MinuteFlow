@preconcurrency import AVFoundation
import Foundation
import os

/// Fixed-capacity, lock-protected circular buffer for 16 kHz mono Int16 PCM bytes.
/// Default 64 KB holds 2.0 seconds of audio (32,000 bytes/sec), feeding 100 ms
/// (3,200-byte) WebSocket frames without per-packet heap allocations.
final class PCM16RingBuffer: Sendable {
    static let targetSampleRate: Double = 16_000
    static let bytesPerSample = 2
    static let defaultFrameDurationMs = 100
    static let defaultFrameByteCount = 3_200 // 16,000 Hz * 0.1s * 2 bytes
    static let defaultCapacityBytes = 65_536 // 64 KB

    private struct Storage {
        var bytes: [UInt8]
        var readIndex: Int = 0
        var writeIndex: Int = 0
        var count: Int = 0
        var droppedBytes: Int64 = 0

        init(capacity: Int) {
            self.bytes = [UInt8](repeating: 0, count: max(4_096, capacity))
        }
    }

    private let capacity: Int
    private let state: OSAllocatedUnfairLock<Storage>

    init(capacityBytes: Int = PCM16RingBuffer.defaultCapacityBytes) {
        let resolved = max(4_096, capacityBytes)
        self.capacity = resolved
        self.state = OSAllocatedUnfairLock(initialState: Storage(capacity: resolved))
    }

    var availableBytes: Int {
        state.withLock { $0.count }
    }

    var droppedBytes: Int64 {
        state.withLock { $0.droppedBytes }
    }

    /// Appends raw PCM16 bytes. If the buffer overflows, oldest bytes are overwritten
    /// so live streaming stays bounded in memory and low-latency.
    func write(_ source: UnsafeRawBufferPointer) {
        guard !source.isEmpty else { return }
        let raw = UncheckedRawBuffer(buffer: source)
        state.withLock { storage in
            let src = raw.buffer
            let total = src.count
            if total >= capacity {
                // Keep only the newest `capacity` bytes.
                let overflow = storage.count + (total - capacity)
                storage.droppedBytes += Int64(overflow)
                let startOffset = total - capacity
                storage.bytes.withUnsafeMutableBytes { dst in
                    dst.baseAddress?.copyMemory(
                        from: src.baseAddress!.advanced(by: startOffset),
                        byteCount: capacity
                    )
                }
                storage.readIndex = 0
                storage.writeIndex = 0
                storage.count = capacity
                return
            }

            let freeSpace = capacity - storage.count
            if total > freeSpace {
                let drop = total - freeSpace
                storage.readIndex = (storage.readIndex + drop) % capacity
                storage.count -= drop
                storage.droppedBytes += Int64(drop)
            }

            let firstChunk = min(total, capacity - storage.writeIndex)
            storage.bytes.withUnsafeMutableBytes { dst in
                dst.baseAddress!.advanced(by: storage.writeIndex)
                    .copyMemory(from: src.baseAddress!, byteCount: firstChunk)
                if firstChunk < total {
                    let remainder = total - firstChunk
                    dst.baseAddress!.copyMemory(
                        from: src.baseAddress!.advanced(by: firstChunk),
                        byteCount: remainder
                    )
                }
            }
            storage.writeIndex = (storage.writeIndex + total) % capacity
            storage.count += total
        }
    }

    func write(_ data: Data) {
        data.withUnsafeBytes { write($0) }
    }

    /// Reads an exact frame of `byteCount` bytes if available, else returns nil.
    func readExactFrame(byteCount: Int = PCM16RingBuffer.defaultFrameByteCount) -> Data? {
        guard byteCount > 0 else { return nil }
        return state.withLock { storage in
            guard storage.count >= byteCount else { return nil }
            var out = Data(count: byteCount)
            out.withUnsafeMutableBytes { dst in
                readUnlocked(&storage, into: dst.baseAddress!, count: byteCount)
            }
            return out
        }
    }

    /// Drains up to `maxBytes` (or all currently available bytes if nil).
    func drain(maxBytes: Int? = nil) -> Data {
        state.withLock { storage in
            let toRead = maxBytes.map { min($0, storage.count) } ?? storage.count
            guard toRead > 0 else { return Data() }
            var out = Data(count: toRead)
            out.withUnsafeMutableBytes { dst in
                readUnlocked(&storage, into: dst.baseAddress!, count: toRead)
            }
            return out
        }
    }

    func reset() {
        state.withLock { storage in
            storage.readIndex = 0
            storage.writeIndex = 0
            storage.count = 0
        }
    }

    private func readUnlocked(_ storage: inout Storage, into dst: UnsafeMutableRawPointer, count: Int) {
        let firstChunk = min(count, capacity - storage.readIndex)
        storage.bytes.withUnsafeBytes { src in
            dst.copyMemory(from: src.baseAddress!.advanced(by: storage.readIndex), byteCount: firstChunk)
            if firstChunk < count {
                let remainder = count - firstChunk
                dst.advanced(by: firstChunk).copyMemory(from: src.baseAddress!, byteCount: remainder)
            }
        }
        storage.readIndex = (storage.readIndex + count) % capacity
        storage.count -= count
    }
}

/// Fixed-memory rolling window (default 10 seconds @ 16 kHz mono Int16 = 320 KB)
/// for extracting clean 2–5s speaker slices for Cloud Voiceprint verification/enrollment
/// without touching disk.
final class RollingPCM16SliceBuffer: Sendable {
    static let defaultDurationSeconds: TimeInterval = 10.0
    static let sampleRate: Int = 16_000
    static let defaultCapacityBytes: Int = 320_000 // 10s * 16,000 * 2 bytes

    private struct Storage {
        var bytes: [UInt8]
        var writeIndex: Int = 0
        var count: Int = 0
        var totalWrittenBytes: Int64 = 0

        init(capacity: Int) {
            self.bytes = [UInt8](repeating: 0, count: max(3_200, capacity))
        }
    }

    private let capacity: Int
    private let state: OSAllocatedUnfairLock<Storage>

    init(durationSeconds: TimeInterval = RollingPCM16SliceBuffer.defaultDurationSeconds) {
        let rawCapacity = Int((max(1.0, durationSeconds) * Double(Self.sampleRate * 2)).rounded())
        let aligned = rawCapacity - (rawCapacity % 2)
        self.capacity = max(3_200, aligned)
        self.state = OSAllocatedUnfairLock(initialState: Storage(capacity: self.capacity))
    }

    var availableDuration: TimeInterval {
        let bytes = state.withLock { $0.count }
        return Double(bytes) / Double(Self.sampleRate * 2)
    }

    func append(_ source: UnsafeRawBufferPointer) {
        guard !source.isEmpty else { return }
        let raw = UncheckedRawBuffer(buffer: source)
        state.withLock { storage in
            let src = raw.buffer
            let total = src.count
            storage.totalWrittenBytes += Int64(total)
            if total >= capacity {
                let startOffset = total - capacity
                storage.bytes.withUnsafeMutableBytes { dst in
                    dst.baseAddress?.copyMemory(
                        from: src.baseAddress!.advanced(by: startOffset),
                        byteCount: capacity
                    )
                }
                storage.writeIndex = 0
                storage.count = capacity
                return
            }

            let firstChunk = min(total, capacity - storage.writeIndex)
            storage.bytes.withUnsafeMutableBytes { dst in
                dst.baseAddress!.advanced(by: storage.writeIndex)
                    .copyMemory(from: src.baseAddress!, byteCount: firstChunk)
                if firstChunk < total {
                    let remainder = total - firstChunk
                    dst.baseAddress!.copyMemory(
                        from: src.baseAddress!.advanced(by: firstChunk),
                        byteCount: remainder
                    )
                }
            }
            storage.writeIndex = (storage.writeIndex + total) % capacity
            storage.count = min(capacity, storage.count + total)
        }
    }

    func append(_ data: Data) {
        data.withUnsafeBytes { append($0) }
    }

    /// Returns the most recent `seconds` of raw 16 kHz mono Int16 PCM bytes.
    func extractRecentPCM16(seconds: TimeInterval) -> Data {
        guard seconds > 0 else { return Data() }
        let requested = Int((seconds * Double(Self.sampleRate * 2)).rounded())
        let alignedRequest = requested - (requested % 2)
        return state.withLock { storage in
            let count = min(storage.count, alignedRequest)
            guard count > 0 else { return Data() }
            let start = (storage.writeIndex - count + capacity) % capacity
            var out = Data(count: count)
            out.withUnsafeMutableBytes { dst in
                storage.bytes.withUnsafeBytes { src in
                    let firstChunk = min(count, capacity - start)
                    dst.baseAddress!.copyMemory(from: src.baseAddress!.advanced(by: start), byteCount: firstChunk)
                    if firstChunk < count {
                        dst.baseAddress!.advanced(by: firstChunk)
                            .copyMemory(from: src.baseAddress!, byteCount: count - firstChunk)
                    }
                }
            }
            return out
        }
    }

    /// Returns an in-memory RIFF/WAVE (16 kHz mono Int16) payload for REST voiceprint APIs.
    func extractRecentWAV(seconds: TimeInterval) -> Data {
        let pcm = extractRecentPCM16(seconds: seconds)
        guard !pcm.isEmpty else { return Data() }
        return Self.wrapAsWAV(pcm16: pcm, sampleRate: UInt32(Self.sampleRate), channels: 1)
    }

    func reset() {
        state.withLock { storage in
            storage.writeIndex = 0
            storage.count = 0
            storage.totalWrittenBytes = 0
        }
    }

    static func wrapAsWAV(pcm16: Data, sampleRate: UInt32 = 16_000, channels: UInt16 = 1) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm16.count)
        let riffSize = 36 &+ dataSize

        var wav = Data(capacity: 44 + pcm16.count)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        wav.appendLittleEndian(riffSize)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        wav.appendLittleEndian(UInt32(16))
        wav.appendLittleEndian(UInt16(1)) // PCM
        wav.appendLittleEndian(channels)
        wav.appendLittleEndian(sampleRate)
        wav.appendLittleEndian(byteRate)
        wav.appendLittleEndian(blockAlign)
        wav.appendLittleEndian(bitsPerSample)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        wav.appendLittleEndian(dataSize)
        wav.append(pcm16)
        return wav
    }
}

/// Reusable resampler converting arbitrary `AVAudioPCMBuffer` formats to 16 kHz mono Int16 PCM
/// without allocating a fresh `AVAudioPCMBuffer` or helper object on every audio callback.
final class PCM16Resampler: @unchecked Sendable {
    private let lock = NSLock()
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var scratchBuffer: AVAudioPCMBuffer?

    init(targetSampleRate: Double = PCM16RingBuffer.targetSampleRate) {
        self.outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        )!
    }

    /// Converts `inputBuffer` into 16 kHz mono Int16 PCM and passes the contiguous raw bytes
    /// directly to `consumer` (e.g., `PCM16RingBuffer.write(_:)`), avoiding heap copies.
    @discardableResult
    func convert(
        _ inputBuffer: AVAudioPCMBuffer,
        consumer: (UnsafeRawBufferPointer) -> Void
    ) throws -> Int {
        guard inputBuffer.frameLength > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        if inputBuffer.format == outputFormat, let channel = inputBuffer.int16ChannelData?[0] {
            let byteCount = Int(inputBuffer.frameLength) * MemoryLayout<Int16>.size
            consumer(UnsafeRawBufferPointer(start: channel, count: byteCount))
            return byteCount
        }

        let activeConverter = try resolveConverter(for: inputBuffer.format)
        let ratio = outputFormat.sampleRate / max(1, inputBuffer.format.sampleRate)
        let neededCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 64
        let destination = try resolveScratchBuffer(minimumCapacity: neededCapacity)
        destination.frameLength = 0

        var supplied = false
        var conversionError: NSError?
        let status = activeConverter.convert(to: destination, error: &conversionError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let conversionError { throw conversionError }
        guard status != .error else { throw AudioCaptureError.invalidAudioFormat }
        guard destination.frameLength > 0, let int16Ptr = destination.int16ChannelData?[0] else { return 0 }

        let byteCount = Int(destination.frameLength) * MemoryLayout<Int16>.size
        consumer(UnsafeRawBufferPointer(start: int16Ptr, count: byteCount))
        return byteCount
    }

    /// Convenience helper returning `Data` when callers need an owned copy.
    func convertToData(_ inputBuffer: AVAudioPCMBuffer) throws -> Data {
        var result = Data()
        try convert(inputBuffer) { raw in
            result = Data(raw)
        }
        return result
    }

    func reset() {
        lock.lock()
        converter = nil
        inputFormat = nil
        scratchBuffer = nil
        lock.unlock()
    }

    private func resolveConverter(for format: AVAudioFormat) throws -> AVAudioConverter {
        if let converter, inputFormat == format {
            return converter
        }
        guard let created = AVAudioConverter(from: format, to: outputFormat) else {
            throw AudioCaptureError.invalidAudioFormat
        }
        converter = created
        inputFormat = format
        return created
    }

    private func resolveScratchBuffer(minimumCapacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        if let existing = scratchBuffer, existing.frameCapacity >= minimumCapacity {
            return existing
        }
        let grownCapacity = max(minimumCapacity, 4_096)
        guard let created = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: grownCapacity) else {
            throw AudioCaptureError.cannotCreateAudioBuffer
        }
        scratchBuffer = created
        return created
    }
}

private struct UncheckedRawBuffer: @unchecked Sendable {
    let buffer: UnsafeRawBufferPointer
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
