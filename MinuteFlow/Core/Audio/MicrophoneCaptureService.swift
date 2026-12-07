import AVFoundation
import Foundation

final class MicrophoneCaptureService: AudioCaptureService, @unchecked Sendable {
    var onLevelUpdate: (@Sendable (Float) -> Void)?
    /// Raw RMS energy (0.0...1.0) emitted directly from audio tap for mic speech gating
    /// and Real-Time Copilot auto-freeze without extra passes.
    var onRMSUpdate: (@Sendable (Float) -> Void)?
    var onAudioBuffer: (@Sendable (CapturedAudioBuffer) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    var displayName: String {
        AVCaptureDevice.default(for: .audio)?.localizedName ?? "默认麦克风"
    }

    private let stateLock = NSLock()
    /// Lazy AVAudioEngine created on `start()` and torn down on `stop()` so idle memory
    /// drops to 0 MB for CoreAudio HAL graph buffers between meetings.
    private var engine: AVAudioEngine?
    private var writer: AudioFileWriter?
    private var archiveProfile: AudioArchiveProfile
    private var paused = false
    private var tapInstalled = false

    init(archiveProfile: AudioArchiveProfile = .compactSpeechMono) {
        self.archiveProfile = archiveProfile
    }

    func start(outputURL: URL) async throws {
        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let format = inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.microphoneUnavailable
        }

        let newWriter = try AudioFileWriter(
            url: outputURL,
            channelCount: format.channelCount,
            profile: archiveProfile
        )
        stateLock.withLock {
            engine = newEngine
            writer = newWriter
            paused = false
            tapInstalled = false
        }

        inputNode.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, time in
            self?.handle(buffer, time: time)
        }
        stateLock.withLock { tapInstalled = true }

        do {
            newEngine.prepare()
            try newEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            newEngine.stop()
            stateLock.withLock {
                tapInstalled = false
                engine = nil
                writer?.close()
                writer = nil
            }
            throw error
        }
    }

    /// Starts capture in stream-only mode without writing a standalone audio file on disk.
    func startStreamingOnly() async throws {
        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let format = inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.microphoneUnavailable
        }

        stateLock.withLock {
            engine = newEngine
            writer = nil
            paused = false
            tapInstalled = false
        }

        inputNode.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, time in
            self?.handle(buffer, time: time)
        }
        stateLock.withLock { tapInstalled = true }

        do {
            newEngine.prepare()
            try newEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            newEngine.stop()
            stateLock.withLock {
                tapInstalled = false
                engine = nil
            }
            throw error
        }
    }

    func pause() {
        stateLock.withLock { paused = true }
    }

    func resume() {
        stateLock.withLock { paused = false }
    }

    func stop() async {
        let (activeEngine, wasTapInstalled) = stateLock.withLock { () -> (AVAudioEngine?, Bool) in
            let currentEngine = engine
            let installed = tapInstalled
            engine = nil
            tapInstalled = false
            paused = false
            writer?.close()
            writer = nil
            return (currentEngine, installed)
        }

        if let activeEngine {
            if wasTapInstalled {
                activeEngine.inputNode.removeTap(onBus: 0)
            }
            activeEngine.stop()
            activeEngine.reset()
        }
        onLevelUpdate?(0)
        onRMSUpdate?(0)
    }

    private func handle(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        let (shouldProcess, activeWriter) = stateLock.withLock { (!paused, writer) }
        guard shouldProcess else { return }

        do {
            let receipt: AudioWriteReceipt
            if let activeWriter {
                receipt = try activeWriter.write(buffer)
            } else {
                receipt = AudioWriteReceipt(
                    startFrame: 0,
                    frameCount: Int64(buffer.frameLength),
                    sampleRate: buffer.format.sampleRate
                )
            }

            let rms = Self.computeRMS(buffer)
            onRMSUpdate?(rms)
            onLevelUpdate?(Self.normalizedLevel(fromRMS: rms))

            let callbackTime = ProcessInfo.processInfo.systemUptime
            let hostSeconds = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : .nan
            let hasCaptureTimestamp = hostSeconds.isFinite && abs(hostSeconds - callbackTime) <= 5
            let timestamp = hasCaptureTimestamp ? hostSeconds : callbackTime
            // Copy CoreAudio's tap buffer so asynchronous downstream consumers (FIFO ASR stream,
            // DualChannelAACArchiveWriter) never observe mutated memory after the tap callback returns.
            let ownedBuffer = Self.copyPCMBuffer(buffer) ?? buffer
            onAudioBuffer?(CapturedAudioBuffer(
                buffer: ownedBuffer,
                source: .microphone,
                timing: AudioCaptureTiming(
                    monotonicTime: timestamp,
                    outputStartFrame: receipt.startFrame,
                    outputFrameCount: receipt.frameCount,
                    outputSampleRate: receipt.sampleRate,
                    timestampQuality: hasCaptureTimestamp ? .captureClock : .callbackClock
                )
            ))
        } catch {
            onError?(error)
        }
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard source.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for index in 0..<count {
            guard let srcData = srcList[index].mData, let dstData = dstList[index].mData else { continue }
            let byteCount = min(Int(srcList[index].mDataByteSize), Int(dstList[index].mDataByteSize))
            if byteCount > 0 {
                dstData.copyMemory(from: srcData, byteCount: byteCount)
            }
        }
        return copy
    }

    private static func computeRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channel = buffer.floatChannelData?[0] else { return 0 }
        var sum: Float = 0
        for index in 0..<frameLength {
            let sample = channel[index]
            sum += sample * sample
        }
        return sqrt(sum / Float(frameLength))
    }

    private static func normalizedLevel(fromRMS rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(max(rms, 0.000_01))
        return min(max((decibels + 50) / 50, 0), 1)
    }
}
