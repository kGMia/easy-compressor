import Foundation

public enum Planner {
    public static func recommend(_ source: MediaInfo, codec: VideoCodec) -> (crf: Double, explanation: String) {
        var settings = TranscodeSettings(); settings.codec = codec
        if codec == .vp9 { settings.container = .mkv }
        return recommend(source, settings: settings)
    }

    public static func recommend(_ source: MediaInfo, settings: TranscodeSettings,
                                 analysis: ContentAnalysis? = nil,
                                 preset: QualityRecommendationPreset = .balanced) -> (crf: Double, explanation: String) {
        let base: Double = settings.codec == .h264 ? 21 : settings.codec == .hevc ? 24 : 30
        var candidate = settings
        // Recommending quality must also work after switching from a wider CRF scale.
        candidate.crf = base
        let plan = try? resolve(source, candidate)
        let width = plan?.width ?? source.displayWidth, height = plan?.height ?? source.displayHeight
        // Pixel count handles portrait and anamorphic media without treating the long
        // edge alone as a measure of the amount of detail in the output.
        let pixels = Double(width) * Double(height)
        var adjustment = pixels <= 640 * 480 ? -3.0 : pixels <= 1280 * 720 ? -2.0 : 0
        var reasons = ["\(width)×\(height) \(plan == nil ? "源显示尺寸（设置无效，暂作参考）" : "计划尺寸")"]
        if adjustment < 0 { reasons.append("小画面优先保留细节") }
        if source.isHDR && settings.options.hdrMode == .preserve {
            adjustment -= 1; reasons.append("HDR 使用更保守起点")
        }
        if settings.options.tune == .grain {
            adjustment -= 2; reasons.append("颗粒调优保留更多纹理")
        }
        if let analysis, analysis.analyzedSource == source {
            let evidence = analysis.qualityEvidence
            if source.isHDR || settings.trimStart > 0 || settings.trimEnd > 0 || settings.denoise
                || settings.options.filters.editsDetail || !settings.videoFilter.isEmpty {
                reasons.append("采样不代表当前 HDR／剪切／滤镜结果，采用基础质量建议")
            } else if let evidence,
                      evidence.independentWindows,
                      evidence.totalWindows >= 3,
                      evidence.usableWindows >= max(3, Int(ceil(Double(evidence.totalWindows) * 0.65))) {
                // Never raise CRF because a few sampled frames look simple. High residual
                // can be texture OR noise; both justify testing a more conservative start.
                let detailThreshold = max(2, Int(ceil(Double(evidence.usableWindows) * 0.6)))
                let motionThreshold = max(2, Int(ceil(Double(evidence.totalWindows) * 0.6)))
                let detail = evidence.nativeSpatialSampling && evidence.detailedWindows >= detailThreshold
                let motion = evidence.movingWindows >= motionThreshold
                adjustment -= Double((detail ? 1 : 0) + (motion ? 1 : 0))
                reasons.append(detail ? "多窗口纹理／噪点较多，保守保留细节" : "采样未要求额外保留细节")
                if motion { reasons.append("多窗口持续变化，质量再保守一档") }
            } else { reasons.append("采样不足或窗口对比度偏低，采用基础质量建议") }
        }
        let baseline = min(settings.codec.maximumCRF, max(0, base + max(-5, adjustment)))
        if preset != .balanced {
            let delta = preset.crfOffset < 0 ? "CRF −\(Int(-preset.crfOffset))" : "CRF +\(Int(preset.crfOffset))"
            reasons.append("推荐偏好「\(preset.rawValue)」（\(delta)）")
        }
        let value = min(settings.codec.maximumCRF, max(0, baseline + preset.crfOffset))
        let range = "\(Int(max(0, value - 2)))–\(Int(min(settings.codec.maximumCRF, value + 2)))"
        var explanation = "\(reasons.joined(separator: "；"))。建议 CRF \(Int(value))，可在 \(range) 试编码比较。"
        if !settings.videoFilter.isEmpty { explanation += "自定义滤镜后的尺寸/细节未纳入。" }
        explanation += "这是启发式起点，不保证最优或更小；高帧率、低源码率不会自动放宽质量。"
        return (value, explanation)
    }

