import Foundation

public struct VideoPacketSummary: Sendable, Equatable {
    public var frameCount: Int
    public var firstPTS: Double?
    public var lastPTS: Double?
    public var duration: Double?
    public var nonMonotonicDTSCount: Int
    public var maxPTSGap: Double?
    public var hasMixedIntervals = false

    public init(frameCount: Int, firstPTS: Double? = nil, lastPTS: Double? = nil,
                duration: Double? = nil, nonMonotonicDTSCount: Int = 0, maxPTSGap: Double? = nil) {
        self.frameCount = frameCount
        self.firstPTS = firstPTS
        self.lastPTS = lastPTS
        self.duration = duration
        self.nonMonotonicDTSCount = nonMonotonicDTSCount
        self.maxPTSGap = maxPTSGap
    }
}

/// Reuses the normal post-encode probe; segmented encodes add a lightweight packet-header scan without video decoding.
enum OutputVerification {
    /// ffprobe compact output is read in batches. Keep only numeric PTS values for
    /// display ordering, since B frames can arrive in a different decode order.
    static func summarizeVideoPackets(_ data: Data, control: EncodingControl = EncodingControl()) async throws -> VideoPacketSummary {
        var ptsList: [Double] = []
        var maxEndPTS: Double?
        var previousDTS: Double?
        var nonMonotonicDTS = 0
        var packetCount = 0
        var cursor = data.startIndex
        while cursor < data.endIndex {
            try await control.waitUntilResumed()
            let limit = min(cursor + 256 * 1024, data.endIndex)
            let end: Int
            if limit == data.endIndex {
                end = limit
            } else if let newline = data[cursor..<limit].lastIndex(of: 10) {
                end = newline + 1
            } else {
                throw failure("视频包时间戳格式")
            }
            let text = String(decoding: data[cursor..<end], as: UTF8.self)
            for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("packet|") {
                var pts: Double?
                var duration = 0.0
                packetCount += 1
                for field in line.split(separator: "|").dropFirst() {
                    guard let separator = field.firstIndex(of: "="),
                          let value = Double(field[field.index(after: separator)...]), value.isFinite else { continue }
                    switch field[..<separator] {
                    case "pts_time": pts = value
                    case "duration_time": duration = max(0, value)
                    case "dts_time":
                        if let previousDTS, value < previousDTS - 0.0005 { nonMonotonicDTS += 1 }
                        previousDTS = value
                    default: break
                    }
                }
                if let pts {
                    ptsList.append(pts)
                    maxEndPTS = max(maxEndPTS ?? pts, pts + duration)
                }
            }
            cursor = end
        }
        try await control.waitUntilResumed()
        guard packetCount > 0, let maxEndPTS, !ptsList.isEmpty else { throw failure("视频包时间戳") }
        ptsList.sort()
        var maxGap: Double?
        let averageGap = (ptsList[ptsList.count - 1] - ptsList[0]) / Double(max(1, ptsList.count - 1))
        let tolerance = max(0.002, averageGap * 0.10)
        var shorter = 0, longer = 0
        for index in 1..<ptsList.count {
            if index.isMultiple(of: 16384) { try await control.waitUntilResumed() }
            let gap = ptsList[index] - ptsList[index - 1]
            maxGap = max(maxGap ?? 0, gap)
            if gap > 0 && gap < averageGap - tolerance { shorter += 1 }
            if gap > averageGap + tolerance { longer += 1 }
        }
        let span = maxEndPTS - ptsList[0]
        var summary = VideoPacketSummary(frameCount: packetCount, firstPTS: ptsList.first, lastPTS: ptsList.last,
                                         duration: span > 0 ? span : nil, nonMonotonicDTSCount: nonMonotonicDTS,
                                         maxPTSGap: maxGap)
        // A single seam or millisecond time-base rounding should not turn CFR into VFR.
        summary.hasMixedIntervals = min(shorter, longer) >= max(4, ptsList.count / 20)
        return summary
    }

