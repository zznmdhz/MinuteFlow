@preconcurrency import AVFoundation
import CoreAudio
import Foundation

enum ProcessTapError: LocalizedError, Sendable {
    case unsupportedOS
    case tapCreationFailed(OSStatus)
    case formatQueryFailed(OSStatus)
    case aggregateDeviceFailed(OSStatus)
    case ioProcFailed(OSStatus)
    case deviceStartFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            "当前 macOS 版本低于 14.2，不支持 Core Audio Process Tap。"
        case .tapCreationFailed(let status):
            "创建系统音频 Process Tap 失败（OSStatus \(status)）。请检查“仅系统音频录制”权限。"
        case .formatQueryFailed(let status):
            "读取系统音频 Tap 格式失败（OSStatus \(status)）。"
        case .aggregateDeviceFailed(let status):
            "创建系统音频聚合设备失败（OSStatus \(status)）。"
        case .ioProcFailed(let status):
            "挂载系统音频 IO 回调失败（OSStatus \(status)）。"
        case .deviceStartFailed(let status):
            "启动系统音频捕获失败（OSStatus \(status)）。"
        }
    }
}

/// macOS 14.2+ Core Audio Process Tap capture service.
/// Captures global system audio excluding MinuteFlow's own PID with ZERO video stream,
/// ZERO GPU/compositor overhead, and ZERO Screen Recording permission prompt.
@available(macOS 14.2, *)
final class ProcessTapAudioCaptureService: AudioCaptureService, @unchecked Sendable {
    var onLevelUpdate: (@Sendable (Float) -> Void)?
    var onAudioBuffer: (@Sendable (CapturedAudioBuffer) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    let displayName = "Mac 系统声音 (Process Tap)"

    private let captureQueue = DispatchQueue(label: "com.minuteflow.process-tap-audio", qos: .userInitiated)
    private let stateLock = NSLock()
    private let archiveProfile: AudioArchiveProfile

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var writer: AudioFileWriter?
    private var paused = false

    init(archiveProfile: AudioArchiveProfile = .compactSpeechMono) {
        self.archiveProfile = archiveProfile
    }

    func start(outputURL: URL) async throws {
        try startInternal(outputURL: outputURL)
    }

    /// Starts system audio capture in stream-only mode without creating a standalone audio file.
    func startStreamingOnly() async throws {
        try startInternal(outputURL: nil)
    }

    private func startInternal(outputURL: URL?) throws {
        let excludedProcesses = Self.currentProcessAudioObjectID().map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        description.name = "MinuteFlow System Audio Tap"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(description, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw ProcessTapError.tapCreationFailed(tapStatus)
        }

        do {
            var asbd = try Self.readTapFormat(tapID: createdTapID)
            guard let format = AVAudioFormat(streamDescription: &asbd) else {
                throw AudioCaptureError.invalidAudioFormat
            }

            let tapUID = description.uuid.uuidString
            let aggregateDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "MinuteFlow Tap Aggregate",
                kAudioAggregateDeviceUIDKey: "com.minuteflow.tap.\(tapUID)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: true
                    ]
                ]
            ]