    public static func resolve(_ source: MediaInfo, _ s: TranscodeSettings) throws -> ResolvedPlan {
        guard source.duration.isFinite, source.duration > 0, source.fps.isFinite, source.fps > 0,
              source.displayWidth >= 2, source.displayHeight >= 2 else { throw CompressorError.invalid("源视频的尺寸、时长或帧率无效。") }
        let options = s.options
        try options.encoding.validate()
        try options.filters.validate()
        let controls = options.encoding
        guard Double(options.maxVideoKbps) * controls.bufferSeconds * 1000 <= Double(Int32.max) else {
            throw CompressorError.invalid("峰值码率与缓冲秒数的乘积超过编码器缓冲上限，请减少其中一项。")
        }
        if controls.bFrames != -1 || controls.referenceFrames != 0 {
            guard s.encoder == .software, [.h264, .hevc].contains(s.codec) else {
                throw CompressorError.invalid("B 帧与参考帧控制仅用于 H.264 / HEVC 软件编码；切换编码器后请重置高级编码。")
            }
            if options.tune == .zerolatency && controls.bFrames > 0 {
                throw CompressorError.invalid("低延迟调优不能搭配 B 帧，请将 B 帧设为 0 或自动。")
            }
        }
        if controls.speedOverride != -1 {
            guard s.encoder == .software, [.av1, .vp9].contains(s.codec),
                  controls.speedOverride <= (s.codec == .vp9 ? 5 : 8) else {
                throw CompressorError.invalid("数值速度覆盖仅支持 AV1 0–8、VP9 0–5；-1 跟随快速／均衡／精细。")
            }
        }
        let depth = outputBitDepth(source, s)
        let subtitleIndices = try options.subtitleIndices(count: source.subtitleCount)
        let audioIndices = try (s.audioMode == .remove ? [] : options.audioIndices(count: source.audio.count))
        for (name, selected, requested) in [("音轨", audioIndices, options.defaultAudioIndex), ("字幕", subtitleIndices, options.defaultSubtitleIndex)] {
            if let requested, requested < -1 || (requested >= 0 && !selected.contains(requested)) {
                throw CompressorError.invalid("默认\(name)必须是本次保留的源轨编号，请重新选择或使用自动。")
            }
        }
        for (name, count, edits) in [("音轨", source.audio.count, options.audioMetadata), ("字幕", source.subtitleCount, options.subtitleMetadata)] {
            for (index, edit) in edits ?? [:] {
                guard index >= 0 && index < count else { throw CompressorError.invalid("\(name)标记对应的源编号不存在，请重置该类标记。") }
                try edit.validate()
            }
        }
        if options.copyFonts {
            guard s.container == .mkv else { throw CompressorError.invalid("字体附件复制需要 MKV 容器。") }
            guard source.attachments != nil else { throw CompressorError.invalid("尚无附件信息，请先重新读取媒体信息。") }
        }
        let preservingHDR = source.isHDR && options.hdrMode == .preserve
        if preservingHDR && options.filters.editsDetail {
            throw CompressorError.invalid("内置锐化、去色带和灰度目前用于 SDR；请关闭这些滤镜或先转换为 SDR。")
        }
        guard !(s.encoder == .hardware && s.codec == .h264 && depth == 10) else { throw CompressorError.invalid("H.264 硬件编码不支持 10-bit，请选 HEVC 或 8-bit。") }
        if preservingHDR {
            guard depth == 10, [.av1, .hevc].contains(s.codec), s.encoder == .software else {
                throw CompressorError.invalid("保留 HDR 请使用 AV1 / HEVC 软件编码与 10-bit（或跟随源文件）。其他组合可先转换为 SDR。")
            }
            guard source.colorPrimaries == "bt2020", ["bt2020nc", "bt2020c"].contains(source.colorSpace) else {
                throw CompressorError.invalid("HDR 素材的色域/矩阵标记不完整，无法可靠保留；请先修正源文件标记。")
            }
        }
        if source.hdrMetadata?.hasDolbyVision == true {
            guard source.hdrMetadata?.dolbyVisionProfile == 8, source.isHDR else {
                throw CompressorError.invalid("目前仅支持 Dolby Vision Profile 8 的 HDR 基础层。Profile 5 等格式不能直接按普通 HDR 转码。")
            }
        }
        if source.hdrMetadata?.hasDynamicMetadata == true && !options.allowDynamicHDRLoss {
            throw CompressorError.invalid("检测到 Dolby Vision / HDR10+。请在色彩设置中明确允许舍弃动态元数据，或保留原文件。")
        }
        guard options.keyframeSeconds.isFinite, (0...30).contains(options.keyframeSeconds),
              (0...400000).contains(options.maxVideoKbps), options.sdrWhiteNits.isFinite, (80...400).contains(options.sdrWhiteNits),
              [0, 44100, 48000, 96000].contains(options.audioSampleRate), options.audioGainDB.isFinite,
              (-30...20).contains(options.audioGainDB) else { throw CompressorError.invalid("高级编码或音频参数超出范围。") }
        if options.maxVideoKbps > 0 && s.usesBitrate && options.maxVideoKbps < s.videoKbps { throw CompressorError.invalid("峰值码率不能低于目标平均码率。") }
        if options.tune != .none && (s.encoder == .hardware || [.av1, .vp9].contains(s.codec) || (s.codec == .hevc && [.film, .animation].contains(options.tune))) {
            throw CompressorError.invalid("此编码器不支持所选内容调优，请选择默认或切换编码器。")
        }
        if s.codec == .vp9 && s.container != .mkv { throw CompressorError.invalid("VP9 当前使用 MKV 容器，请切换容器。") }
        if s.codec == .vp9 && !s.usesBitrate && options.maxVideoKbps > 0 { throw CompressorError.invalid("VP9 恒定质量暂不支持峰值码率，请设为 0 或使用目标码率。") }
        if options.subtitles != .drop && s.container != .mkv { throw CompressorError.invalid("复制字幕需要 MKV 容器。") }
        if s.audioMode != .aac && options.filters.editsAudio {
            throw CompressorError.invalid("高低通滤镜需要 AAC 音频模式；移除或复制音频时请关闭音频滤镜。")
        }
        if s.audioMode == .copy && (options.audioChannels != .source || options.audioSampleRate != 0 || options.audioGainDB != 0) {
            throw CompressorError.invalid("调整声道、采样率或增益需要 AAC 音频模式。")
        }
        guard source.sar.isFinite, source.sar > 0, source.displayWidth <= 32768, source.displayHeight <= 32768 else { throw CompressorError.invalid("源视频的像素宽高比或显示尺寸无效。") }
        guard !(s.encoder == .hardware && ![VideoCodec.h264, .hevc].contains(s.codec)) else { throw CompressorError.invalid("当前仅支持 H.264 / HEVC 硬件编码。") }
        guard s.crf.isFinite, (0...s.codec.maximumCRF).contains(s.crf), (1...100).contains(s.vtQuality), (100...200000).contains(s.videoKbps),
              (32...512).contains(s.audioKbps), ["fast", "medium", "slow"].contains(s.preset) else { throw CompressorError.invalid("质量、码率或速度设置超出范围。") }
        guard s.trimStart.isFinite, s.trimEnd.isFinite, s.trimStart >= 0, s.trimStart < source.duration,
              s.trimEnd == 0 || (s.trimEnd > s.trimStart && s.trimEnd <= source.duration) else { throw CompressorError.invalid("剪切出点必须晚于入点且不超过源视频时长；0 表示结尾。") }
        if let segments = options.qualitySegments, !segments.isEmpty {
            try QualitySegment.validate(segments, sourceDuration: source.duration, settings: s)
        }
        guard s.scale.isFinite, (0.05...1).contains(s.scale), s.fpsScale.isFinite, (0.05...1).contains(s.fpsScale),
              s.maxFPS.isFinite, (1...240).contains(s.maxFPS), (2...32768).contains(s.longEdge),
              (2...32768).contains(s.threshold) else { throw CompressorError.invalid("缩放比例须为 5%–100%，帧率上限须为 1–240。") }
        let crops = [s.cropLeft, s.cropRight, s.cropTop, s.cropBottom]
        guard crops.allSatisfy({ $0 >= 0 && $0 <= 32768 && $0 % 2 == 0 }) else { throw CompressorError.invalid("裁剪边距须为非负偶数。") }
        let normalizedWidth = max(2, source.displayWidth / 2 * 2)
        let normalizedHeight = max(2, source.displayHeight / 2 * 2)
        var w = normalizedWidth - s.cropLeft - s.cropRight
        var h = normalizedHeight - s.cropTop - s.cropBottom
        guard w >= 2, h >= 2 else { throw CompressorError.invalid("裁剪后画面必须至少为 2 × 2。") }
        try validateCustomFilter(s.videoFilter)
        try validateCustomFilter(s.audioFilter)
        if s.audioMode == .copy && !s.audioFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            throw CompressorError.invalid("应用音频滤镜时请将音轨模式改为 AAC。")
        }
        let selectedAudio = try (s.audioMode == .remove ? [] : options.audioIndices(count: source.audio.count).map { source.audio[$0] })
        if options.filters.editsAudio {
            guard !selectedAudio.isEmpty else { throw CompressorError.invalid("源文件没有所选音轨，无法应用音频滤镜。") }
            for track in selectedAudio {
                // The filters precede output resampling, so validate against the source rate.
                let rate = options.audioSampleRate == 0 ? track.sampleRate : min(track.sampleRate, options.audioSampleRate)
                guard rate > 0, max(options.filters.highpassHz, options.filters.lowpassHz) < rate / 2 else {
                    throw CompressorError.invalid("高低通截止频率须低于每条所选音轨源／输出采样率的一半；请降低频率或重新选择音轨。")
                }
            }
        }
        if s.audioMode == .copy && s.container == .mp4 && selectedAudio.contains(where: { !["aac", "alac", "mp3", "ac3", "eac3"].contains($0.codec) }) {
            throw CompressorError.invalid("原音轨与 MP4 的兼容性未验证，请选择 MKV 或 AAC。")
        }
        var filters: [String] = []
        if source.isHDR && options.hdrMode == .sdr {
            // Work in linear floating-point light; re-tagging PQ as bt709 is not tone mapping.
            filters += ["zscale=t=linear:npl=\(decimal(options.sdrWhiteNits))", "format=gbrpf32le", "zscale=p=bt709",
                        "tonemap=tonemap=\(options.toneMap.rawValue.lowercased()):desat=2",
                        "zscale=t=bt709:m=bt709:r=tv:dither=error_diffusion", "format=\(depth == 10 ? "yuv420p10le" : "yuv420p")",
                        "sidedata=mode=delete:type=MASTERING_DISPLAY_METADATA", "sidedata=mode=delete:type=CONTENT_LIGHT_LEVEL"]
        }
        if source.hdrMetadata?.hasDynamicMetadata == true {
            filters += ["sidedata=mode=delete:type=DOVI_RPU_BUFFER", "sidedata=mode=delete:type=DOVI_METADATA", "sidedata=mode=delete:type=DYNAMIC_HDR_PLUS"]
        }
        if s.deinterlace { filters.append("bwdif=mode=send_frame:parity=auto:deint=interlaced") }
        // FFmpeg autorotates before this chain. Normalize SAR in that display orientation.
        if source.sar != 1 || source.displayWidth != normalizedWidth || source.displayHeight != normalizedHeight {
            filters += ["scale=\(normalizedWidth):\(normalizedHeight):flags=\(s.scaling.flag)", "setsar=1"]
        }
        if crops.contains(where: { $0 > 0 }) { filters.append("crop=\(w):\(h):\(s.cropLeft):\(s.cropTop)") }
        switch s.rotation {
        case .none: break
        case .clockwise: filters.append("transpose=1"); swap(&w, &h)
        case .counterclockwise: filters.append("transpose=2"); swap(&w, &h)
        case .half: filters += ["hflip", "vflip"]
        }
        let factor: Double
        switch s.sizeRule {
        case .keep: factor = 1
        case .ratio: factor = s.scale
        case .limit: factor = min(1, Double(s.longEdge) / Double(max(w, h)))
        case .conditional: factor = max(w, h) > s.threshold ? s.scale : 1
        }
        let ow = max(2, Int(Double(w) * factor) / 2 * 2)
        let oh = max(2, Int(Double(h) * factor) / 2 * 2)
        if ow != w || oh != h { filters += ["scale=\(ow):\(oh):flags=\(s.scaling.flag)", "setsar=1"] }
        if s.denoise { filters.append("hqdn3d=1.5:1.5:6:6") }
        if options.filters.sharpen > 0 && (ow < 6 || oh < 6) {
            throw CompressorError.invalid("内置锐化需要输出宽高至少 6 像素。")
        }
        filters += options.filters.videoFilters
        let fps: Double
        switch s.fpsRule { case .keep: fps = source.fps; case .ratio: fps = source.fps * s.fpsScale; case .limit: fps = min(source.fps, s.maxFPS) }
        // Do not force CFR when a ceiling or conditional rule does not change the source.
        if fps < source.fps - 0.001 { filters.append("fps=\(decimal(fps))") }
        if !s.videoFilter.trimmingCharacters(in: .whitespaces).isEmpty { filters.append(s.videoFilter) }
        var warnings = [!subtitleIndices.isEmpty ? "复制 \(subtitleIndices.count) 条字幕到 MKV。" : "不包含字幕。"]
        if !subtitleIndices.isEmpty && (s.trimStart > 0 || (s.trimEnd > 0 && s.trimEnd < source.duration)) {
            warnings.append("剪切时 SRT / ASS / SSA 字幕单独裁切并从零计时，保留跨入点字幕、截短跨出点字幕；片段内无内容的文本轨省略并在完成后说明。")
            if subtitleIndices.contains(where: { !SubtitleTimeline.supported.contains(SubtitleTimeline.codec(source, $0)) }) {
                warnings.append("其他字幕（含位图字幕）仍按数据包复制，剪切边界可能缺字或延长，请检查成片。")
            }
            if subtitleIndices.contains(where: { ["ass", "ssa"].contains(SubtitleTimeline.codec(source, $0)) }) {
                warnings.append("ASS 样式和字体引用保留；跨入点的动画、卡拉 OK 等行内相对时间效果未重算，需检查边界外观。")
            }
        }
        let fontCount = source.attachments?.filter(\.isFont).count ?? 0
        warnings.append(options.copyFonts ? "保留 \(fontCount) 个已识别字体附件；其他附件不复制。附件大小未单独计入粗略估算。" : "不复制附件；ASS/SSA 字幕字体外观可能变化。")
        if let index = options.defaultAudioIndex { warnings.append(index == -1 ? "清除所有输出音轨的默认标记。" : "源音轨 \(index + 1) 设为默认。") }
        if let index = options.defaultSubtitleIndex { warnings.append(index == -1 ? "清除所有输出字幕的默认标记（强制标记不变）。" : "源字幕 \(index + 1) 设为默认（强制标记不变）。") }
        if source.sar != 1 { warnings.append("非方形像素按显示比例重采样为 SAR 1:1；裁剪边距基于归一化后的显示像素，尺寸对齐偶数。") }
        if preservingHDR { warnings.append("保留 \(source.dynamicRangeLabel) 色彩标记与已检出的静态元数据；不会生成源文件没有的亮度信息。") }
        if source.hdrMetadata?.hasDynamicMetadata == true { warnings.append("已允许舍弃动态 HDR 元数据，输出不再是 Dolby Vision / HDR10+。") }
        if depth == 10 && s.codec == .h264 { warnings.append("H.264 High 10 的系统播放兼容性有限，通常建议 HEVC 10-bit。") }
        if source.bitDepth > depth && !(source.isHDR && options.hdrMode == .sdr) { warnings.append("输出位深低于源文件，可能增加色带。") }
        if abs(source.nominalFPS - source.fps) > 0.1 { warnings.append("源文件可能为可变帧率；降低帧率会输出恒定帧率。") }
        if s.trimStart > 0 && s.audioMode == .copy { warnings.append("复制音频时剪切精度受音频包边界限制；精确剪切建议 AAC。") }
        if !s.videoFilter.isEmpty { warnings.append("自定义滤镜可能改变尺寸/帧率；以下计划值以滤镜前为准，完成后显示实测值。") }
        if options.filters.editsDetail { warnings.append("内置细节滤镜在缩放／降噪后执行；锐化可能增加体积，去色带可能抹去细节，请用试编码对比。") }
        if options.encoding.speedOverride >= 0 { warnings.append("数值速度已覆盖快速／均衡／精细；数值越小通常越慢。") }
        if let segments = options.qualitySegments, !segments.isEmpty {
            warnings.append("已配置 \(segments.count) 个分段质量覆盖：各段视频独立编码后无损拼接，音频与字幕全程连续封装以避免接缝问题。")
        }
        let duration = (s.trimEnd == 0 ? source.duration : s.trimEnd) - s.trimStart
        let audioRate = s.audioMode == .remove ? 0 : s.audioMode == .aac ? Double(s.audioKbps * 1000 * selectedAudio.count) : selectedAudio.reduce(0) { $0 + max($1.bitRate, 128000) }
        let codecFactor = s.codec == .h264 ? 0.09 : s.codec == .hevc || s.codec == .vp9 ? 0.055 : 0.04
        let effectiveCRF = s.encoder == .hardware ? (28.0 - Double(s.vtQuality - 50) * 0.2) : s.crf
        let bits = s.usesBitrate ? Double(s.videoKbps * 1000) : Double(ow * oh) * fps * codecFactor * pow(2, (24 - effectiveCRF) / 6)
        let center = (bits + audioRate) * duration / 8 * 1.02
        let low = s.usesBitrate ? 0.8 : 0.45
        let high = s.usesBitrate ? 1.2 : 2.0
        return ResolvedPlan(width: ow, height: oh, fps: fps, duration: duration, start: s.trimStart, filters: filters,
                            warnings: warnings, expectedBytes: Int64(center * low)...Int64(center * high), customGeometry: !s.videoFilter.isEmpty, bitDepth: depth, dynamicRange: preservingHDR ? source.dynamicRangeLabel : "SDR")
    }

    public static func arguments(source: MediaInfo, settings s: TranscodeSettings, output: URL,
                                 sampleStart: Double? = nil, sampleDuration: Double? = nil,
                                 preparedSubtitles: PreparedSubtitles = PreparedSubtitles(),
                                 useHardwareDecoding: Bool = false) throws -> [String] {
        let plan = try resolve(source, s)
        guard source.url.standardizedFileURL != output.standardizedFileURL else { throw CompressorError.invalid("不能覆盖原文件。") }
        var args = ["-hide_banner", "-nostdin", "-loglevel", "warning", "-n"]
        if sampleDuration != nil { args += ["-threads", "2", "-filter_threads", "2"] }
        if useHardwareDecoding { args += ["-hwaccel", "videotoolbox"] }
        args += ["-ss", decimal(sampleStart ?? plan.start), "-i", source.url.path]
        let preparedIndices = preparedSubtitles.inputs.keys.sorted()
        for index in preparedIndices {
            if let url = preparedSubtitles.inputs[index] {
                args += ["-itsoffset", decimal(preparedSubtitles.inputOffsets[index] ?? 0), "-i", url.path]
            }
        }
        args += ["-t", decimal(sampleDuration ?? plan.duration), "-map", "0:V:0"]
        let options = s.options
        if s.audioMode != .remove {
            for index in try options.audioIndices(count: source.audio.count) { args += ["-map", "0:a:\(index)"] }
        }
        let subtitles = try options.subtitleIndices(count: source.subtitleCount).filter { !preparedSubtitles.omitted.contains($0) }
        for index in subtitles {
            if let input = preparedIndices.firstIndex(of: index) { args += ["-map", "\(input + 1):s:0"] }
            else { args += ["-map", "0:s:\(index)"] }
        }
        if !subtitles.isEmpty { args += ["-c:s", "copy"] }
        let fonts = options.copyFonts ? (source.attachments ?? []).enumerated().filter { $0.element.isFont } : []
        for font in fonts { args += ["-map", "0:t:\(font.offset)"] }
        if !fonts.isEmpty { args += ["-c:t", "copy"] }
        args += ["-map_metadata", options.copyMetadata ? "0" : "-1", "-map_chapters", options.copyChapters ? "0" : "-1", "-c:v", s.encoderName]
        if !options.copyMetadata { args += ["-map_metadata:s", "-1"] }
        if options.copyMetadata && !preparedSubtitles.inputs.isEmpty {
            // Any explicit stream metadata map disables FFmpeg's automatic stream
            // metadata copying, so map every retained stream back to its source.
            args += ["-map_metadata:s:v:0", "0:s:V:0"]
            if s.audioMode != .remove {
                for (outputIndex, sourceIndex) in try options.audioIndices(count: source.audio.count).enumerated() {
                    args += ["-map_metadata:s:a:\(outputIndex)", "0:s:a:\(sourceIndex)"]
                }
            }
            for (outputIndex, sourceIndex) in subtitles.enumerated() {
                args += ["-map_metadata:s:s:\(outputIndex)", "0:s:s:\(sourceIndex)"]
            }
        }
        for (outputIndex, sourceIndex) in subtitles.enumerated() where preparedSubtitles.inputs[sourceIndex] != nil {
            if let tracks = source.subtitles, tracks.indices.contains(sourceIndex) {
                let track = tracks[sourceIndex]
                var flags = track.dispositions ?? ([track.isDefault ? "default" : nil, track.isForced ? "forced" : nil].compactMap { $0 })
                if let requested = options.defaultSubtitleIndex {
                    flags.removeAll { $0 == "default" }
                    if requested == sourceIndex { flags.append("default") }
                }
                args += ["-disposition:s:\(outputIndex)", flags.isEmpty ? "0" : flags.joined(separator: "+")]
            }
        }
        for (outputIndex, font) in fonts.enumerated() {
            args += ["-metadata:s:t:\(outputIndex)", "filename=\(font.element.filename ?? "font-\(outputIndex + 1).\(font.element.codec == "otf" ? "otf" : "ttf")")",
                     "-metadata:s:t:\(outputIndex)", "mimetype=\(font.element.outputMIME)"]
        }
        let audio = try (s.audioMode == .remove ? [] : options.audioIndices(count: source.audio.count))
        for (kind, selected, requested) in [("a", audio, options.defaultAudioIndex), ("s", subtitles, options.defaultSubtitleIndex)] {
            if let requested {
                for (outputIndex, sourceIndex) in selected.enumerated() {
                    if kind == "s", preparedSubtitles.inputs[sourceIndex] != nil,
                       let tracks = source.subtitles, tracks.indices.contains(sourceIndex) { continue }
                    args += ["-disposition:\(kind):\(outputIndex)", requested == sourceIndex ? "+default" : "-default"]
                }
            }
        }
        for (kind, selected, edits) in [("a", audio, options.audioMetadata), ("s", subtitles, options.subtitleMetadata)] {
            for (outputIndex, sourceIndex) in selected.enumerated() {
                guard let edit = edits?[sourceIndex] else { continue }
                if !edit.normalizedLanguage.isEmpty { args += ["-metadata:s:\(kind):\(outputIndex)", "language=\(edit.normalizedLanguage)"] }
                if edit.clearTitle || !edit.title.isEmpty {
                    args += ["-metadata:s:\(kind):\(outputIndex)", "title=\(edit.clearTitle ? "" : edit.title)"]
                }
            }
        }
        if s.usesBitrate { args += ["-b:v", "\(s.videoKbps)k"] }
        else if s.encoder == .hardware { args += ["-q:v", String(s.vtQuality)] }
        else { args += ["-crf", decimal(s.crf)] }
        if s.encoder == .hardware { args += options.encoding.hardwareStrategy.arguments }
        if s.encoder == .software {
            if s.codec == .vp9 {
                let speed = options.encoding.speedOverride >= 0 ? String(options.encoding.speedOverride) : s.preset == "fast" ? "4" : s.preset == "slow" ? "1" : "2"
                args += ["-deadline", "good", "-cpu-used", speed, "-row-mt", "1"]
                if !s.usesBitrate { args += ["-b:v", "0"] }
            } else {
                let speed = options.encoding.speedOverride >= 0 ? String(options.encoding.speedOverride) : s.preset == "fast" ? "8" : s.preset == "slow" ? "4" : "6"
                args += ["-preset", s.codec == .av1 ? speed : s.preset]
            }
            if options.tune != .none { args += ["-tune", options.tune.argument] }
            if options.encoding.bFrames >= 0 { args += ["-bf:v", String(options.encoding.bFrames)] }
            if options.encoding.referenceFrames > 0 { args += ["-refs:v", String(options.encoding.referenceFrames)] }
            if s.codec == .hevc {
                // Full encodes use x265's hardware-aware default worker pool.
                // Sample encodes keep a separate, bounded CPU budget.
                var params = ["log-level=error"]
                if sampleDuration != nil { params += ["pools=2", "frame-threads=2"] }
                if source.isHDR && options.hdrMode == .preserve {
                    params += ["colorprim=bt2020", "transfer=\(source.colorTransfer)", "colormatrix=\(source.colorSpace)"]
                    if source.colorTransfer == "smpte2084" { params += ["hdr10=1", "hdr10-opt=1"] }
                    if let mastering = source.hdrMetadata?.masteringDisplay { params.append("master-display=\(mastering)") }
                    if let cll = source.hdrMetadata?.maxCLL, let fall = source.hdrMetadata?.maxFALL { params.append("max-cll=\(cll),\(fall)") }
                }
                args += ["-x265-params", params.joined(separator: ":")]
                if source.hdrMetadata?.hasDolbyVision == true { args += ["-dolbyvision", "0"] }
            }
            if s.codec == .av1 && source.isHDR && options.hdrMode == .preserve {
                var params = ["color-primaries=9", "transfer-characteristics=\(source.colorTransfer == "smpte2084" ? 16 : 18)",
                              "matrix-coefficients=\(source.colorSpace == "bt2020c" ? 10 : 9)", "color-range=\(source.colorRange == "pc" ? 1 : 0)"]
                if let mastering = source.hdrMetadata?.av1MasteringDisplay { params.append("mastering-display=\(mastering)") }
                if let cll = source.hdrMetadata?.maxCLL, let fall = source.hdrMetadata?.maxFALL { params.append("content-light=\(cll),\(fall)") }
                args += ["-svtav1-params", params.joined(separator: ":")]
                if source.hdrMetadata?.hasDolbyVision == true { args += ["-dolbyvision", "0"] }
            }
        }
        let pixelFormat = plan.bitDepth == 10 ? (s.encoder == .hardware ? "p010le" : "yuv420p10le") : "yuv420p"
        args += ["-pix_fmt", pixelFormat]
        if s.codec == .hevc { args += ["-profile:v", plan.bitDepth == 10 ? "main10" : "main"] }
        if s.codec == .h264 { args += ["-profile:v", plan.bitDepth == 10 ? "high10" : "high"] }
        if options.keyframeSeconds > 0 { args += ["-g", String(max(1, Int((plan.fps * options.keyframeSeconds).rounded())))] }
        if options.maxVideoKbps > 0 {
            args += ["-maxrate:v", "\(options.maxVideoKbps)k", "-bufsize:v", "\(Int((Double(options.maxVideoKbps) * options.encoding.bufferSeconds).rounded()))k"]
        }
        let toSDR = source.isHDR && options.hdrMode == .sdr
        for (key, value) in [("-color_primaries", toSDR ? "bt709" : source.colorPrimaries),
                             ("-color_trc", toSDR ? "bt709" : source.colorTransfer),
                             ("-colorspace", toSDR ? "bt709" : source.colorSpace),
                             ("-color_range", toSDR ? "tv" : (source.colorRange ?? "unknown"))] {
            if value != "unknown" && value != "unspecified" { args += [key, value] }
        }
        if s.codec == .hevc && s.container == .mp4 { args += ["-tag:v", "hvc1"] }
        if !plan.filters.isEmpty { args += ["-vf", plan.filters.joined(separator: ",")] }
        args += ["-fps_mode", "vfr"]
        if s.audioMode == .copy { args += ["-c:a", "copy"] }
        if s.audioMode == .aac {
            args += ["-c:a", "aac", "-b:a", "\(s.audioKbps)k"]
            var audioFilters: [String] = []
            if options.audioGainDB != 0 { audioFilters.append("volume=\(decimal(options.audioGainDB))dB") }
            audioFilters += options.filters.audioFilters
            if !s.audioFilter.isEmpty { audioFilters.append(s.audioFilter) }
            if !audioFilters.isEmpty { args += ["-af", audioFilters.joined(separator: ",")] }
            if let channels = options.audioChannels.count { args += ["-ac", String(channels)] }
            if options.audioSampleRate != 0 { args += ["-ar", String(options.audioSampleRate)] }
        }
        if s.audioMode == .remove { args += ["-an"] }
        if s.container == .mp4 {
            var flags: [String] = []
            if options.fastStart { flags.append("faststart") }
            if options.copyMetadata { flags.append("use_metadata_tags") }
            if !flags.isEmpty { args += ["-movflags", "+" + flags.joined(separator: "+")] }
        }
        args += ["-progress", "pipe:1", "-stats_period", "0.25", "-nostats", output.path]
        return args
    }

    public static func outputBitDepth(_ source: MediaInfo, _ settings: TranscodeSettings) -> Int {
        switch settings.options.bitDepth {
        case .eight: return 8
        case .ten: return 10
        case .auto: return settings.options.hdrMode == .sdr && source.isHDR ? 8 : source.bitDepth >= 10 || source.isHDR ? 10 : 8
        }
    }

    private static let disallowedCustomFilters: Set<String> = [
        "movie", "amovie", "sendcmd", "asendcmd", "zmq", "azmq", "vapoursynth"
    ]
    private static let disallowedFilterOptionKeys: Set<String> = [
        "textfile", "filename", "commands", "c_file"
    ]

    public static func validateCustomFilter(_ filter: String) throws {
        guard !filter.contains("\n"), !filter.contains("\r"), !filter.contains("\0"),
              !filter.contains(";"), !filter.contains("["), !filter.contains("]") else {
            throw CompressorError.invalid("高级滤镜支持以逗号连接的单输入线性滤镜，不支持分号、换行或流标签。")
        }
        let trimmed = filter.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        for segment in trimmed.split(separator: ",") {
            let item = segment.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { continue }
            let rawName = item.prefix(while: { $0 != "=" }).trimmingCharacters(in: .whitespaces).lowercased()
            let baseName = String(rawName.prefix(while: { $0 != "@" }))
            guard !disallowedCustomFilters.contains(baseName) else {
                throw CompressorError.invalid("出于安全考虑，高级滤镜不支持外部输入或指令控制滤镜（\(baseName)）。")
            }
            if let eq = item.firstIndex(of: "=") {
                let args = item[item.index(after: eq)...]
                for pair in args.split(separator: ":") {
                    let key = pair.prefix(while: { $0 != "=" }).trimmingCharacters(in: .whitespaces).lowercased()
                    guard !disallowedFilterOptionKeys.contains(key) else {
                        throw CompressorError.invalid("出于安全考虑，高级滤镜不支持从本地文件读取内容的参数（\(key)）。")
                    }
                }
            }
        }
    }

    public static func concatManifest(segments: [(url: URL, duration: Double)]) -> String {
        var lines = ["ffconcat version 1.0"]
        for segment in segments {
            let escaped = segment.url.path.replacingOccurrences(of: "'", with: "'\\''")
            lines.append("file '\(escaped)'")
            lines.append("duration \(decimal(segment.duration))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Encodes a single video-only segment with identical codec/color/timescale parameters so concat demuxer can join segments losslessly.
    public static func segmentVideoArguments(source: MediaInfo, settings s: TranscodeSettings,
                                             start: Double, duration: Double, output: URL,
                                             useHardwareDecoding: Bool = false) throws -> [String] {
        var single = s
        single.options.qualitySegments = nil
        let plan = try resolve(source, single)
        let options = single.options
        var args = ["-hide_banner", "-nostdin", "-loglevel", "warning", "-n"]
        if useHardwareDecoding { args += ["-hwaccel", "videotoolbox"] }
        args += ["-ss", decimal(start), "-i", source.url.path, "-t", decimal(duration),
                 "-map", "0:V:0", "-an", "-sn", "-dn", "-map_metadata", "-1", "-map_chapters", "-1",
                 "-c:v", single.encoderName]
        if single.usesBitrate { args += ["-b:v", "\(single.videoKbps)k"] }
        else if single.encoder == .hardware { args += ["-q:v", String(single.vtQuality)] }
        else { args += ["-crf", decimal(single.crf)] }
        if single.encoder == .hardware { args += options.encoding.hardwareStrategy.arguments }
        if single.encoder == .software {
            if single.codec == .vp9 {
                let speed = options.encoding.speedOverride >= 0 ? String(options.encoding.speedOverride) : single.preset == "fast" ? "4" : single.preset == "slow" ? "1" : "2"
                args += ["-deadline", "good", "-cpu-used", speed, "-row-mt", "1"]
                if !single.usesBitrate { args += ["-b:v", "0"] }
            } else {
                let speed = options.encoding.speedOverride >= 0 ? String(options.encoding.speedOverride) : single.preset == "fast" ? "8" : single.preset == "slow" ? "4" : "6"
                args += ["-preset", single.codec == .av1 ? speed : single.preset]
            }
            if options.tune != .none { args += ["-tune", options.tune.argument] }
            if options.encoding.bFrames >= 0 { args += ["-bf:v", String(options.encoding.bFrames)] }
            if options.encoding.referenceFrames > 0 { args += ["-refs:v", String(options.encoding.referenceFrames)] }
            if single.codec == .hevc {
                var params = ["log-level=error"]
                if source.isHDR && options.hdrMode == .preserve {
                    params += ["colorprim=bt2020", "transfer=\(source.colorTransfer)", "colormatrix=\(source.colorSpace)"]
                    if source.colorTransfer == "smpte2084" { params += ["hdr10=1", "hdr10-opt=1"] }
                    if let mastering = source.hdrMetadata?.masteringDisplay { params.append("master-display=\(mastering)") }
                    if let cll = source.hdrMetadata?.maxCLL, let fall = source.hdrMetadata?.maxFALL { params.append("max-cll=\(cll),\(fall)") }
                }
                args += ["-x265-params", params.joined(separator: ":")]
                if source.hdrMetadata?.hasDolbyVision == true { args += ["-dolbyvision", "0"] }
            }
            if single.codec == .av1 && source.isHDR && options.hdrMode == .preserve {
                var params = ["color-primaries=9", "transfer-characteristics=\(source.colorTransfer == "smpte2084" ? 16 : 18)",
                              "matrix-coefficients=\(source.colorSpace == "bt2020c" ? 10 : 9)", "color-range=\(source.colorRange == "pc" ? 1 : 0)"]
                if let mastering = source.hdrMetadata?.av1MasteringDisplay { params.append("mastering-display=\(mastering)") }
                if let cll = source.hdrMetadata?.maxCLL, let fall = source.hdrMetadata?.maxFALL { params.append("content-light=\(cll),\(fall)") }
                args += ["-svtav1-params", params.joined(separator: ":")]
                if source.hdrMetadata?.hasDolbyVision == true { args += ["-dolbyvision", "0"] }
            }
        }
        let pixelFormat = plan.bitDepth == 10 ? (single.encoder == .hardware ? "p010le" : "yuv420p10le") : "yuv420p"
        args += ["-pix_fmt", pixelFormat]
        if single.codec == .hevc { args += ["-profile:v", plan.bitDepth == 10 ? "main10" : "main"] }
        if single.codec == .h264 { args += ["-profile:v", plan.bitDepth == 10 ? "high10" : "high"] }
        if options.keyframeSeconds > 0 { args += ["-g", String(max(1, Int((plan.fps * options.keyframeSeconds).rounded())))] }
        if options.maxVideoKbps > 0 {
            args += ["-maxrate:v", "\(options.maxVideoKbps)k", "-bufsize:v", "\(Int((Double(options.maxVideoKbps) * options.encoding.bufferSeconds).rounded()))k"]
        }
        let toSDR = source.isHDR && options.hdrMode == .sdr
        for (key, value) in [("-color_primaries", toSDR ? "bt709" : source.colorPrimaries),
                             ("-color_trc", toSDR ? "bt709" : source.colorTransfer),
                             ("-colorspace", toSDR ? "bt709" : source.colorSpace),
                             ("-color_range", toSDR ? "tv" : (source.colorRange ?? "unknown"))] {
            if value != "unknown" && value != "unspecified" { args += [key, value] }
        }
        if single.codec == .hevc && single.container == .mp4 { args += ["-tag:v", "hvc1"] }
        if single.container == .mp4 { args += ["-video_track_timescale", "90000"] }
        if !plan.filters.isEmpty { args += ["-vf", plan.filters.joined(separator: ",")] }
        args += ["-fps_mode", "vfr", "-progress", "pipe:1", "-stats_period", "0.25", "-nostats", output.path]
        return args
    }

    /// Losslessly concatenates encoded video segments while muxing one continuous pass of audio, subtitles, chapters and font attachments.
    public static func concatMuxArguments(concatList: URL, source: MediaInfo, settings s: TranscodeSettings,
                                          output: URL, preparedSubtitles: PreparedSubtitles = PreparedSubtitles()) throws -> [String] {
        let plan = try resolve(source, s)
        guard source.url.standardizedFileURL != output.standardizedFileURL else { throw CompressorError.invalid("不能覆盖原文件。") }
        let options = s.options
        var args = ["-hide_banner", "-nostdin", "-loglevel", "warning", "-n",
                    "-f", "concat", "-safe", "0", "-i", concatList.path,
                    "-ss", decimal(plan.start), "-i", source.url.path]
        let preparedIndices = preparedSubtitles.inputs.keys.sorted()
        for index in preparedIndices {
            if let url = preparedSubtitles.inputs[index] {
                args += ["-itsoffset", decimal(preparedSubtitles.inputOffsets[index] ?? 0), "-i", url.path]
            }
        }
        args += ["-t", decimal(plan.duration), "-map", "0:v:0"]
        let audio = try (s.audioMode == .remove ? [] : options.audioIndices(count: source.audio.count))
        for index in audio { args += ["-map", "1:a:\(index)"] }
        let subtitles = try options.subtitleIndices(count: source.subtitleCount).filter { !preparedSubtitles.omitted.contains($0) }
        for index in subtitles {
            if let input = preparedIndices.firstIndex(of: index) { args += ["-map", "\(input + 2):s:0"] }
            else { args += ["-map", "1:s:\(index)"] }
        }
        if !subtitles.isEmpty { args += ["-c:s", "copy"] }
        let fonts = options.copyFonts ? (source.attachments ?? []).enumerated().filter { $0.element.isFont } : []
        for font in fonts { args += ["-map", "1:t:\(font.offset)"] }
        if !fonts.isEmpty { args += ["-c:t", "copy"] }
        args += ["-map_metadata", options.copyMetadata ? "1" : "-1", "-map_chapters", options.copyChapters ? "1" : "-1",
                 "-c:v", "copy"]
        if s.codec == .hevc && s.container == .mp4 { args += ["-tag:v", "hvc1"] }
        if !options.copyMetadata { args += ["-map_metadata:s", "-1"] }
        if options.copyMetadata && !preparedSubtitles.inputs.isEmpty {
            args += ["-map_metadata:s:v:0", "1:s:V:0"]
            for (outputIndex, sourceIndex) in audio.enumerated() {
                args += ["-map_metadata:s:a:\(outputIndex)", "1:s:a:\(sourceIndex)"]
            }
            for (outputIndex, sourceIndex) in subtitles.enumerated() {
                args += ["-map_metadata:s:s:\(outputIndex)", "1:s:s:\(sourceIndex)"]
            }
        }
        for (outputIndex, sourceIndex) in subtitles.enumerated() where preparedSubtitles.inputs[sourceIndex] != nil {
            if let tracks = source.subtitles, tracks.indices.contains(sourceIndex) {
                let track = tracks[sourceIndex]
                var flags = track.dispositions ?? ([track.isDefault ? "default" : nil, track.isForced ? "forced" : nil].compactMap { $0 })
                if let requested = options.defaultSubtitleIndex {
                    flags.removeAll { $0 == "default" }
                    if requested == sourceIndex { flags.append("default") }
                }
                args += ["-disposition:s:\(outputIndex)", flags.isEmpty ? "0" : flags.joined(separator: "+")]
            }
        }
        for (outputIndex, font) in fonts.enumerated() {
            args += ["-metadata:s:t:\(outputIndex)", "filename=\(font.element.filename ?? "font-\(outputIndex + 1).\(font.element.codec == "otf" ? "otf" : "ttf")")",
                     "-metadata:s:t:\(outputIndex)", "mimetype=\(font.element.outputMIME)"]
        }
        for (kind, selected, requested) in [("a", audio, options.defaultAudioIndex), ("s", subtitles, options.defaultSubtitleIndex)] {
            if let requested {
                for (outputIndex, sourceIndex) in selected.enumerated() {
                    if kind == "s", preparedSubtitles.inputs[sourceIndex] != nil,
                       let tracks = source.subtitles, tracks.indices.contains(sourceIndex) { continue }
                    args += ["-disposition:\(kind):\(outputIndex)", requested == sourceIndex ? "+default" : "-default"]
                }
            }
        }
        for (kind, selected, edits) in [("a", audio, options.audioMetadata), ("s", subtitles, options.subtitleMetadata)] {
            for (outputIndex, sourceIndex) in selected.enumerated() {
                guard let edit = edits?[sourceIndex] else { continue }
                if !edit.normalizedLanguage.isEmpty { args += ["-metadata:s:\(kind):\(outputIndex)", "language=\(edit.normalizedLanguage)"] }
                if edit.clearTitle || !edit.title.isEmpty {
                    args += ["-metadata:s:\(kind):\(outputIndex)", "title=\(edit.clearTitle ? "" : edit.title)"]
                }
            }
        }
        if s.audioMode == .copy { args += ["-c:a", "copy"] }
        if s.audioMode == .aac {
            args += ["-c:a", "aac", "-b:a", "\(s.audioKbps)k"]
            var audioFilters: [String] = []
            if options.audioGainDB != 0 { audioFilters.append("volume=\(decimal(options.audioGainDB))dB") }
            audioFilters += options.filters.audioFilters
            if !s.audioFilter.isEmpty { audioFilters.append(s.audioFilter) }
            if !audioFilters.isEmpty { args += ["-af", audioFilters.joined(separator: ",")] }
            if let channels = options.audioChannels.count { args += ["-ac", String(channels)] }
            if options.audioSampleRate != 0 { args += ["-ar", String(options.audioSampleRate)] }
        }
        if s.audioMode == .remove { args += ["-an"] }
        if s.container == .mp4 {
            var flags: [String] = []
            if options.fastStart { flags.append("faststart") }
            if options.copyMetadata { flags.append("use_metadata_tags") }
            if !flags.isEmpty { args += ["-movflags", "+" + flags.joined(separator: "+")] }
        }
        args += ["-progress", "pipe:1", "-stats_period", "0.25", "-nostats", output.path]
        return args
    }

    public static func decimal(_ d: Double) -> String { String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), d) }
}
