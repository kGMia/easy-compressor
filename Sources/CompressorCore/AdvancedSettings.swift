import Foundation

public enum BitDepth: String, Codable, CaseIterable, Sendable { case auto = "跟随源文件", eight = "8-bit", ten = "10-bit" }
public enum HDRMode: String, Codable, CaseIterable, Sendable { case preserve = "保留动态范围", sdr = "转换为 SDR" }
public enum ToneMap: String, Codable, CaseIterable, Sendable { case hable = "Hable", mobius = "Mobius", reinhard = "Reinhard" }
public enum EncoderTune: String, Codable, CaseIterable, Sendable { case none = "默认", film = "电影", animation = "动画", grain = "保留颗粒", zerolatency = "低延迟"
    public var argument: String { switch self { case .none: ""; case .film: "film"; case .animation: "animation"; case .grain: "grain"; case .zerolatency: "zerolatency" } }
}
public enum AudioTracks: String, Codable, CaseIterable, Sendable { case all = "全部音轨", first = "仅第一音轨", selected = "指定音轨" }
public enum AudioChannels: String, Codable, CaseIterable, Sendable { case source = "保持声道", stereo = "立体声", mono = "单声道"
    public var count: Int? { self == .stereo ? 2 : self == .mono ? 1 : nil }
}
public enum SubtitleMode: String, Codable, CaseIterable, Sendable { case drop = "不包含字幕", copy = "复制字幕（MKV）", selected = "指定字幕（MKV）" }

public struct TrackMetadataEdit: Codable, Sendable, Equatable {
    public var language = ""
    public var title = ""
    public var clearTitle = false
    public init() {}
    public var isEmpty: Bool { language.isEmpty && title.isEmpty && !clearTitle }
    public var normalizedLanguage: String { language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    public func validate() throws {
        let language = normalizedLanguage
        guard language.isEmpty || (language.utf8.count == 3 && language.utf8.allSatisfy({ (97...122).contains($0) })) else {
            throw CompressorError.invalid("语言标记请使用三位英文字母，如 zho、eng、jpn；留空表示不覆盖。")
        }
        guard title.count <= 256, !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw CompressorError.invalid("轨道标题最多 256 个字符，不能包含换行或控制字符。")
        }
    }
}