            var createdAggregateID: AudioObjectID = kAudioObjectUnknown
            let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &createdAggregateID)
            guard aggStatus == noErr, createdAggregateID != kAudioObjectUnknown else {
                throw ProcessTapError.aggregateDeviceFailed(aggStatus)
            }

            var createdWriter: AudioFileWriter?
            if let outputURL {
                createdWriter = try AudioFileWriter(
                    url: outputURL,
                    channelCount: format.channelCount,
                    profile: archiveProfile
                )
            }

            var createdIOProcID: AudioDeviceIOProcID?
            let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
                &createdIOProcID,
                createdAggregateID,
                captureQueue
            ) { [weak self] inNow, inInputData, inInputTime, _, _ in
                self?.handleIO(
                    now: inNow,
                    inputData: inInputData,
                    inputTime: inInputTime
                )
            }
            guard ioStatus == noErr, let ioProc = createdIOProcID else {
                createdWriter?.close()
                AudioHardwareDestroyAggregateDevice(createdAggregateID)
                throw ProcessTapError.ioProcFailed(ioStatus)
            }

            stateLock.withLock {
                self.tapID = createdTapID
                self.aggregateDeviceID = createdAggregateID
                self.ioProcID = ioProc
                self.tapFormat = format
                self.writer = createdWriter
                self.paused = false
            }

            let startStatus = AudioDeviceStart(createdAggregateID, ioProc)
            guard startStatus == noErr else {
                cleanupResources()
                throw ProcessTapError.deviceStartFailed(startStatus)
            }
        } catch {
            if aggregateDeviceID == kAudioObjectUnknown {
                AudioHardwareDestroyProcessTap(createdTapID)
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
        cleanupResources()
        onLevelUpdate?(0)
    }

    private func cleanupResources() {
        let (activeAgg, activeIOProc, activeTap, activeWriter) = stateLock.withLock {
            () -> (AudioObjectID, AudioDeviceIOProcID?, AudioObjectID, AudioFileWriter?) in
            let agg = aggregateDeviceID
            let io = ioProcID
            let tap = tapID
            let w = writer
            aggregateDeviceID = kAudioObjectUnknown
            ioProcID = nil
            tapID = kAudioObjectUnknown
            tapFormat = nil
            writer = nil
            paused = false
            return (agg, io, tap, w)
        }

        if activeAgg != kAudioObjectUnknown, let activeIOProc {
            AudioDeviceStop(activeAgg, activeIOProc)
            AudioDeviceDestroyIOProcID(activeAgg, activeIOProc)
        }
        if activeAgg != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(activeAgg)
        }
        if activeTap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(activeTap)
        }
        activeWriter?.close()
    }

    private func handleIO(
        now: UnsafePointer<AudioTimeStamp>,
        inputData: UnsafePointer<AudioBufferList>,
        inputTime: UnsafePointer<AudioTimeStamp>
    ) {
        let (shouldProcess, format, activeWriter) = stateLock.withLock { (!paused, tapFormat, writer) }
        guard shouldProcess, let format else { return }

        guard let pcmBuffer = Self.makePCMBuffer(from: inputData, format: format) else { return }

        do {
            let receipt: AudioWriteReceipt
            if let activeWriter {
                receipt = try activeWriter.write(pcmBuffer)
            } else {
                receipt = AudioWriteReceipt(
                    startFrame: 0,
                    frameCount: Int64(pcmBuffer.frameLength),
                    sampleRate: format.sampleRate
                )
            }

            onLevelUpdate?(AudioLevelMeter.normalizedLevel(for: pcmBuffer))

            let callbackTime = ProcessInfo.processInfo.systemUptime
            let hostTime = inputTime.pointee.mHostTime != 0 ? inputTime.pointee.mHostTime : now.pointee.mHostTime
            let hostSeconds = hostTime != 0 ? AVAudioTime.seconds(forHostTime: hostTime) : .nan
            let hasCaptureTimestamp = hostSeconds.isFinite && abs(hostSeconds - callbackTime) <= 5
            onAudioBuffer?(CapturedAudioBuffer(
                buffer: pcmBuffer,
                source: .system,
                timing: AudioCaptureTiming(
                    monotonicTime: hasCaptureTimestamp ? hostSeconds : callbackTime,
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

    private static func makePCMBuffer(
        from inputData: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ablPointer = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = ablPointer.first, first.mDataByteSize > 0 else { return nil }
        let bytesPerFrame = max(1, Int(format.streamDescription.pointee.mBytesPerFrame))
        let frameCount = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        pcm.frameLength = frameCount
        let dstList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        let bufferCount = min(ablPointer.count, dstList.count)
        for index in 0..<bufferCount {
            let srcBuf = ablPointer[index]
            let dstBuf = dstList[index]
            guard let srcData = srcBuf.mData, let dstData = dstBuf.mData else { continue }
            let copyBytes = min(Int(srcBuf.mDataByteSize), Int(dstBuf.mDataByteSize))
            if copyBytes > 0 {
                dstData.copyMemory(from: srcData, byteCount: copyBytes)
            }
        }
        return pcm
    }

    private static func readTapFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, asbd.mSampleRate > 0 else {
            throw ProcessTapError.formatQueryFailed(status)
        }
        return asbd
    }

    private static func currentProcessAudioObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var objectID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objectID
        )
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }
}

/// System audio facade preferring zero-video Core Audio Process Tap on macOS 14.2+,
/// with automatic fallback to `SystemAudioCaptureService` (ScreenCaptureKit) if unavailable.
final class AdaptiveSystemAudioCaptureService: AudioCaptureService, @unchecked Sendable {
    var onLevelUpdate: (@Sendable (Float) -> Void)? {
        didSet { stateLock.withLock { activeBackend?.onLevelUpdate = onLevelUpdate } }
    }
    var onAudioBuffer: (@Sendable (CapturedAudioBuffer) -> Void)? {
        didSet { stateLock.withLock { activeBackend?.onAudioBuffer = onAudioBuffer } }
    }
    var onError: (@Sendable (Error) -> Void)? {
        didSet { stateLock.withLock { activeBackend?.onError = onError } }
    }

    var displayName: String {
        stateLock.withLock { activeBackend?.displayName } ?? "Mac 系统声音"
    }

    private let stateLock = NSLock()
    private let preferProcessTap: Bool
    private let archiveProfile: AudioArchiveProfile
    private let fallbackFactory: @Sendable () -> any AudioCaptureService
    private var activeBackend: (any AudioCaptureService)?
    private var fallbackScratchURL: URL?

    init(
        preferProcessTap: Bool = true,
        archiveProfile: AudioArchiveProfile = .compactSpeechMono,
        fallbackFactory: @escaping @Sendable () -> any AudioCaptureService = { SystemAudioCaptureService() }
    ) {
        self.preferProcessTap = preferProcessTap
        self.archiveProfile = archiveProfile
        self.fallbackFactory = fallbackFactory
    }

    func start(outputURL: URL) async throws {
        if preferProcessTap, #available(macOS 14.2, *) {
            let tap = ProcessTapAudioCaptureService(archiveProfile: archiveProfile)
            wireCallbacks(to: tap)
            do {
                try await tap.start(outputURL: outputURL)
                stateLock.withLock { activeBackend = tap }
                return
            } catch {
                await tap.stop()
                // Clean fallback to ScreenCaptureKit if Core Audio Tap permission is denied or unavailable.
            }
        }

        let fallback = fallbackFactory()
        wireCallbacks(to: fallback)
        try await fallback.start(outputURL: outputURL)
        stateLock.withLock { activeBackend = fallback }
    }

    /// Stream-only system audio capture: zero redundant AudioFileWriter & zero temp file
    /// on both Core Audio Process Tap (macOS 14.2+) and ScreenCaptureKit fallback.
    func startStreamingOnly() async throws {
        if preferProcessTap, #available(macOS 14.2, *) {
            let tap = ProcessTapAudioCaptureService(archiveProfile: archiveProfile)
            wireCallbacks(to: tap)
            do {
                try await tap.startStreamingOnly()
                stateLock.withLock {
                    activeBackend = tap
                    fallbackScratchURL = nil
                }
                return
            } catch {
                await tap.stop()
            }
        }

        let fallback = fallbackFactory()
        wireCallbacks(to: fallback)
        if let sck = fallback as? SystemAudioCaptureService {
            try await sck.startStreamingOnly()
            stateLock.withLock {
                activeBackend = sck
                fallbackScratchURL = nil
            }
        } else {
            let scratch = FileManager.default.temporaryDirectory
                .appending(path: "mf-sys-fallback-\(UUID().uuidString).m4a")
            try await fallback.start(outputURL: scratch)
            stateLock.withLock {
                activeBackend = fallback
                fallbackScratchURL = scratch
            }
        }
    }

    func pause() {
        stateLock.withLock { activeBackend?.pause() }
    }

    func resume() {
        stateLock.withLock { activeBackend?.resume() }
    }

    func stop() async {
        let (backend, scratchURL) = stateLock.withLock { () -> ((any AudioCaptureService)?, URL?) in
            let current = activeBackend
            let scratch = fallbackScratchURL
            activeBackend = nil
            fallbackScratchURL = nil
            return (current, scratch)
        }
        await backend?.stop()
        if let scratchURL {
            try? FileManager.default.removeItem(at: scratchURL)
        }
    }

    private func wireCallbacks(to service: any AudioCaptureService) {
        service.onLevelUpdate = { [weak self] level in self?.onLevelUpdate?(level) }
        service.onAudioBuffer = { [weak self] packet in self?.onAudioBuffer?(packet) }
        service.onError = { [weak self] error in self?.onError?(error) }
    }
}
