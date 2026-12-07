import CryptoKit
import Foundation

/// Pure-Swift, zero-local-model cloud voiceprint engine implementing the **"Cluster-Once"** pattern.
///
/// How it keeps cloud voiceprint cost near ¥0 and MacBook Air RAM < 2 MB:
/// 1. Tracks active meeting speaker clusters (`S1`, `S2`, ...) emitted by the cloud WS diarizer.
/// 2. Fires **1 async cloud verify call** only when a cluster first accumulates `minAudioSeconds` (default 2.8s)
///    of clean non-overlapping audio, plus **1 confirmation re-check** at `confirmAudioSeconds` (default 8.0s).
/// 3. Never calls the cloud again for that cluster for the rest of the meeting (~15–20 calls/hour total).
/// 4. Retains up to 10s (`320 KB`) of clean PCM16 audio per recent cluster (bounded to 12 clusters max)
///    for frictionless one-click colleague enrollment ("点击说话人 → 输入姓名/角色 → 记住声纹").
actor CloudVoiceprintEngine {
    static let maxCachedClusterBytes = 320_000 // 10 seconds @ 16 kHz Int16 mono
    static let maxTrackedClusters = 12

    typealias MatchHandler = @Sendable (VoiceprintMatchResult) -> Void

    private let session: URLSession
    private var config: CloudVoiceprintConfig
    private var adapter: (any CloudVoiceprintAdapter)?
    private var enrolledByProfileId: [String: EnrolledVoiceprint] = [:]
    private var enrolledByDisplayName: [String: EnrolledVoiceprint] = [:]
    private var clusters: [String: ClusterState] = [:]
    private var clusterAccessOrder: [String] = []
    private var onMatch: MatchHandler?

    init(
        config: CloudVoiceprintConfig = CloudVoiceprintConfig(),
        session: URLSession? = nil
    ) {
        self.config = config
        self.adapter = CloudVoiceprintAdapterFactory.make(for: config.provider)
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.timeoutIntervalForRequest = 15
            self.session = URLSession(configuration: cfg)
        }
    }

    func setMatchHandler(_ handler: MatchHandler?) {
        self.onMatch = handler
    }

    func configure(_ config: CloudVoiceprintConfig) {
        self.config = config
        self.adapter = CloudVoiceprintAdapterFactory.make(for: config.provider)
    }

    /// Resets per-meeting cluster state while loading the user's enrolled colleague profiles from SQLite.
    func resetSession(enrolledVoiceprints: [EnrolledVoiceprint]) {
        clusters = [:]
        clusterAccessOrder = []
        setEnrolledVoiceprints(enrolledVoiceprints)
    }

    func setEnrolledVoiceprints(_ voiceprints: [EnrolledVoiceprint]) {
        enrolledByProfileId = Dictionary(
            uniqueKeysWithValues: voiceprints.map { ($0.cloudProfileId, $0) }
        )
        enrolledByDisplayName = Dictionary(
            uniqueKeysWithValues: voiceprints.map { ($0.displayName.lowercased(), $0) }
        )
    }

    /// Returns the currently resolved colleague match (if any) for a meeting cluster.
    func resolvedMatch(for clusterId: String) -> VoiceprintMatchResult? {
        clusters[clusterId]?.resolvedMatch
    }

    /// Returns cached clean 16 kHz mono Int16 PCM audio for one-click enrollment of an active cluster.
    func cachedAudio(for clusterId: String) -> Data? {
        clusters[clusterId]?.cleanAudioPCM16
    }

    /// Locks a cluster to a user-assigned colleague (or nil) so automatic cloud checks never overwrite it.
    func lockManualBinding(clusterId: String, voiceprint: EnrolledVoiceprint?) {
        var state = clusters[clusterId] ?? ClusterState()
        state.isManuallyLocked = true
        state.resolvedMatch = VoiceprintMatchResult(
            clusterId: clusterId,
            voiceprint: voiceprint,
            score: voiceprint == nil ? 0 : 100,
            isConfirmed: true
        )
        clusters[clusterId] = state
        touchClusterOrder(clusterId)
    }

    /// Direct fast-path resolver for Speechmatics native inline speaker labels (zero extra HTTP calls).
    func resolveNativeLabel(clusterId: String) -> VoiceprintMatchResult? {
        guard config.provider == .speechmaticsNative else { return nil }
        if let existing = clusters[clusterId]?.resolvedMatch { return existing }
        guard let enrolled = enrolledByDisplayName[clusterId.lowercased()] else { return nil }
        let result = VoiceprintMatchResult(
            clusterId: clusterId,
            voiceprint: enrolled,
            score: 100,
            isConfirmed: true
        )
        var state = clusters[clusterId] ?? ClusterState()
        state.resolvedMatch = result
        state.hasInitialCheck = true
        state.hasConfirmationCheck = true
        clusters[clusterId] = state
        touchClusterOrder(clusterId)
        onMatch?(result)
        return result
    }

    /// Feeds a finalized utterance's 16 kHz Int16 PCM slice into the Cluster-Once lazy verification pipeline.
    @discardableResult
    func observeClusterAudio(
        clusterId: String,
        pcm16: Data,
        duration: TimeInterval,
        isOverlapping: Bool = false
    ) async -> VoiceprintMatchResult? {
        guard !clusterId.isEmpty, !pcm16.isEmpty, duration > 0 else { return nil }

        // Native Speechmatics speaker labels are already resolved inline on the WebSocket.
        if config.provider == .speechmaticsNative {
            return resolveNativeLabel(clusterId: clusterId)
        }

        var state = clusters[clusterId] ?? ClusterState()
        if !isOverlapping {
            state.appendCleanAudio(pcm16, duration: duration)
        }
        clusters[clusterId] = state
        touchClusterOrder(clusterId)
        evictOldestClustersIfNeeded()

        guard config.isConfigured,
              let adapter,
              !enrolledByProfileId.isEmpty,
              !state.isManuallyLocked,
              !state.isVerifying else {
            return state.resolvedMatch
        }

        let shouldRunInitial = !state.hasInitialCheck && state.accumulatedSeconds >= config.minAudioSeconds
        let shouldRunConfirmation = state.hasInitialCheck
            && !state.hasConfirmationCheck
            && state.accumulatedSeconds >= config.confirmAudioSeconds

        guard shouldRunInitial || shouldRunConfirmation else {
            return state.resolvedMatch
        }

        let isConfirmation = shouldRunConfirmation
        // Use up to 5s (160 KB) for initial fast match, or up to 8s (256 KB) for confirmation.
        let maxVerifyBytes = isConfirmation ? 256_000 : 160_000
        let samplePCM = state.cleanAudioPCM16.count > maxVerifyBytes
            ? Data(state.cleanAudioPCM16.suffix(maxVerifyBytes))
            : state.cleanAudioPCM16

        state.isVerifying = true
        clusters[clusterId] = state

        defer {
            if var latest = clusters[clusterId] {
                latest.isVerifying = false
                if isConfirmation {
                    latest.hasConfirmationCheck = true
                } else {
                    latest.hasInitialCheck = true
                }
                clusters[clusterId] = latest
            }
        }

        do {
            let candidates = try await adapter.verify(
                pcm16: samplePCM,
                config: config,
                session: session
            )
            let sorted = candidates.sorted { $0.score > $1.score }
            let top = sorted.first
            let secondScore = sorted.dropFirst().first?.score

            let acceptedVoiceprint: EnrolledVoiceprint?
            if let top,
               top.score >= config.threshold,
               (secondScore == nil || (top.score - secondScore!) >= config.margin),
               let profile = enrolledByProfileId[top.cloudProfileId] {
                acceptedVoiceprint = profile
            } else {
                acceptedVoiceprint = nil
            }

            let match = VoiceprintMatchResult(
                clusterId: clusterId,
                voiceprint: acceptedVoiceprint,
                score: top?.score ?? 0,
                secondBestScore: secondScore,
                isConfirmed: isConfirmation || (acceptedVoiceprint != nil && (top?.score ?? 0) >= config.threshold + 10)
            )

            if var latest = clusters[clusterId], !latest.isManuallyLocked {
                latest.resolvedMatch = match
                clusters[clusterId] = latest
                onMatch?(match)
                return match
            }
            return clusters[clusterId]?.resolvedMatch
        } catch {
            // Non-fatal: keep existing cluster label (`S1`, `S2`) if cloud verify transiently fails.
            return clusters[clusterId]?.resolvedMatch
        }
    }

    /// One-click enrollment from an explicit 16 kHz mono Int16 PCM buffer (recommended 3–10 seconds).
    func enroll(
        clusterAudioPCM16: Data,
        displayName: String,
        role: String = "",
        notes: String = ""
    ) async throws -> EnrolledVoiceprint {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写同事姓名")
        }
        guard config.provider != .disabled, let adapter else {
            throw CloudASRError.invalidConfiguration("请先在设置中启用并配置云端声纹服务")
        }

        let minBytes = CloudStreamingTranscriptionEngine.bytesPerSecond * 2 // >= 2s clean speech
        guard config.provider == .speechmaticsNative || clusterAudioPCM16.count >= minBytes else {
            throw CloudASRError.insufficientAudio("至少需要 2 秒清晰人声才能注册声纹")
        }

        // Cap enrollment upload to 10 seconds (320 KB) so payload stays fast & within provider limits.
        let clipped = clusterAudioPCM16.count > Self.maxCachedClusterBytes
            ? Data(clusterAudioPCM16.prefix(Self.maxCachedClusterBytes))
            : clusterAudioPCM16

        let cloudProfileId = try await adapter.enroll(
            pcm16: clipped,
            displayName: trimmedName,
            role: role,
            config: config,
            session: session
        )

        let voiceprint = EnrolledVoiceprint(
            provider: config.provider,
            cloudProfileId: cloudProfileId,
            displayName: trimmedName,
            role: role.trimmingCharacters(in: .whitespacesAndNewlines),
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        enrolledByProfileId[voiceprint.cloudProfileId] = voiceprint
        enrolledByDisplayName[voiceprint.displayName.lowercased()] = voiceprint
        return voiceprint
    }

    /// Convenience one-click enrollment directly from a live meeting speaker cluster (`S2` -> "王总").
    func enrollCluster(
        _ clusterId: String,
        displayName: String,
        role: String = "",
        notes: String = "",
        speechmaticsIdentifiers: [String]? = nil
    ) async throws -> EnrolledVoiceprint {
        if config.provider == .speechmaticsNative {
            guard let ids = speechmaticsIdentifiers, !ids.isEmpty else {
                throw CloudASRError.insufficientAudio("尚未收到 Speechmatics 声纹标识符（GetSpeakers）")
            }
            let encoded = try String(data: JSONEncoder().encode(ids), encoding: .utf8) ?? ids.joined(separator: ",")
            let voiceprint = EnrolledVoiceprint(
                provider: .speechmaticsNative,
                cloudProfileId: encoded,
                displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                role: role.trimmingCharacters(in: .whitespacesAndNewlines),
                notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            enrolledByProfileId[voiceprint.cloudProfileId] = voiceprint
            enrolledByDisplayName[voiceprint.displayName.lowercased()] = voiceprint
            lockManualBinding(clusterId: clusterId, voiceprint: voiceprint)
            return voiceprint
        }

        guard let audio = clusters[clusterId]?.cleanAudioPCM16, !audio.isEmpty else {
            throw CloudASRError.insufficientAudio("该说话人暂无足够缓存音频，请等待其发言满 3 秒后再试")
        }
        let voiceprint = try await enroll(
            clusterAudioPCM16: audio,
            displayName: displayName,
            role: role,
            notes: notes
        )
        lockManualBinding(clusterId: clusterId, voiceprint: voiceprint)
        return voiceprint
    }

    func deleteVoiceprint(_ voiceprint: EnrolledVoiceprint) async throws {
        enrolledByProfileId[voiceprint.cloudProfileId] = nil
        enrolledByDisplayName[voiceprint.displayName.lowercased()] = nil
        guard let adapter, config.isConfigured else { return }
        try await adapter.delete(
            cloudProfileId: voiceprint.cloudProfileId,
            config: config,
            session: session
        )
    }

    // MARK: - Helpers

    private func touchClusterOrder(_ clusterId: String) {
        clusterAccessOrder.removeAll { $0 == clusterId }
        clusterAccessOrder.append(clusterId)
    }

    private func evictOldestClustersIfNeeded() {
        while clusterAccessOrder.count > Self.maxTrackedClusters {
            let oldest = clusterAccessOrder.removeFirst()
            clusters[oldest] = nil
        }
    }

    /// Wraps raw 16 kHz mono Int16 PCM data with a minimal 44-byte RIFF/WAVE header in memory.
    static func wrapPCM16AsWAV(_ pcm16Data: Data, sampleRate: UInt32 = 16_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm16Data.count)
        let chunkSize = 36 + dataSize

        var wav = Data(capacity: 44 + pcm16Data.count)
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLittleEndian(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendLittleEndian(UInt32(16)) // PCM subchunk size
        wav.appendLittleEndian(UInt16(1))  // AudioFormat = PCM
        wav.appendLittleEndian(numChannels)
        wav.appendLittleEndian(sampleRate)
        wav.appendLittleEndian(byteRate)
        wav.appendLittleEndian(blockAlign)
        wav.appendLittleEndian(bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        wav.appendLittleEndian(dataSize)
        wav.append(pcm16Data)
        return wav
    }
}

// MARK: - Internal Cluster State

private struct ClusterState {
    var accumulatedSeconds: TimeInterval = 0
    var hasInitialCheck = false
    var hasConfirmationCheck = false
    var isVerifying = false
    var isManuallyLocked = false
    var resolvedMatch: VoiceprintMatchResult?
    var cleanAudioPCM16 = Data()

    mutating func appendCleanAudio(_ data: Data, duration: TimeInterval) {
        accumulatedSeconds += duration
        let remainingCapacity = CloudVoiceprintEngine.maxCachedClusterBytes - cleanAudioPCM16.count
        guard remainingCapacity > 0 else { return }
        if data.count <= remainingCapacity {
            cleanAudioPCM16.append(data)
        } else {
            cleanAudioPCM16.append(data.prefix(remainingCapacity))
        }
    }
}

// MARK: - Cloud Voiceprint Adapter Protocol & Factory

struct VoiceprintCandidateScore: Sendable, Equatable {
    let cloudProfileId: String
    /// Normalized 0...100 similarity score.
    let score: Double
}

protocol CloudVoiceprintAdapter: Sendable {
    func enroll(
        pcm16: Data,
        displayName: String,
        role: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> String

    func verify(
        pcm16: Data,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [VoiceprintCandidateScore]

    func delete(
        cloudProfileId: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws
}

enum CloudVoiceprintAdapterFactory {
    static func make(for provider: CloudVoiceprintProviderKind) -> (any CloudVoiceprintAdapter)? {
        switch provider {
        case .disabled: nil
        case .tencentVoicePrint: TencentCloudVoiceprintAdapter()
        case .alibabaVoicePrint: AlibabaCloudVoiceprintAdapter()
        case .speechmaticsNative: SpeechmaticsNativeVoiceprintAdapter()
        case .customREST: CustomRESTVoiceprintAdapter()
        }
    }
}

// MARK: - 1. Tencent Cloud VoicePrint Adapter (TC3-HMAC-SHA256)

struct TencentCloudVoiceprintAdapter: CloudVoiceprintAdapter {
    private static let service = "asr"
    private static let version = "2019-06-14"

    func enroll(
        pcm16: Data,
        displayName: String,
        role: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> String {
        let wavBase64 = CloudVoiceprintEngine.wrapPCM16AsWAV(pcm16).base64EncodedString()
        let body: [String: Any] = [
            "VoiceFormat": 1, // WAV
            "SampleRate": 16_000,
            "Data": wavBase64,
            "SpeakerNick": String(displayName.prefix(32)),
            "GroupId": config.groupId
        ]
        let response = try await sendTC3Request(
            action: "VoicePrintEnroll",
            body: body,
            config: config,
            session: session
        )
        guard let dataObj = response["Data"] as? [String: Any],
              let voicePrintId = dataObj["VoicePrintId"] as? String,
              !voicePrintId.isEmpty else {
            throw CloudASRError.invalidResponse("腾讯云未返回 VoicePrintId")
        }
        return voicePrintId
    }

    func verify(
        pcm16: Data,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [VoiceprintCandidateScore] {
        let wavBase64 = CloudVoiceprintEngine.wrapPCM16AsWAV(pcm16).base64EncodedString()
        let body: [String: Any] = [
            "GroupId": config.groupId,
            "TopN": 3,
            "VoiceFormat": 1,
            "SampleRate": 16_000,
            "Data": wavBase64
        ]
        let response = try await sendTC3Request(
            action: "VoicePrintGroupVerify",
            body: body,
            config: config,
            session: session
        )
        guard let dataObj = response["Data"] as? [String: Any],
              let verifyTops = dataObj["VerifyTops"] as? [[String: Any]] else {
            return []
        }
        return verifyTops.compactMap { item in
            guard let id = item["VoicePrintId"] as? String, !id.isEmpty else { return nil }
            let rawScore = (item["Score"] as? NSNumber)?.doubleValue
                ?? Double(item["Score"] as? String ?? "")
                ?? 0
            let normalized = rawScore <= 1.0 ? rawScore * 100.0 : rawScore
            return VoiceprintCandidateScore(cloudProfileId: id, score: normalized)
        }
    }

    func delete(
        cloudProfileId: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws {
        _ = try await sendTC3Request(
            action: "VoicePrintDelete",
            body: ["VoicePrintId": cloudProfileId, "GroupId": config.groupId],
            config: config,
            session: session
        )
    }

    /// Implements Tencent Cloud API 3.0 (`TC3-HMAC-SHA256`) signing using Apple `CryptoKit`.
    private func sendTC3Request(
        action: String,
        body: [String: Any],
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [String: Any] {
        guard let endpoint = config.endpoint,
              let host = endpoint.host,
              !config.secretId.isEmpty,
              !config.secretKey.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写腾讯云声纹 SecretId 与 SecretKey")
        }

        let payloadData = try JSONSerialization.data(withJSONObject: body)
        let timestamp = Int(Date().timeIntervalSince1970)
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let utcDate = dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))

        let contentType = "application/json; charset=utf-8"
        let canonicalHeaders = "content-type:\(contentType)\nhost:\(host)\nx-tc-action:\(action.lowercased())\n"
        let signedHeaders = "content-type;host;x-tc-action"
        let hashedPayload = sha256Hex(payloadData)
        let canonicalRequest = "POST\n/\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(hashedPayload)"

        let credentialScope = "\(utcDate)/\(Self.service)/tc3_request"
        let stringToSign = "TC3-HMAC-SHA256\n\(timestamp)\n\(credentialScope)\n\(sha256Hex(Data(canonicalRequest.utf8)))"

        let secretDate = hmacSHA256(key: Data("TC3\(config.secretKey)".utf8), message: Data(utcDate.utf8))
        let secretService = hmacSHA256(key: secretDate, message: Data(Self.service.utf8))
        let secretSigning = hmacSHA256(key: secretService, message: Data("tc3_request".utf8))
        let signature = hmacSHA256(key: secretSigning, message: Data(stringToSign.utf8)).hexString

        let authorization = "TC3-HMAC-SHA256 Credential=\(config.secretId)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = payloadData
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(action, forHTTPHeaderField: "X-TC-Action")
        request.setValue(Self.version, forHTTPHeaderField: "X-TC-Version")
        request.setValue("\(timestamp)", forHTTPHeaderField: "X-TC-Timestamp")
        request.setValue(config.region, forHTTPHeaderField: "X-TC-Region")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudASRError.invalidResponse("腾讯云声纹响应格式异常")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudASRError.serverError(code: http.statusCode, message: String(data: data.prefix(240), encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = json["Response"] as? [String: Any] else {
            throw CloudASRError.invalidResponse("无法解析腾讯云 Response 对象")
        }
        if let err = inner["Error"] as? [String: Any] {
            let msg = err["Message"] as? String ?? err["Code"] as? String ?? "Tencent VoicePrint Error"
            throw CloudASRError.serverError(code: http.statusCode, message: msg)
        }
        return inner
    }
}

// MARK: - 2. Alibaba Cloud Voiceprint REST Adapter (POP HMAC-SHA1)

struct AlibabaCloudVoiceprintAdapter: CloudVoiceprintAdapter {
    func enroll(
        pcm16: Data,
        displayName: String,
        role: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> String {
        let wavBase64 = CloudVoiceprintEngine.wrapPCM16AsWAV(pcm16).base64EncodedString()
        let speakerId = "mf_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
        let json = try await sendAlibabaRequest(
            action: "RegisterSpeaker",
            extraParams: [
                "GroupId": config.groupId,
                "SpeakerId": speakerId,
                "SpeakerName": displayName,
                "AudioFormat": "wav",
                "SampleRate": "16000",
                "AudioData": wavBase64
            ],
            config: config,
            session: session
        )
        return (json["SpeakerId"] as? String)
            ?? ((json["Data"] as? [String: Any])?["SpeakerId"] as? String)
            ?? speakerId
    }

    func verify(
        pcm16: Data,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [VoiceprintCandidateScore] {
        let wavBase64 = CloudVoiceprintEngine.wrapPCM16AsWAV(pcm16).base64EncodedString()
        let json = try await sendAlibabaRequest(
            action: "IdentifySpeaker",
            extraParams: [
                "GroupId": config.groupId,
                "TopK": "3",
                "AudioFormat": "wav",
                "SampleRate": "16000",
                "AudioData": wavBase64
            ],
            config: config,
            session: session
        )
        let list = (json["Candidates"] as? [[String: Any]])
            ?? ((json["Data"] as? [String: Any])?["Candidates"] as? [[String: Any]])
            ?? []
        return list.compactMap { item in
            guard let id = (item["SpeakerId"] as? String) ?? (item["speaker_id"] as? String), !id.isEmpty else { return nil }
            let raw = (item["Score"] as? NSNumber)?.doubleValue ?? (item["score"] as? NSNumber)?.doubleValue ?? 0
            return VoiceprintCandidateScore(cloudProfileId: id, score: raw <= 1.0 ? raw * 100.0 : raw)
        }
    }

    func delete(
        cloudProfileId: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws {
        _ = try await sendAlibabaRequest(
            action: "DeleteSpeaker",
            extraParams: ["GroupId": config.groupId, "SpeakerId": cloudProfileId],
            config: config,
            session: session
        )
    }

    private func sendAlibabaRequest(
        action: String,
        extraParams: [String: String],
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [String: Any] {
        guard let endpoint = config.endpoint, !config.secretId.isEmpty, !config.secretKey.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写阿里云 AccessKeyId 与 AccessKeySecret")
        }

        let iso = ISO8601DateFormatter()
        iso.timeZone = TimeZone(secondsFromGMT: 0)
        var params: [String: String] = [
            "AccessKeyId": config.secretId,
            "Action": action,
            "Format": "JSON",
            "RegionId": config.region,
            "SignatureMethod": "HMAC-SHA1",
            "SignatureNonce": UUID().uuidString,
            "SignatureVersion": "1.0",
            "Timestamp": iso.string(from: Date()),
            "Version": "2019-02-28"
        ]
        for (k, v) in extraParams { params[k] = v }

        let canonicalQuery = params.keys.sorted()
            .map { "\(rfc3986Encode($0))=\(rfc3986Encode(params[$0]!))" }
            .joined(separator: "&")
        let stringToSign = "POST&%2F&\(rfc3986Encode(canonicalQuery))"
        let key = SymmetricKey(data: Data("\(config.secretKey)&".utf8))
        let signature = Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data(stringToSign.utf8), using: key)).base64EncodedString()

        let finalBody = "\(canonicalQuery)&Signature=\(rfc3986Encode(signature))"
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(finalBody.utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudASRError.invalidResponse("阿里云声纹响应异常")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudASRError.serverError(code: http.statusCode, message: String(data: data.prefix(240), encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudASRError.invalidResponse("无法解析阿里云 JSON 响应")
        }
        if let code = json["Code"] as? String, !code.isEmpty, code != "200", code.lowercased() != "ok" {
            throw CloudASRError.serverError(code: http.statusCode, message: json["Message"] as? String ?? code)
        }
        return json
    }
}

// MARK: - 3. Speechmatics Native Adapter (Zero Extra HTTP Calls)

struct SpeechmaticsNativeVoiceprintAdapter: CloudVoiceprintAdapter {
    func enroll(
        pcm16: Data,
        displayName: String,
        role: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> String {
        throw CloudASRError.unsupportedProvider("Speechmatics 原生声纹通过 WebSocket GetSpeakers 导出，请调用 enrollCluster(_:speechmaticsIdentifiers:)")
    }

    func verify(
        pcm16: Data,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [VoiceprintCandidateScore] {
        // Inline speaker identification is performed natively inside the Speechmatics WebSocket stream.
        []
    }

    func delete(
        cloudProfileId: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws {
        // Stored locally as opaque Speechmatics `speaker_identifiers`; nothing to delete remotely.
    }
}

// MARK: - 4. Custom REST Voiceprint Adapter (Bring-Your-Own Endpoint / pyannote.ai Wrapper)

struct CustomRESTVoiceprintAdapter: CloudVoiceprintAdapter {
    func enroll(
        pcm16: Data,
        displayName: String,
        role: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> String {
        guard let base = config.endpoint else {
            throw CloudASRError.invalidConfiguration("请填写自定义声纹服务 Endpoint")
        }
        let url = base.appending(path: "enroll")
        let payload: [String: Any] = [
            "group_id": config.groupId,
            "display_name": displayName,
            "role": role,
            "sample_rate": 16_000,
            "format": "wav",
            "audio_base64": CloudVoiceprintEngine.wrapPCM16AsWAV(pcm16).base64EncodedString()
        ]
        let json = try await sendJSON(url: url, method: "POST", payload: payload, config: config, session: session)
        guard let id = (json["profile_id"] as? String)
            ?? (json["voiceprint_id"] as? String)
            ?? (json["id"] as? String),
              !id.isEmpty else {
            throw CloudASRError.invalidResponse("自定义声纹接口未返回 profile_id")
        }
        return id
    }

    func verify(
        pcm16: Data,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [VoiceprintCandidateScore] {
        guard let base = config.endpoint else {
            throw CloudASRError.invalidConfiguration("请填写自定义声纹服务 Endpoint")
        }
        let url = base.appending(path: "verify")
        let payload: [String: Any] = [
            "group_id": config.groupId,
            "top_n": 3,
            "sample_rate": 16_000,
            "format": "wav",
            "audio_base64": CloudVoiceprintEngine.wrapPCM16AsWAV(pcm16).base64EncodedString()
        ]
        let json = try await sendJSON(url: url, method: "POST", payload: payload, config: config, session: session)
        let matches = (json["matches"] as? [[String: Any]])
            ?? (json["candidates"] as? [[String: Any]])
            ?? []
        return matches.compactMap { item in
            guard let id = (item["profile_id"] as? String)
                ?? (item["voiceprint_id"] as? String)
                ?? (item["id"] as? String),
                  !id.isEmpty else { return nil }
            let raw = (item["score"] as? NSNumber)?.doubleValue ?? 0
            return VoiceprintCandidateScore(cloudProfileId: id, score: raw <= 1.0 ? raw * 100.0 : raw)
        }
    }

    func delete(
        cloudProfileId: String,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws {
        guard let base = config.endpoint else { return }
        let url = base.appending(path: "voiceprints/\(cloudProfileId)")
        _ = try await sendJSON(url: url, method: "DELETE", payload: nil, config: config, session: session)
    }

    private func sendJSON(
        url: URL,
        method: String,
        payload: [String: Any]?,
        config: CloudVoiceprintConfig,
        session: URLSession
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.secretKey.isEmpty {
            request.setValue("Bearer \(config.secretKey)", forHTTPHeaderField: "Authorization")
        }
        if let payload {
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudASRError.invalidResponse("自定义声纹接口响应异常")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudASRError.serverError(code: http.statusCode, message: String(data: data.prefix(240), encoding: .utf8) ?? "")
        }
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

// MARK: - Pure-Swift Crypto & Encoding Helpers

private func sha256Hex(_ data: Data) -> String {
    Data(SHA256.hash(data: data)).hexString
}

private func hmacSHA256(key: Data, message: Data) -> Data {
    let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
    return Data(mac)
}

private func rfc3986Encode(_ string: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