public struct QualitySegment: Codable, Sendable, Identifiable, Equatable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public var crf: Double
    public var vtQuality: Int
    public var videoKbps: Int
    public var label: String

    public init(id: UUID = UUID(), start: Double, end: Double, crf: Double = 30, vtQuality: Int = 65, videoKbps: Int = 2500, label: String = "") {
        self.id = id
        self.start = start
        self.end = end
        self.crf = crf
        self.vtQuality = vtQuality
        self.videoKbps = videoKbps
        self.label = label
    }

    public func applied(to settings: TranscodeSettings) -> TranscodeSettings {
        var copy = settings
        if settings.usesBitrate { copy.videoKbps = videoKbps }
        else if settings.usesCRF { copy.crf = crf }
        else { copy.vtQuality = vtQuality }
        copy.options.qualitySegments = nil
        return copy
    }

    public static let minimumDuration: Double = 0.5
    public static let maximumCount = 20

    public static func availableRange(in settings: TranscodeSettings, sourceDuration: Double,
                                      playhead: Double) -> Range<Double>? {
        let segments = settings.options.qualitySegments ?? []
        let start = max(0, settings.trimStart)
        let end = settings.trimEnd > 0 ? min(sourceDuration, settings.trimEnd) : sourceDuration
        guard segments.count < maximumCount, end - start >= minimumDuration else { return nil }
        let position = min(max(playhead, start), end - minimumDuration)
        var gaps: [Range<Double>] = []
        var cursor = start
        for segment in segments.sorted(by: { $0.start < $1.start }) where segment.end > start && segment.start < end {
            if segment.start - cursor >= minimumDuration { gaps.append(cursor..<segment.start) }
            cursor = max(cursor, segment.end)
        }
        if end - cursor >= minimumDuration { gaps.append(cursor..<end) }
        guard let gap = gaps.first(where: { $0.upperBound - position >= minimumDuration }) ?? gaps.first else { return nil }
        let lower = gap.upperBound - position >= minimumDuration ? max(position, gap.lowerBound) : gap.lowerBound
        let upper = min(gap.upperBound, lower + max(1, min(15, (end - start) * 0.2)))
        return lower..<upper
    }

    public static func validate(_ segments: [QualitySegment], sourceDuration: Double, settings: TranscodeSettings) throws {
        guard segments.count <= maximumCount else {
            throw CompressorError.invalid("分段质量最多支持 \(maximumCount) 个区间，请合并或删除部分分段。")
        }
        let sorted = segments.sorted { $0.start < $1.start }
        var previousEnd: Double = -1
        for (idx, seg) in sorted.enumerated() {
            guard seg.start.isFinite, seg.end.isFinite, seg.start >= 0, seg.end > seg.start else {
                throw CompressorError.invalid("分段 \(idx + 1) 的起止时间无效，结束时间必须晚于开始时间。")
            }
            guard seg.end <= sourceDuration + 0.001 else {
                throw CompressorError.invalid("分段 \(idx + 1) 的结束时间超过源视频总时长。")
            }
            guard seg.end - seg.start >= minimumDuration else {
                throw CompressorError.invalid("分段 \(idx + 1) 时长不足 \(minimumDuration) 秒，请适当拉长分段以保证无缝衔接。")
            }
            if previousEnd >= 0, seg.start < previousEnd - 0.001 {
                throw CompressorError.invalid("分段质量区间存在重叠（第 \(idx) 段与第 \(idx + 1) 段），请调整起止时间。")
            }
            previousEnd = seg.end
            if settings.usesBitrate {
                guard (100...200000).contains(seg.videoKbps) else {
                    throw CompressorError.invalid("分段 \(idx + 1) 的目标码率超出范围（100–200000 kb/s）。")
                }
                if settings.options.maxVideoKbps > 0 && seg.videoKbps > settings.options.maxVideoKbps {
                    throw CompressorError.invalid(L10n.fmt("分段 %lld 的目标码率超过峰值码率。", idx + 1))
                }
            } else if settings.encoder == .hardware {
                guard (1...100).contains(seg.vtQuality) else {
                    throw CompressorError.invalid("分段 \(idx + 1) 的硬件质量超出范围（1–100）。")
                }
            } else {
                guard seg.crf.isFinite, (0...settings.codec.maximumCRF).contains(seg.crf) else {
                    throw CompressorError.invalid("分段 \(idx + 1) 的 CRF 超出当前编码器范围（0–\(Int(settings.codec.maximumCRF))）。")
                }
            }
        }
    }

    public static func resolveChunks(segments: [QualitySegment], planStart: Double, planDuration: Double, baseSettings: TranscodeSettings) -> [ResolvedQualityChunk] {
        let planEnd = planStart + planDuration
        guard planDuration > 0.001 else { return [] }
        let clipped = segments
            .sorted { $0.start < $1.start }
            .compactMap { seg -> (start: Double, end: Double, settings: TranscodeSettings, label: String)? in
                let s = max(planStart, seg.start)
                let e = min(planEnd, seg.end)
                guard e - s >= 0.05 else { return nil }
                return (s, e, seg.applied(to: baseSettings), seg.label)
            }
        var baseClean = baseSettings
        baseClean.options.qualitySegments = nil
        guard !clipped.isEmpty else {
            return [ResolvedQualityChunk(start: planStart, duration: planDuration, settings: baseClean, isOverride: false, label: "")]
        }
        var raw: [ResolvedQualityChunk] = []
        var cursor = planStart
        for item in clipped {
            if item.start - cursor >= 0.05 {
                raw.append(ResolvedQualityChunk(start: cursor, duration: item.start - cursor, settings: baseClean, isOverride: false, label: ""))
            }
            let effectiveStart = raw.isEmpty ? cursor : (item.start - cursor < 0.05 ? cursor : item.start)
            let dur = item.end - effectiveStart
            if dur >= 0.05 {
                raw.append(ResolvedQualityChunk(start: effectiveStart, duration: dur, settings: item.settings, isOverride: true, label: item.label))
                cursor = item.end
            }
        }
        if planEnd - cursor >= 0.05 {
            raw.append(ResolvedQualityChunk(start: cursor, duration: planEnd - cursor, settings: baseClean, isOverride: false, label: ""))
        } else if !raw.isEmpty, planEnd > cursor {
            raw[raw.count - 1].duration += (planEnd - cursor)
        }
        func sameQuality(_ a: TranscodeSettings, _ b: TranscodeSettings) -> Bool {
            if baseSettings.usesBitrate { return a.videoKbps == b.videoKbps }
            if baseSettings.encoder == .hardware { return a.vtQuality == b.vtQuality }
            return abs(a.crf - b.crf) < 0.0001
        }
        var merged: [ResolvedQualityChunk] = []
        for chunk in raw {
            if var last = merged.last, sameQuality(last.settings, chunk.settings) {
                last.duration += chunk.duration
                if last.label.isEmpty { last.label = chunk.label }
                merged[merged.count - 1] = last
            } else {
                merged.append(chunk)
            }
        }
        return merged
    }
}

