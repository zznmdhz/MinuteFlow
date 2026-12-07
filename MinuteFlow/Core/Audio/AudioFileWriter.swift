@preconcurrency import AVFoundation
import Foundation

struct AudioWriteReceipt: Equatable, Sendable {
    let startFrame: Int64
    let frameCount: Int64
    let sampleRate: Double
}

/// Speech-optimized AAC encoding presets.
/// `.compactDualChannelStereo` (24 kHz 48 kbps stereo: L=Mic, R=System) uses ~21.6 MB/hour
/// (~88% smaller than legacy 3-file 48 kHz AAC) and removes the need for offline `.caf` mixing.
enum AudioArchiveProfile: String, Codable, Sendable {
    case compactSpeechMono
    case compactDualChannelStereo
    case legacyHighQuality

    var sampleRate: Double {
        switch self {
        case .compactSpeechMono, .compactDualChannelStereo: 24_000
        case .legacyHighQuality: 48_000
        }
    }

    func channelCount(requested: AVAudioChannelCount) -> AVAudioChannelCount {
        switch self {
        case .compactSpeechMono: 1
        case .compactDualChannelStereo: 2
        case .legacyHighQuality: max(1, min(requested, 2))
        }
    }

    func bitRate(channels: AVAudioChannelCount) -> Int {
        switch self {
        case .compactSpeechMono: 32_000
        case .compactDualChannelStereo: 48_000
        case .legacyHighQuality: channels == 1 ? 96_000 : 160_000
        }
    }
}

final class AudioFileWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var audioFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var reusableOutputBuffer: AVAudioPCMBuffer?
    private var writtenFrameCount: Int64 = 0
    private let configuredSampleRate: Double

    /// Backward-compatible initializer preserving existing Wave 1 callers.
    convenience init(url: URL, channelCount: AVAudioChannelCount) throws {
        try self.init(url: url, channelCount: channelCount, profile: .legacyHighQuality)
    }

    init(
        url: URL,
        channelCount: AVAudioChannelCount,
        profile: AudioArchiveProfile
    ) throws {
        let channels = profile.channelCount(requested: channelCount)
        let sampleRate = profile.sampleRate
        self.configuredSampleRate = sampleRate
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: profile.bitRate(channels: channels),
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        audioFile = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    @discardableResult
    func write(_ inputBuffer: AVAudioPCMBuffer) throws -> AudioWriteReceipt {
        lock.lock()
        defer { lock.unlock() }
        guard let audioFile else {
            return AudioWriteReceipt(startFrame: writtenFrameCount, frameCount: 0, sampleRate: configuredSampleRate)
        }

        let destinationFormat = audioFile.processingFormat
        let startFrame = writtenFrameCount
        if inputBuffer.format == destinationFormat {
            try audioFile.write(from: inputBuffer)
            let frames = Int64(inputBuffer.frameLength)
            writtenFrameCount += frames
            return AudioWriteReceipt(
                startFrame: startFrame,
                frameCount: frames,
                sampleRate: destinationFormat.sampleRate
            )
        }

        let activeConverter = try resolveConverter(for: inputBuffer.format, destinationFormat: destinationFormat)
        let ratio = destinationFormat.sampleRate / max(1, inputBuffer.format.sampleRate)
        let neededCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
        let outputBuffer = try resolveOutputBuffer(format: destinationFormat, minimumCapacity: neededCapacity)
        outputBuffer.frameLength = 0

        var supplied = false
        var conversionError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }

        if let conversionError { throw conversionError }
        guard status != .error else { throw AudioCaptureError.invalidAudioFormat }
        if outputBuffer.frameLength > 0 {
            try audioFile.write(from: outputBuffer)
        }
        let frames = Int64(outputBuffer.frameLength)
        writtenFrameCount += frames
        return AudioWriteReceipt(
            startFrame: startFrame,
            frameCount: frames,
            sampleRate: destinationFormat.sampleRate
        )
    }

    func close() {
        lock.lock()
        audioFile = nil
        converter = nil
        converterInputFormat = nil
        reusableOutputBuffer = nil
        lock.unlock()
    }

    private func resolveConverter(
        for inputFormat: AVAudioFormat,
        destinationFormat: AVAudioFormat
    ) throws -> AVAudioConverter {
        if let converter, converterInputFormat == inputFormat {
            return converter
        }
        guard let newConverter = AVAudioConverter(from: inputFormat, to: destinationFormat) else {
            throw AudioCaptureError.invalidAudioFormat
        }
        converter = newConverter
        converterInputFormat = inputFormat
        return newConverter
    }

    private func resolveOutputBuffer(
        format: AVAudioFormat,
        minimumCapacity: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        if let existing = reusableOutputBuffer,
           existing.format == format,
           existing.frameCapacity >= minimumCapacity {
            return existing
        }
        let capacity = max(minimumCapacity, 4_096)
        guard let created = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw AudioCaptureError.cannotCreateAudioBuffer
        }
        reusableOutputBuffer = created
        return created
    }
}

