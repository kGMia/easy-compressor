import Foundation

public struct PresetRevision: Codable, Sendable, Identifiable, Equatable {
    public let revision: Int
    public let modifiedAt: Date?
    public let settings: TranscodeSettings
    public var id: Int { revision }

    public init(revision: Int, modifiedAt: Date?, settings: TranscodeSettings) {
        self.revision = revision; self.modifiedAt = modifiedAt
        self.settings = PresetLibrary.portable(settings)
    }
    private enum CodingKeys: CodingKey { case revision, modifiedAt, settings }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(Int.self, forKey: .revision)
        modifiedAt = try values.decodeIfPresent(Date.self, forKey: .modifiedAt)
        settings = PresetLibrary.portable(try values.decode(TranscodeSettings.self, forKey: .settings))
    }
}

public struct SavedPreset: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var settings: TranscodeSettings
    public var revision: Int
    public var modifiedAt: Date?
    /// Oldest first. Names are library labels; revisions track reusable settings only.
    public private(set) var history: [PresetRevision] = []

    public init(name: String, settings: TranscodeSettings) {
        id = UUID(); self.name = name; self.settings = PresetLibrary.portable(settings)
        revision = 1; modifiedAt = Date()
    }
    private enum CodingKeys: CodingKey { case id, name, settings, revision, modifiedAt, history }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        settings = PresetLibrary.portable(try values.decode(TranscodeSettings.self, forKey: .settings))
        revision = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        modifiedAt = try values.decodeIfPresent(Date.self, forKey: .modifiedAt)
        history = try values.decodeIfPresent([PresetRevision].self, forKey: .history) ?? []
    }
    /// A restoration is another update, so the settings it replaces remain recoverable.
    @discardableResult
    public mutating func update(settings next: TranscodeSettings, at date: Date = Date()) throws -> Bool {
        let portable = PresetLibrary.portable(next)
        guard settings != portable else { return false }
        guard revision < 1_000_000 else { throw CompressorError.invalid("预设修订号已达上限，请创建副本后更新。") }
        history.append(PresetRevision(revision: revision, modifiedAt: modifiedAt, settings: settings))
        history = Array(history.suffix(PresetLibrary.maximumHistory))
        settings = portable; revision += 1; modifiedAt = date
        return true
    }
    @discardableResult
    public mutating func restore(revision number: Int, at date: Date = Date()) throws -> Bool {
        guard let snapshot = history.first(where: { $0.revision == number }) else {
            throw CompressorError.invalid("此历史修订已不存在，请重新选择。")
        }
        return try update(settings: snapshot.settings, at: date)
    }
    public var summary: String {
        let quality = settings.usesBitrate ? "\(settings.videoKbps) kb/s" : (settings.encoder == .hardware ? "硬件质量 \(settings.vtQuality)" : "CRF \(Display.fps(settings.crf))")
        let size: String
        switch settings.sizeRule {
        case .keep: size = "原尺寸"
        case .ratio: size = "宽高 \(Int(settings.scale * 100))%"
        case .limit: size = "长边 ≤ \(settings.longEdge)"
        case .conditional: size = "长边 > \(settings.threshold) 时宽高 \(Int(settings.scale * 100))%"
        }
        let fps: String
        switch settings.fpsRule {
        case .keep: fps = "原帧率"
        case .ratio: fps = "帧率 \(Int(settings.fpsScale * 100))%"
        case .limit: fps = "≤ \(Display.fps(settings.maxFPS)) fps"
        }
        return "\(settings.codec.rawValue) · \(quality) · \(size) · \(fps)"
    }
}

public struct PresetParameterChange: Sendable, Identifiable, Equatable {
    public let label: String
    public let current: String
    public let historical: String
    public var id: String { label }