public struct ResolvedQualityChunk: Sendable, Equatable {
    public var start: Double
    public var duration: Double
    public var settings: TranscodeSettings
    public var isOverride: Bool
    public var label: String
}

public struct AdvancedSettings: Codable, Sendable, Equatable {
    public var encodingControls: EncodingControls?
    public var filterControls: FilterControls?
    public var encoding: EncodingControls {
        get { encodingControls ?? EncodingControls() }
        set { encodingControls = newValue == EncodingControls() ? nil : newValue }
    }
    public var filters: FilterControls {
        get { filterControls ?? FilterControls() }
        set { filterControls = newValue == FilterControls() ? nil : newValue }
    }
    public var bitDepth: BitDepth = .auto
    public var hdrMode: HDRMode = .preserve
    public var toneMap: ToneMap = .hable
    public var sdrWhiteNits: Double = 100
    public var allowDynamicHDRLoss = false
    public var tune: EncoderTune = .none
    public var keyframeSeconds: Double = 0
    public var maxVideoKbps: Int = 0
    public var audioTracks: AudioTracks = .all
    public var selectedAudioIndices: [Int]?
    public var audioChannels: AudioChannels = .source
    public var audioSampleRate: Int = 0
    public var audioGainDB: Double = 0
    public var subtitles: SubtitleMode = .drop
    public var selectedSubtitleIndices: [Int]?
    // nil preserves legacy behavior; -1 explicitly removes default flags.
    public var audioMetadata: [Int: TrackMetadataEdit]?
    public var subtitleMetadata: [Int: TrackMetadataEdit]?
    public var defaultAudioIndex: Int?
    public var defaultSubtitleIndex: Int?
    public var fontAttachments: Bool?
    public var copyFonts: Bool {
        get { fontAttachments ?? false }
        set { fontAttachments = newValue }
    }
    public var qualitySegments: [QualitySegment]? = nil
    public var copyMetadata = true
    public var copyChapters = true
    public var fastStart = true
    /// Audio-relative, zero-based indices in source order. Optional storage keeps old queues readable.
    public func audioIndices(count: Int) throws -> [Int] {
        switch audioTracks {
        case .all: return Array(0..<max(0, count))
        case .first: return count > 0 ? [0] : []
        case .selected:
            let indices = selectedAudioIndices ?? []
            guard !indices.isEmpty else { throw CompressorError.invalid("请至少选择一条音轨，或将音频处理改为移除音频。") }
            guard indices.allSatisfy({ $0 >= 0 && $0 < count }), Set(indices).count == indices.count else {
                throw CompressorError.invalid("指定的音轨编号在此文件中不存在或重复，请检查此项的音轨选择。")
            }
            return indices.sorted()
        }
    }
    public func subtitleIndices(count: Int) throws -> [Int] {
        switch subtitles {
        case .drop: return []
        case .copy: return Array(0..<max(0, count))
        case .selected:
            let indices = selectedSubtitleIndices ?? []
            guard !indices.isEmpty, Set(indices).count == indices.count, indices.allSatisfy({ $0 >= 0 && $0 < count }) else {
                throw CompressorError.invalid("请勾选有效字幕编号；不保留字幕请选择不包含字幕。批量选择按编号匹配。")
            }
            return indices.sorted()
        }
    }
    public init() {}
}

