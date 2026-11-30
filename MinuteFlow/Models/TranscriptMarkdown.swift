import Foundation

/// The visible fenced blocks are the only transcript text. Comments store only
/// structural fields, never an encoded second copy of the recognition results.
enum TranscriptMarkdown {
    private static let marker = "<!-- minuteflow-transcript:1 -->"
    private struct Segment: Codable {
        let id: UUID
        let start: Double
        let end: Double
        let source: TranscriptSource
        let speaker: String?
        let final: Bool
        let attribution: SpeakerAttribution?
    }
    enum Failure: Error { case malformed }

    static func encode(_ segments: [TranscriptSegment], title: String, date: Date?, names: [String: String]) throws -> Data {
        func oneLine(_ value: String) -> String { value.components(separatedBy: .newlines).joined(separator: " ") }
        var output = "# \(oneLine(title))\n\n\(marker)\n\n"
        if let date { output += "会议时间：\(date.ISO8601Format())\n\n" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for segment in segments {
            guard segment.startTime >= 0, segment.endTime >= segment.startTime,
                  segment.endTime < Double(Int.max / 1000) else { throw Failure.malformed }
            let meta = Segment(id: segment.id, start: segment.startTime, end: segment.endTime,
                               source: segment.source, speaker: segment.speakerID, final: segment.isFinal,
                               attribution: segment.speakerAttribution)
            let label = segment.speakerID.map { segment.markdownSpeakerLabel ?? names[$0] ?? $0 } ?? segment.unattributedSpeakerLabel
            let body = (segment.normalizedText ?? segment.text).replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            var run = 0, maximum = 2
            for c in body.utf8 {
                run = c == 96 ? run + 1 : 0
                maximum = max(run, maximum)
            }
            let fence = String(repeating: "`", count: maximum + 1)
            let payload = try encoder.encode(meta).base64EncodedString()
            output += "### \(timestamp(meta.start))–\(timestamp(meta.end)) · \(oneLine(label))\n\n"
            output += "<!-- mf-segment:\(payload) -->\n\(fence)\n\(body)\n\(fence)\n\n"
        }
        return Data(output.utf8)
    }

    static func isCurrent(_ data: Data) -> Bool {
        String(data: data, encoding: .utf8)?.components(separatedBy: "\n").prefix(4).contains(marker) == true
    }

    static func header(_ data: Data) -> (title: String?, date: Date?) {
        let lines = String(decoding: data.prefix(4096), as: UTF8.self).components(separatedBy: .newlines).prefix(12)
        let title = lines.first(where: { $0.hasPrefix("# ") }).map { String($0.dropFirst(2)) }
        let date = lines.first(where: { $0.hasPrefix("会议时间：") })
            .flatMap { ISO8601DateFormatter().date(from: String($0.dropFirst("会议时间：".count))) }
        return (title, date)
    }

    static func decode(_ data: Data) throws -> [TranscriptSegment] {
        guard var text = String(data: data, encoding: .utf8) else { throw Failure.malformed }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.prefix(4).contains(marker) else { return decodeLegacy(lines) }
        var cursor = 0
        var result: [TranscriptSegment] = []
        var ids = Set<UUID>()
        while cursor < lines.count {
            let line = lines[cursor]
            cursor += 1
            guard line.hasPrefix("### ") else {
                if line.hasPrefix("<!-- mf-segment:") { throw Failure.malformed }
                continue
            }
            guard cursor + 2 < lines.count, lines[cursor].isEmpty else { throw Failure.malformed }
            let metadata = lines[cursor + 1], fence = lines[cursor + 2]
            let prefix = "<!-- mf-segment:", suffix = " -->"
            guard metadata.hasPrefix(prefix), metadata.hasSuffix(suffix), fence.count >= 3,
                  fence.allSatisfy({ $0 == "`" }),
                  let raw = Data(base64Encoded: String(metadata.dropFirst(prefix.count).dropLast(suffix.count))) else {
                throw Failure.malformed
            }
            let meta = try JSONDecoder().decode(Segment.self, from: raw)
            cursor += 3
            guard let end = lines[cursor...].firstIndex(of: fence), end > cursor,
                  ids.insert(meta.id).inserted, meta.start >= 0, meta.end >= meta.start else { throw Failure.malformed }
            let body = lines[cursor..<end].joined(separator: "\n")
            var segment = TranscriptSegment(id: meta.id, startTime: meta.start, endTime: meta.end,
                text: body, source: meta.source, isFinal: meta.final, speakerID: meta.speaker)
            segment.speakerAttribution = meta.attribution
            if meta.speaker != nil, let separator = line.range(of: " · ") {
                segment.markdownSpeakerLabel = String(line[separator.upperBound...])
            }
            result.append(segment)
            cursor = end + 1
        }
        return result
    }

    private static func decodeLegacy(_ lines: [String]) -> [TranscriptSegment] {
        let expression = try! NSRegularExpression(pattern: #"^###\s+(\d+(?::\d{2}){1,2})(?:[.,](\d{1,3}))?\s+·\s+(.+)$"#)
        var sections: [(Double, String, [String])] = []
        for line in lines {
            let ns = line as NSString
            if let match = expression.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let time = ns.substring(with: match.range(at: 1)).split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
                let sub = match.range(at: 2)
                let fraction = sub.location == NSNotFound ? 0 : Double("0." + ns.substring(with: sub)) ?? 0
                sections.append((time + fraction, ns.substring(with: match.range(at: 3)), []))
            } else if !sections.isEmpty { sections[sections.count - 1].2.append(line) }
        }
        if sections.isEmpty {
            let plain = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plain.isEmpty else { return [] }
            return [TranscriptSegment(startTime: 0, endTime: 0, text: plain, source: .mixed, isFinal: true)]
        }
        return sections.enumerated().map { index, section in
            let source = TranscriptSource.allCases.first { $0.title == section.1 }
            let end = index + 1 < sections.count ? max(section.0, sections[index + 1].0) : section.0
            return TranscriptSegment(startTime: section.0, endTime: end,
                text: section.2.joined(separator: "\n").trimmingCharacters(in: .newlines),
                source: source ?? .mixed, isFinal: true, speakerID: source == nil ? section.1 : nil)
        }
    }

    private static func timestamp(_ seconds: TimeInterval) -> String {
        let ms = Int(seconds * 1000)
        return String(format: "%02lld:%02lld:%02lld.%03lld", Int64(ms / 3_600_000),
                      Int64(ms / 60_000 % 60), Int64(ms / 1000 % 60), Int64(ms % 1000))
    }
}
