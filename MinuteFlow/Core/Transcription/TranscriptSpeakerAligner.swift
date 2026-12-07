import Foundation

enum TranscriptSpeakerAligner {
    static func align(
        segments: [TranscriptSegment],
        with result: SpeakerDiarizationResult
    ) -> [TranscriptSegment] {
        var eligible = result.turns.filter { $0.endTime > $0.startTime }.sorted { $0.startTime < $1.startTime }
        // Avoid guessing a text boundary from a timestamp. Keep original paragraph IDs,
        // user edits, and fragments; assign a name only when the whole row has evidence.
        return segments.filter(\.isFinal).sorted { $0.startTime < $1.startTime }.map { segment in
            eligible.removeAll { $0.endTime <= segment.startTime }
            guard segment.speakerAttribution != .manual else { return segment }
            var copy = segment
            var overlaps: [String: Double] = [:]
            var credible: [String: Double] = [:]
            let duration = segment.endTime - segment.startTime
            for turn in eligible.prefix(while: { $0.startTime < segment.endTime }) {
                guard turn.source == nil || segment.source == turn.source else { continue }
                let length = min(segment.endTime, turn.endTime) - max(segment.startTime, turn.startTime)
                if length > 0 {
                    overlaps[turn.speakerID, default: 0] += length
                    if turn.confidence >= 0.60 { credible[turn.speakerID, default: 0] += length }
                }
            }
            let meaningful = overlaps.filter { $0.value >= min(0.2, duration * 0.25) }
            let speaker = meaningful.count == 1 ? meaningful.first : nil
            copy.speakerID = speaker.flatMap { (credible[$0.key] ?? 0) >= duration * 0.55 ? $0.key : nil }
            copy.markdownSpeakerLabel = copy.speakerID.flatMap { id in
                Int(id.dropFirst(8)).map { "说话人 \($0)" }
            }
            copy.speakerAttribution = copy.speakerID != nil ? .automatic : (meaningful.count > 1 ? .overlap : .unknown)
            return copy
        }
    }
}

enum ASRTextSanitizer {
    static func clean(_ value: String) -> String {
        var text = value
        text = text.replacingOccurrences(
            of: #"(?:\s*<chinese>\s*){2,}"#,
            with: " ",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"[ \t]{2,}"#,
            with: " ",
            options: .regularExpression
        )
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}