public struct HDRMetadata: Codable, Sendable, Equatable {
    public var masteringDisplay: String?
    public var maxCLL: Int?
    public var maxFALL: Int?
    public var hasDolbyVision = false
    public var hasHDR10Plus = false
    public var dolbyVisionProfile: Int?
    public var hasDynamicMetadata: Bool { hasDolbyVision || hasHDR10Plus }
    public var av1MasteringDisplay: String? {
        guard let text = masteringDisplay else { return nil }
        let values = Self.displayValues(text)
        guard values.count == 10 else { return nil }
        let n = values.enumerated().map { Planner.decimal($0.element / ($0.offset < 8 ? 50000 : 10000)) }
        return "G(\(n[0]),\(n[1]))B(\(n[2]),\(n[3]))R(\(n[4]),\(n[5]))WP(\(n[6]),\(n[7]))L(\(n[8]),\(n[9]))"
    }
    public static func equivalentDisplay(_ lhs: String, _ rhs: String) -> Bool {
        let a = displayValues(lhs), b = displayValues(rhs)
        guard a.count == 10, b.count == 10 else { return false }
        // HEVC and AV1 use different fixed-point grids for chromaticities and luminance.
        return zip(a, b).enumerated().allSatisfy { index, pair in
            abs(pair.0 - pair.1) <= (index < 8 ? 2 : max(40, abs(pair.0) * 0.0001))
        }
    }
    private static func displayValues(_ text: String) -> [Double] {
        text.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).compactMap(Double.init)
    }
    public init() {}
}

public enum BuiltinPreset: String, CaseIterable, Identifiable, Sendable {
    case compact = "均衡压缩", compatible = "通用分享", archive = "10-bit 高质量", fast = "快速转码"
    public var id: String { rawValue }
    public var subtitle: String {
        switch self { case .compact: "AV1 · 原尺寸"; case .compatible: "H.264 · 1080p · SDR"; case .archive: "HEVC 10-bit · 保留 HDR"; case .fast: "VideoToolbox · 目标码率" }
    }
    public func apply(to settings: inout TranscodeSettings, source: MediaInfo) {
        // Presets change encoding/rules; per-file edits and advanced filters remain intact.
        settings.codec = self == .compatible ? .h264 : self == .compact ? .av1 : .hevc
        settings.encoder = self == .fast ? .hardware : .software
        settings.container = .mp4; settings.options.subtitles = .drop
        settings.options.tune = .none; settings.options.maxVideoKbps = 0
        settings.options.encoding = EncodingControls()
        settings.qualityMode = self == .fast ? .bitrate : .constant; settings.preset = "medium"
        settings.hardwareQuality = nil
        settings.crf = self == .archive ? 20 : self == .compatible ? 21 : self == .compact ? 30 : 24
        settings.options.bitDepth = self == .archive ? .ten : self == .compatible ? .eight : .auto
        settings.options.hdrMode = self == .compatible ? .sdr : .preserve
        settings.sizeRule = self == .compatible ? .limit : .keep; settings.longEdge = 1920
        settings.fpsRule = .keep
        if self == .compatible { settings.audioMode = .aac; settings.options.audioChannels = .stereo }
        if self == .fast { settings.videoKbps = max(2000, Int(Double(source.displayWidth * source.displayHeight) * source.fps * 0.06 / 1000)) }
    }
}