/// Real-time dual-channel AAC archiver packing Left = Microphone ("Me") and Right = System ("Remote")
/// into a single 24 kHz 48 kbps stereo M4A (~21.6 MB/hour) with zero offline `.caf` mixing.
final class DualChannelAACArchiveWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let writer: AudioFileWriter
    private let stereoFormat: AVAudioFormat
    private let monoFormat: AVAudioFormat
    private var micConverter: AVAudioConverter?
    private var micInputFormat: AVAudioFormat?
    private var sysConverter: AVAudioConverter?
    private var sysInputFormat: AVAudioFormat?
    private var micScratch: AVAudioPCMBuffer?
    private var sysScratch: AVAudioPCMBuffer?
    private var mixBuffer: AVAudioPCMBuffer
    private var leftQueue: [Float] = []
    private var rightQueue: [Float] = []
    private let flushThresholdFrames: Int = 2_400 // 100 ms @ 24 kHz
    private var closed = false

    init(url: URL, profile: AudioArchiveProfile = .compactDualChannelStereo) throws {
        let rate = profile.sampleRate
        guard
            let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false),
            let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
            let mix = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 8_192)
        else {
            throw AudioCaptureError.invalidAudioFormat
        }
        self.stereoFormat = stereo
        self.monoFormat = mono
        self.mixBuffer = mix
        self.writer = try AudioFileWriter(url: url, channelCount: 2, profile: profile)
        leftQueue.reserveCapacity(8_192)
        rightQueue.reserveCapacity(8_192)
    }

    func append(_ buffer: AVAudioPCMBuffer, source: TranscriptSource) throws {
        guard buffer.frameLength > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }

        let converted = try convertToMono24k(buffer, isMic: source == .microphone)
        guard converted.frameLength > 0, let channel = converted.floatChannelData?[0] else { return }
        let samples = UnsafeBufferPointer(start: channel, count: Int(converted.frameLength))

        if source == .microphone {
            leftQueue.append(contentsOf: samples)
        } else {
            rightQueue.append(contentsOf: samples)
        }

        // Flush paired frames whenever both channels have data, or keep drift bounded to 0.5s.
        let paired = min(leftQueue.count, rightQueue.count)
        if paired >= flushThresholdFrames {
            try flushUnlocked(frameCount: paired)
        } else if max(leftQueue.count, rightQueue.count) >= Int(monoFormat.sampleRate * 0.5) {
            let maxCount = max(leftQueue.count, rightQueue.count)
            try flushUnlocked(frameCount: maxCount)
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        let remaining = max(leftQueue.count, rightQueue.count)
        if remaining > 0 {
            try? flushUnlocked(frameCount: remaining)
        }
        closed = true
        writer.close()
        micConverter = nil
        sysConverter = nil
        micScratch = nil
        sysScratch = nil
        leftQueue.removeAll(keepingCapacity: false)
        rightQueue.removeAll(keepingCapacity: false)
    }

    private func flushUnlocked(frameCount: Int) throws {
        var remaining = frameCount
        while remaining > 0 {
            let chunk = min(remaining, Int(mixBuffer.frameCapacity))
            mixBuffer.frameLength = AVAudioFrameCount(chunk)
            guard let channels = mixBuffer.floatChannelData else { return }
            let leftOut = channels[0]
            let rightOut = channels[1]

            let leftAvailable = min(chunk, leftQueue.count)
            for i in 0..<leftAvailable { leftOut[i] = leftQueue[i] }
            if leftAvailable < chunk {
                for i in leftAvailable..<chunk { leftOut[i] = 0 }
            }
            if leftAvailable > 0 { leftQueue.removeFirst(leftAvailable) }

            let rightAvailable = min(chunk, rightQueue.count)
            for i in 0..<rightAvailable { rightOut[i] = rightQueue[i] }
            if rightAvailable < chunk {
                for i in rightAvailable..<chunk { rightOut[i] = 0 }
            }
            if rightAvailable > 0 { rightQueue.removeFirst(rightAvailable) }

            _ = try writer.write(mixBuffer)
            remaining -= chunk
        }
    }

    private func convertToMono24k(_ input: AVAudioPCMBuffer, isMic: Bool) throws -> AVAudioPCMBuffer {
        if input.format == monoFormat { return input }
        let converter: AVAudioConverter
        if isMic {
            if let existing = micConverter, micInputFormat == input.format {
                converter = existing
            } else {
                guard let created = AVAudioConverter(from: input.format, to: monoFormat) else {
                    throw AudioCaptureError.invalidAudioFormat
                }
                micConverter = created
                micInputFormat = input.format
                converter = created
            }
        } else {
            if let existing = sysConverter, sysInputFormat == input.format {
                converter = existing
            } else {
                guard let created = AVAudioConverter(from: input.format, to: monoFormat) else {
                    throw AudioCaptureError.invalidAudioFormat
                }
                sysConverter = created
                sysInputFormat = input.format
                converter = created
            }
        }

        let ratio = monoFormat.sampleRate / max(1, input.format.sampleRate)
        let needed = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
        let scratch: AVAudioPCMBuffer
        if isMic {
            if let existing = micScratch, existing.frameCapacity >= needed {
                scratch = existing
            } else {
                guard let created = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: max(needed, 4_096)) else {
                    throw AudioCaptureError.cannotCreateAudioBuffer
                }
                micScratch = created
                scratch = created
            }
        } else {
            if let existing = sysScratch, existing.frameCapacity >= needed {
                scratch = existing
            } else {
                guard let created = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: max(needed, 4_096)) else {
                    throw AudioCaptureError.cannotCreateAudioBuffer
                }
                sysScratch = created
                scratch = created
            }
        }

        scratch.frameLength = 0
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: scratch, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard status != .error else { throw AudioCaptureError.invalidAudioFormat }
        return scratch
    }
}
