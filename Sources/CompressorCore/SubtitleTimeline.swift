import Foundation

/// Source-relative track numbers remain stable even when a trimmed track has no cues.
public struct PreparedSubtitles: Sendable {
    public var inputs: [Int: URL] = [:]
    public var inputOffsets: [Int: Double] = [:]
    public var omitted: Set<Int> = []
    public init() {}
}

enum SubtitleTimeline {
    static let supported = Set(["subrip", "ass", "ssa"])

    static func codec(_ source: MediaInfo, _ index: Int) -> String {
        if let tracks = source.subtitles, tracks.indices.contains(index) { return tracks[index].codec }
        if let codecs = source.subtitleCodecs, codecs.indices.contains(index) { return codecs[index] }
        return "unknown"
    }

    /// One demux pass for all selected text tracks, with no video/audio decoding or input seek.
    static func extract(source: MediaInfo, settings: TranscodeSettings, end: Double, folder: URL,
                        tools: EngineTools, control: EncodingControl) async throws -> [Int: URL] {
        let indices = try settings.options.subtitleIndices(count: source.subtitleCount)
            .filter { supported.contains(codec(source, $0)) }
        guard !indices.isEmpty else { return [:] }
        if indices.contains(where: { codec(source, $0) != "subrip" }), !tools.encoders.contains("ass") {
            throw CompressorError.invalid("裁切 ASS / SSA 字幕需要 FFmpeg 的 ASS 编码器；请切换引擎、排除此轨或取消剪切。")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var args = ["-hide_banner", "-nostdin", "-loglevel", "error", "-n", "-copyts", "-start_at_zero", "-i", source.url.path]
        var outputs: [Int: URL] = [:]
        for index in indices {
            let isSRT = codec(source, index) == "subrip"
            let url = folder.appendingPathComponent("source-\(index).\(isSRT ? "srt" : "ass")")
            outputs[index] = url
            args += ["-map", "0:s:\(index)", "-t", Planner.decimal(end), "-c:s", isSRT ? "copy" : "ass",
                     "-f", isSRT ? "srt" : "ass", url.path]
        }
        try await control.waitUntilResumed()
        _ = try await ProcessRunner.run(tools.ffmpeg, args, control: control, captureStdout: false)
        return outputs
    }

    static func prepare(raw: [Int: URL], start: Double, duration: Double, folder: URL,
                        tools: EngineTools, control: EncodingControl) async throws -> PreparedSubtitles {
        guard !raw.isEmpty else { return PreparedSubtitles() }
        return try await BackgroundWork.run {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var result = PreparedSubtitles()
            for index in raw.keys.sorted() {
                try await control.waitUntilResumed()
                guard let url = raw[index] else { continue }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 64 * 1024 * 1024 else { throw CompressorError.invalid("字幕 \(index + 1) 超过 64 MB，无法安全裁切；请排除此轨或取消剪切。") }
                let text = try String(contentsOf: url, encoding: .utf8)
                let clipped = try clip(text, ass: url.pathExtension == "ass", start: start, duration: duration)
                if clipped.count == 0 { result.omitted.insert(index); continue }
                let output = folder.appendingPathComponent("trimmed-\(index).\(url.pathExtension)")
                try clipped.text.write(to: output, atomically: true, encoding: .utf8)
                result.inputs[index] = output
                // FFmpeg normally subtracts each input's start_time. Compensate a text
                // demuxer's nonzero start so a first cue at 5 s does not move to 0 s.
                try await control.waitUntilResumed()
                let probe = try await ProcessRunner.run(tools.ffprobe, ["-v", "error", "-show_entries", "format=start_time", "-of", "json", output.path], control: control)
                let timing = try JSONDecoder().decode(TextTiming.self, from: probe.stdout)
                if let text = timing.format?.start_time, let offset = Double(text), offset.isFinite {
                    result.inputOffsets[index] = offset
                }
            }
            return result
        }
    }

    /// Round inward to the subtitle format's precision; retain cues crossing either boundary.
    static func clip(_ text: String, ass: Bool, start: Double, duration: Double) throws -> (text: String, count: Int) {
        guard start.isFinite, duration.isFinite, start >= 0, duration > 0,
              start + duration < 36_000_000 else { throw malformed() }
        let unit = ass ? 100 : 1000
        let startTicks = Int((start * Double(unit)).rounded(.up))
        let endTicks = Int(((start + duration) * Double(unit)).rounded(.down))
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        var count = 0
        func interval(_ a: String, _ b: String) throws -> (String, String)? {
            let from = try parseTime(a, unit: unit), to = try parseTime(b, unit: unit)
            guard to >= from else { throw malformed() }
            let low = max(startTicks, from), high = min(endTicks, to)
            guard high > low else { return nil }
            return (formatTime(low - startTicks, unit: unit), formatTime(high - startTicks, unit: unit))
        }
        if ass {
            var events = false
            var fields: [String] = []
            var output: [String] = []
            for line in normalized.components(separatedBy: "\n") {
                try Task.checkCancellation()
                let stripped = line.trimmingCharacters(in: .whitespaces)
                if stripped.hasPrefix("[") { events = stripped.lowercased() == "[events]" }
                if events && stripped.lowercased().hasPrefix("format:") {
                    fields = stripped.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                }
                if events && (stripped.hasPrefix("Dialogue:") || stripped.hasPrefix("Comment:")) {
                    guard let colon = stripped.firstIndex(of: ":"), let a = fields.firstIndex(of: "start"),
                          let b = fields.firstIndex(of: "end"), fields.last == "text" else { throw malformed() }
                    var values = stripped[stripped.index(after: colon)...].split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false).map(String.init)
                    guard values.count == fields.count else { throw malformed() }
                    guard let clipped = try interval(values[a], values[b]) else { continue }
                    values[a] = clipped.0; values[b] = clipped.1
                    output.append(String(stripped[...colon]) + values.joined(separator: ","))
                    if stripped.hasPrefix("Dialogue:") { count += 1 }
                } else { output.append(line) }
            }
            return (output.joined(separator: "\n"), count)
        }
        var blocks: [String] = []
        for block in normalized.components(separatedBy: "\n\n") {
            try Task.checkCancellation()
            let lines = block.components(separatedBy: "\n").drop(while: { $0.isEmpty })
            guard !lines.isEmpty else { continue }
            let rows = Array(lines)
            guard rows.count >= 3, Int(rows[0].trimmingCharacters(in: .whitespaces)) != nil else { throw malformed() }
            let times = rows[1].components(separatedBy: " --> ")
            guard times.count == 2 else { throw malformed() }
            // FFmpeg's SRT muxer may append positioning data after the end time.
            let endParts = times[1].split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard let endTime = endParts.first else { throw malformed() }
            guard let clipped = try interval(times[0], String(endTime)) else { continue }
            count += 1
            let positioning = endParts.count == 2 ? " " + String(endParts[1]) : ""
            blocks.append("\(count)\n\(clipped.0) --> \(clipped.1)\(positioning)\n" + rows.dropFirst(2).joined(separator: "\n"))
        }
        return (blocks.joined(separator: "\n\n") + "\n", count)
    }

    private static func parseTime(_ value: String, unit: Int) throws -> Int {
        let parts = value.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == ":" || $0 == "," || $0 == "." })
        guard parts.count == 4, let h = Int(parts[0]), let m = Int(parts[1]), let s = Int(parts[2]), let f = Int(parts[3]),
              (0...9999).contains(h), (0..<60).contains(m), (0..<60).contains(s), (0..<unit).contains(f),
              parts[3].count == (unit == 100 ? 2 : 3) else { throw malformed() }
        return ((h * 60 + m) * 60 + s) * unit + f
    }
    private static func formatTime(_ ticks: Int, unit: Int) -> String {
        let seconds = ticks / unit
        return String(format: unit == 100 ? "%d:%02d:%02d.%02d" : "%02d:%02d:%02d,%03d",
                      seconds / 3600, seconds / 60 % 60, seconds % 60, ticks % unit)
    }
    private static func malformed() -> CompressorError { .invalid("文本字幕时间轴无法解析，未继续转码。请排除此字幕轨或取消剪切后重试。") }
    private struct TextTiming: Decodable {
        var format: Format?
        struct Format: Decodable { var start_time: String? }
    }
}
