import Foundation

/// Reuses the normal post-encode probe; no additional media decode is required.
enum OutputVerification {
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