    static func videoIntegrity(source: MediaInfo, plan: ResolvedPlan, output: MediaInfo,
                               packetSummary: VideoPacketSummary? = nil, segmented: Bool = false) throws -> [String] {
        var notes: [String] = []
        let trackDuration = packetSummary?.duration ?? output.videoDuration
        let actualDuration = trackDuration ?? output.duration
        // An audio tail can legitimately outlast the source picture. Only compare
        // the video interval when both sides have stream-level timing.
        var expectedDuration = plan.duration
        if trackDuration != nil, let sourceDuration = source.videoDuration, sourceDuration.isFinite, sourceDuration > plan.start {
            expectedDuration = min(plan.duration, sourceDuration - plan.start)
        }
        guard actualDuration.isFinite, actualDuration > 0 else {
            throw failure("视频流时长无效")
        }

        let isLikelyVFR = !plan.filters.contains(where: { $0.hasPrefix("fps=") }) &&
            (packetSummary?.hasMixedIntervals == true ||
             (source.nominalFPS > 0 && abs(source.fps - source.nominalFPS) / source.nominalFPS >= 0.05))
        if !plan.customGeometry && plan.duration > 0 {
            let durationTolerance = max(0.5, min(2.0, expectedDuration * (isLikelyVFR ? 0.05 : 0.03)), 4.0 / max(1, plan.fps))
            if abs(actualDuration - expectedDuration) > durationTolerance {
                throw CompressorError.engine(
                    L10n.fmt("输出复核失败：视频流实际时长（%.2f 秒）与计划时长（%.2f 秒）偏差过大，可能存在截断，未提交输出文件。", actualDuration, expectedDuration)
                )
            }
        }

        // Prefer an actual frame count. Packet count is only a fallback estimate.
        let frameCount = output.videoFrameCount ?? packetSummary?.frameCount
        if let frameCount {
            guard frameCount > 0 else { throw failure("视频帧数为 0") }
            if !plan.customGeometry && !isLikelyVFR && plan.duration >= 1.0 && plan.fps > 0 {
                let expectedFrames = expectedDuration * plan.fps
                let minimumFrames = max(1.0, (expectedFrames * 0.85).rounded() - 3)
                if Double(frameCount) < minimumFrames {
                    throw CompressorError.engine(
                        L10n.fmt("输出复核失败：视频实际帧数（%lld 帧）明显少于计划预期，可能存在丢帧或截断，未提交输出文件。", frameCount)
                    )
                }
            }
        }

        if let summary = packetSummary {
            if summary.nonMonotonicDTSCount > 0 {
                throw CompressorError.engine(
                    L10n.fmt("输出复核失败：检测到 %lld 处视频解码时间戳倒退，分段拼接可能异常，未提交输出文件。", summary.nonMonotonicDTSCount)
                )
            }
            if let gap = summary.maxPTSGap {
                let gapThreshold = isLikelyVFR ? 2.5 : max(1.5, 15.0 / max(1, plan.fps))
                if gap > gapThreshold {
                    notes.append(L10n.fmt("检测到最大帧间隔 %.2f 秒，请重点检查分段切点附近的画面衔接。", gap))
                }
            }
            notes.append(L10n.fmt("已检查 %lld 个视频包，视频时长 %.2f 秒。", summary.frameCount, actualDuration))
        } else if segmented {
            notes.append(L10n.fmt("已复核视频流时长 %.2f 秒。", actualDuration))
        }

        return notes
    }