    /// Compare all stored portable parameters, including currently inactive options.
    public static func compare(current: TranscodeSettings, historical: TranscodeSettings) -> [Self] {
        let current = PresetLibrary.portable(current), historical = PresetLibrary.portable(historical)
        var result: [Self] = []
        func field<Value: Equatable>(_ label: String, _ path: KeyPath<TranscodeSettings, Value>,
                                     format: (Value) -> String = { String(describing: $0) }) {
            let a = current[keyPath: path], b = historical[keyPath: path]
            if a != b { result.append(Self(label: label, current: format(a), historical: format(b))) }
        }
        let toggle: (Bool) -> String = { $0 ? "开启" : "关闭" }
        let filter: (String) -> String = { $0.isEmpty ? "无" : $0 }
        field("编码格式", \.codec.rawValue); field("编码器", \.encoder.rawValue)
        field("封装", \.container.rawValue); field("质量模式", \.qualityMode.rawValue)
        field("CRF", \.crf); field("硬件质量（1–100）", \.vtQuality); field("视频码率（kb/s）", \.videoKbps); field("编码速度", \.preset)
        field("尺寸规则", \.sizeRule.rawValue); field("宽高比例", \.scale)
        field("长边上限", \.longEdge); field("长边阈值", \.threshold); field("缩放算法", \.scaling.rawValue)
        field("帧率规则", \.fpsRule.rawValue); field("帧率比例", \.fpsScale); field("帧率上限", \.maxFPS)
        field("音频模式", \.audioMode.rawValue); field("音频码率（kb/s）", \.audioKbps)
        field("降噪", \.denoise, format: toggle); field("去隔行", \.deinterlace, format: toggle)
        field("视频滤镜", \.videoFilter, format: filter); field("音频滤镜", \.audioFilter, format: filter)
        field("位深", \.options.bitDepth.rawValue); field("动态范围", \.options.hdrMode.rawValue)
        field("色调映射", \.options.toneMap.rawValue); field("SDR 参考白（nit）", \.options.sdrWhiteNits)
        field("内容调优", \.options.tune.rawValue); field("关键帧间隔（秒）", \.options.keyframeSeconds)
        field("峰值码率（kb/s）", \.options.maxVideoKbps); field("音轨", \.options.audioTracks.rawValue)
        field("B 帧（-1 自动）", \.options.encoding.bFrames)
        field("参考帧（0 自动）", \.options.encoding.referenceFrames)
        field("码率缓冲（秒）", \.options.encoding.bufferSeconds)
        field("数值速度覆盖（-1 跟随预设）", \.options.encoding.speedOverride)
        field("硬件编码策略", \.options.encoding.hardwareStrategy.rawValue)
        field("硬件解码（VideoToolbox）", \.options.encoding.useHardwareDecoding, format: toggle)
        field("水平镜像", \.options.filters.mirrorHorizontal, format: toggle)
        field("垂直镜像", \.options.filters.mirrorVertical, format: toggle)
        field("锐化", \.options.filters.sharpen)
        field("去色带", \.options.filters.deband, format: toggle)
        field("灰度", \.options.filters.grayscale, format: toggle)
        field("高通（Hz）", \.options.filters.highpassHz)
        field("低通（Hz）", \.options.filters.lowpassHz)
        field("声道", \.options.audioChannels.rawValue); field("采样率（Hz，0 为跟随源文件）", \.options.audioSampleRate)
        field("音量增益（dB）", \.options.audioGainDB); field("字幕", \.options.subtitles.rawValue)
        field("保留字体附件", \.options.copyFonts, format: toggle)
        field("保留元数据", \.options.copyMetadata, format: toggle)
        field("保留章节", \.options.copyChapters, format: toggle); field("快速播放", \.options.fastStart, format: toggle)
        return result
    }
}

public enum PresetScope: String, CaseIterable, Sendable {
    case all = "全部预设设置", encoding = "仅编码与质量", geometry = "仅尺寸与帧率规则"
    case color = "仅色彩", audio = "仅音频", filters = "仅滤镜"

    public func apply(_ preset: SavedPreset, to current: inout TranscodeSettings) {
        let saved = PresetLibrary.portable(preset.settings)
        switch self {
        case .all:
            var next = saved
            next.trimStart = current.trimStart; next.trimEnd = current.trimEnd
            next.cropLeft = current.cropLeft; next.cropRight = current.cropRight
            next.cropTop = current.cropTop; next.cropBottom = current.cropBottom; next.rotation = current.rotation
            next.options.qualitySegments = current.options.qualitySegments
            current = next
        case .encoding:
            current.codec = saved.codec; current.encoder = saved.encoder
            current.qualityMode = saved.qualityMode; current.crf = saved.crf; current.hardwareQuality = saved.hardwareQuality
            current.videoKbps = saved.videoKbps; current.preset = saved.preset
            current.options.tune = saved.options.tune
            current.options.keyframeSeconds = saved.options.keyframeSeconds
            current.options.maxVideoKbps = saved.options.maxVideoKbps
            current.options.encoding = saved.options.encoding
        case .geometry:
            current.sizeRule = saved.sizeRule; current.scale = saved.scale
            current.longEdge = saved.longEdge; current.threshold = saved.threshold; current.scaling = saved.scaling
            current.fpsRule = saved.fpsRule; current.fpsScale = saved.fpsScale; current.maxFPS = saved.maxFPS
        case .color:
            current.options.bitDepth = saved.options.bitDepth; current.options.hdrMode = saved.options.hdrMode
            current.options.toneMap = saved.options.toneMap; current.options.sdrWhiteNits = saved.options.sdrWhiteNits
        case .audio:
            current.audioMode = saved.audioMode; current.audioKbps = saved.audioKbps
            current.options.audioTracks = saved.options.audioTracks; current.options.selectedAudioIndices = nil; current.options.audioMetadata = nil; current.options.defaultAudioIndex = nil; current.options.audioChannels = saved.options.audioChannels
            current.options.audioSampleRate = saved.options.audioSampleRate; current.options.audioGainDB = saved.options.audioGainDB
        case .filters:
            current.videoFilter = saved.videoFilter; current.audioFilter = saved.audioFilter
            current.denoise = saved.denoise; current.deinterlace = saved.deinterlace
            current.options.filters = saved.options.filters
        }
    }
}