    static func tracks(source: MediaInfo, settings: TranscodeSettings, output: MediaInfo,
                       prepared: PreparedSubtitles = PreparedSubtitles()) throws -> [String] {
        let options = settings.options
        let audio = try (settings.audioMode == .remove ? [] : options.audioIndices(count: source.audio.count))
        let subtitles = try options.subtitleIndices(count: source.subtitleCount).filter { !prepared.omitted.contains($0) }
        try require(output.audio.count == audio.count, "音轨数量")
        try require(output.subtitleCount == subtitles.count, "字幕轨数量")
        for (destination, index) in audio.enumerated() {
            let original = source.audio[index], actual = output.audio[destination]
            let name = "音轨 \(destination + 1)（源 \(index + 1)）"
            try require(actual.codec == (settings.audioMode == .copy ? original.codec : "aac"), "\(name)编码")
            try metadata(language: actual.language, title: actual.title, sourceLanguage: original.language,
                         sourceTitle: original.title, edit: options.audioMetadata?[index], copy: options.copyMetadata,
                         checkCopiedTitle: settings.container == .mkv, name: name)
            if let requested = options.defaultAudioIndex {
                try require(actual.isDefault == (requested == index), "\(name)默认标记")
            }
        }
        for (destination, index) in subtitles.enumerated() {
            guard let tracks = output.subtitles, tracks.indices.contains(destination) else {
                throw failure("字幕详细参数缺失")
            }
            let actual = tracks[destination]
            let name = "字幕 \(destination + 1)（源 \(index + 1)）"
            let originalCodec = SubtitleTimeline.codec(source, index)
            let expectedCodec = prepared.inputs[index] != nil && originalCodec == "ssa" ? "ass" : originalCodec
            if expectedCodec != "unknown" { try require(actual.codec == expectedCodec, "\(name)编码") }
            let original = source.subtitles.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            try metadata(language: actual.language, title: actual.title, sourceLanguage: original?.language,
                         sourceTitle: original?.title, edit: options.subtitleMetadata?[index], copy: options.copyMetadata,
                         checkCopiedTitle: original != nil, name: name)
            if let requested = options.defaultSubtitleIndex {
                try require(actual.isDefault == (requested == index), "\(name)默认标记")
            }
            if let original { try require(actual.isForced == original.isForced, "\(name)强制标记") }
        }
        let fonts = options.copyFonts ? (source.attachments ?? []).filter(\.isFont) : []
        let actualFonts = output.attachments ?? []
        try require(actualFonts.count == fonts.count, "字体附件数量")
        for (index, font) in fonts.enumerated() {
            let filename = font.filename ?? "font-\(index + 1).\(font.codec == "otf" ? "otf" : "ttf")"
            try require(actualFonts[index].filename == filename, "字体附件 \(index + 1) 文件名")
            try require(actualFonts[index].mimeType?.lowercased() == font.outputMIME.lowercased(), "字体附件 \(index + 1) 类型")
        }
        var notes = ["已复核 \(audio.count) 条音轨、\(subtitles.count) 条字幕的数量、编码及适用标记；字体附件 \(fonts.count) 个。",
                     "复核覆盖语言、MKV 保留标题、显式标题/默认设置和字幕强制标记；自动默认轨由封装器决定。"]
        if !prepared.inputs.isEmpty {
            notes.append("\(prepared.inputs.count) 条文本字幕已裁切到片段范围并从零计时；ASS 行内动画/卡拉 OK 效果需人工检查。")
        }
        if !prepared.omitted.isEmpty {
            notes.append("源字幕 \(prepared.omitted.sorted().map { String($0 + 1) }.joined(separator: "、")) 在此片段内无内容，已省略。")
        }
        if let requested = options.defaultSubtitleIndex, prepared.omitted.contains(requested) {
            notes.append("指定的默认字幕在片段内无内容，输出未指定替代默认字幕。")
        }
        if subtitles.contains(where: { prepared.inputs[$0] == nil }),
           settings.trimStart > 0 || (settings.trimEnd > 0 && settings.trimEnd < source.duration) {
            notes.append("复制字幕的数据包边界未逐条复核，请检查剪切入点和出点。")
        }
        return notes
    }

    private static func metadata(language: String, title: String?, sourceLanguage: String?, sourceTitle: String?,
                                 edit: TrackMetadataEdit?, copy: Bool, checkCopiedTitle: Bool, name: String) throws {
        let explicitLanguage = edit?.normalizedLanguage ?? ""
        if !explicitLanguage.isEmpty {
            try require(canonical(language) == canonical(explicitLanguage), "\(name)语言")
        } else if copy, let sourceLanguage {
            try require(canonical(language) == canonical(sourceLanguage), "\(name)语言")
        }
        if edit?.clearTitle == true { try require((title ?? "").isEmpty, "\(name)清除标题") }
        else if let requested = edit?.title, !requested.isEmpty { try require(title == requested, "\(name)标题") }
        else if copy && checkCopiedTitle { try require((title ?? "") == (sourceTitle ?? ""), "\(name)保留标题") }
    }

    // Containers can normalize ISO 639-2 terminological codes to bibliographic aliases.
    private static func canonical(_ value: String) -> String {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aliases = ["zho": "chi", "deu": "ger", "fra": "fre", "ces": "cze", "nld": "dut", "ell": "gre",
                       "ron": "rum", "slk": "slo", "bod": "tib", "cym": "wel", "eus": "baq", "fas": "per",
                       "hye": "arm", "isl": "ice", "kat": "geo", "mkd": "mac", "mri": "mao", "msa": "may",
                       "mya": "bur", "sqi": "alb"]
        return aliases[code] ?? (code.isEmpty ? "und" : code)
    }
    private static func require(_ condition: Bool, _ field: String) throws { if !condition { throw failure(field) } }
    private static func failure(_ field: String) -> CompressorError {
        .engine("输出复核失败：\(field)与计划不符，未提交输出文件。请重新读取源文件信息、检查轨道选择/标记并重试；MP4 标题无法保留时可改用 MKV。")
    }
}