public enum PresetLibrary {
    public static let schemaVersion = 2
    public static let maximumHistory = 20
    public static let maximumBytes = 2 * 1024 * 1024
    private struct Archive: Codable {
        var format = "easycompressor.presets"
        var schemaVersion = PresetLibrary.schemaVersion
        var presets: [SavedPreset]
    }
    private struct Header: Decodable { var format: String; var schemaVersion: Int }

    public static func portable(_ settings: TranscodeSettings) -> TranscodeSettings {
        var result = settings
        result.trimStart = 0; result.trimEnd = 0
        result.cropLeft = 0; result.cropRight = 0; result.cropTop = 0; result.cropBottom = 0; result.rotation = .none
        // Track indices describe one source, not a portable language/track rule.
        if result.options.audioTracks == .selected { result.options.audioTracks = .all }
        result.options.selectedAudioIndices = nil
        if result.options.subtitles == .selected { result.options.subtitles = .copy }
        result.options.selectedSubtitleIndices = nil
        result.options.audioMetadata = nil; result.options.subtitleMetadata = nil
        result.options.defaultAudioIndex = nil; result.options.defaultSubtitleIndex = nil
        result.options.qualitySegments = nil
        result.options.allowDynamicHDRLoss = false
        return result
    }
    public static func decode(_ data: Data) throws -> [SavedPreset] {
        guard data.count <= maximumBytes else { throw CompressorError.invalid("预设文件超过 2 MB。") }
        let decoder = JSONDecoder()
        let values: [SavedPreset]
        if data.first(where: { ![9, 10, 13, 32].contains($0) }) == 91 {
            values = try decoder.decode([SavedPreset].self, from: data) // v0.2–0.4 local library
        } else {
            let header = try decoder.decode(Header.self, from: data)
            guard header.format == "easycompressor.presets" else { throw CompressorError.invalid("这不是 EasyCompressor 预设文件。") }
            guard (1...schemaVersion).contains(header.schemaVersion) else { throw CompressorError.invalid("不支持预设格式版本 \(header.schemaVersion)，请使用兼容版本的应用。") }
            values = try decoder.decode(Archive.self, from: data).presets
        }
        try validate(values)
        return values
    }
    public static func encode(_ presets: [SavedPreset]) throws -> Data {
        try validate(presets)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Archive(presets: presets.map { preset in
            var value = preset; value.settings = portable(value.settings); return value
        }))
        guard data.count <= maximumBytes else { throw CompressorError.invalid("预设库超过 2 MB，请减少预设数量或滤镜文本。") }
        return data
    }
    public static func uniqueName(_ requested: String, in presets: [SavedPreset]) -> String {
        let base = String(requested.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let name = base.isEmpty ? "未命名预设" : base
        var result = name; var number = 2
        while presets.contains(where: { $0.name.caseInsensitiveCompare(result) == .orderedSame }) {
            result = "\(name) (\(number))"; number += 1
        }
        return result
    }
    private static func validate(_ presets: [SavedPreset]) throws {
        guard presets.count <= 500, Set(presets.map(\.id)).count == presets.count else { throw CompressorError.invalid("预设数量超过 500，或文件中含有重复标识。") }
        for preset in presets {
            guard !preset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, preset.name.count <= 128,
                  (1...1_000_000).contains(preset.revision) else { throw CompressorError.invalid("预设名称或修订版本无效。") }
            guard preset.history.count <= maximumHistory else { throw CompressorError.invalid("预设历史超过 \(maximumHistory) 个修订。") }
            var lastRevision = 0
            for snapshot in preset.history {
                guard snapshot.revision > lastRevision, snapshot.revision < preset.revision else {
                    throw CompressorError.invalid("预设“\(preset.name)”的历史修订顺序或编号无效。")
                }
                lastRevision = snapshot.revision
                try validateSettings(snapshot.settings, name: preset.name)
            }
            try validateSettings(preset.settings, name: preset.name)
        }
    }
    private static func validateSettings(_ s: TranscodeSettings, name: String) throws {
        try s.options.encoding.validate()
        try s.options.filters.validate()
        try Planner.validateCustomFilter(s.videoFilter)
        try Planner.validateCustomFilter(s.audioFilter)
        guard s.scale.isFinite, (0.05...1).contains(s.scale), s.fpsScale.isFinite, (0.05...1).contains(s.fpsScale),
              s.crf.isFinite, (0...63).contains(s.crf), (1...100).contains(s.vtQuality), s.maxFPS.isFinite, (1...240).contains(s.maxFPS),
              (2...32768).contains(s.longEdge), (2...32768).contains(s.threshold),
              (100...200000).contains(s.videoKbps), (32...512).contains(s.audioKbps),
              ["fast", "medium", "slow"].contains(s.preset),
              s.options.keyframeSeconds.isFinite, (0...30).contains(s.options.keyframeSeconds),
              (0...400000).contains(s.options.maxVideoKbps), s.options.sdrWhiteNits.isFinite, (80...400).contains(s.options.sdrWhiteNits),
              [0, 44100, 48000, 96000].contains(s.options.audioSampleRate), s.options.audioGainDB.isFinite, (-30...20).contains(s.options.audioGainDB) else {
            throw CompressorError.invalid("预设“\(name)”含有超出范围的参数。")
        }
    }
}
