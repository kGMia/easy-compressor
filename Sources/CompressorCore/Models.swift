import Foundation

public enum CompressorError: LocalizedError, Sendable {
    case invalid(String), engine(String)
    public var errorDescription: String? {
        switch self {
        case .engine(let s) where s.localizedCaseInsensitiveContains("qscale not available"):
            L10n.tr("当前 FFmpeg 不支持硬件恒定质量，请使用原生 Apple 芯片版本或切换到目标码率。") + "\n" + s
        case .invalid(let s), .engine(let s): s
        }
    }
}

public struct AudioInfo: Codable, Sendable, Equatable {
    public var codec: String
    public var channels: Int
    public var sampleRate: Int
    public var bitRate: Double
    public var language: String
    public var title: String?
    public var channelLayout: String?
    public var isDefault: Bool?
    public init(codec: String, channels: Int = 2, sampleRate: Int = 48000, bitRate: Double = 128000, language: String = "und", title: String? = nil, channelLayout: String? = nil, isDefault: Bool? = nil) {
        self.codec = codec; self.channels = channels; self.sampleRate = sampleRate
        self.bitRate = bitRate; self.language = language
        self.title = title; self.channelLayout = channelLayout; self.isDefault = isDefault
    }
}

public struct SubtitleInfo: Codable, Sendable, Equatable {
    public var codec: String
    public var language: String
    public var title: String?
    public var isDefault: Bool
    public var isForced: Bool
    public var dispositions: [String]?
    public init(codec: String, language: String = "und", title: String? = nil, isDefault: Bool = false, isForced: Bool = false) {
        self.codec = codec; self.language = language; self.title = title; self.isDefault = isDefault; self.isForced = isForced
    }
}

public struct AttachmentInfo: Codable, Sendable, Equatable {
    public var filename: String?
    public var mimeType: String?
    public var codec: String
    public init(filename: String? = nil, mimeType: String? = nil, codec: String = "unknown") {
        self.filename = filename; self.mimeType = mimeType; self.codec = codec
    }
    public var isFont: Bool {
        ["ttf", "otf"].contains(codec.lowercased()) || ["font/ttf", "font/otf", "font/sfnt", "application/x-truetype-font", "application/vnd.ms-opentype", "application/x-font-ttf", "application/x-font-opentype", "application/font-sfnt"].contains((mimeType ?? "").lowercased())
    }
    public var outputMIME: String {
        if let mimeType, !mimeType.isEmpty { return mimeType }
        return codec.lowercased() == "otf" ? "font/otf" : "font/ttf"
    }
}

public struct MediaInfo: Codable, Sendable, Equatable {
    public var url: URL
    public var width: Int
    public var height: Int
    public var fps: Double
    public var nominalFPS: Double
    public var duration: Double
    public var bytes: Int64
    public var videoCodec: String
    public var pixelFormat: String
    public var videoBitRate: Double
    public var audio: [AudioInfo]
    public var colorTransfer: String
    public var colorPrimaries: String
    public var colorSpace: String
    public var rotation: Int
    public var sar: Double
    public var subtitleCount: Int
    public var hdrMetadata: HDRMetadata?
    public var colorRange: String?
    public var subtitleCodecs: [String]?
    public var subtitles: [SubtitleInfo]?
    public var attachments: [AttachmentInfo]?
    public var formatName: String?
    public var videoProfile: String?
    public var videoLevel: Int?
    public var fieldOrder: String?
    public var videoDuration: Double?
    public var videoFrameCount: Int?
    /// Present only for outputs verified by this version, not ordinary metadata probes.
    public var verificationNotes: [String]?
    public var usedSoftwareDecodeFallback: Bool?
    public var bitDepth: Int {
        if pixelFormat.contains("10") || pixelFormat.contains("p010") { return 10 }
        if pixelFormat.contains("12") { return 12 }
        if pixelFormat.contains("16") { return 16 }
        return 8
    }
    public var dynamicRangeLabel: String { colorTransfer == "smpte2084" ? "HDR10 / PQ" : colorTransfer == "arib-std-b67" ? "HLG" : "SDR" }
    public var isHDR: Bool { ["smpte2084", "arib-std-b67"].contains(colorTransfer) }
    private var squarePixelWidth: Int {
        let value = Double(width) * sar
        guard value.isFinite, value >= 1, value <= 1_000_000 else { return 0 }
        return Int(value.rounded())
    }
    public var displayWidth: Int { abs(rotation) % 180 == 90 ? height : squarePixelWidth }
    public var displayHeight: Int { abs(rotation) % 180 == 90 ? squarePixelWidth : height }
    public init(url: URL, width: Int, height: Int, fps: Double, duration: Double, bytes: Int64 = 0,
                videoCodec: String = "h264", audio: [AudioInfo] = [], nominalFPS: Double? = nil,
                pixelFormat: String = "yuv420p", videoBitRate: Double = 0, colorTransfer: String = "unknown",
                colorPrimaries: String = "unknown", colorSpace: String = "unknown", rotation: Int = 0,
                sar: Double = 1, subtitleCount: Int = 0) {
        self.url = url; self.width = width; self.height = height; self.fps = fps
        self.nominalFPS = nominalFPS ?? fps; self.duration = duration; self.bytes = bytes
        self.videoCodec = videoCodec; self.audio = audio; self.pixelFormat = pixelFormat
        self.videoBitRate = videoBitRate; self.colorTransfer = colorTransfer; self.colorPrimaries = colorPrimaries
        self.colorSpace = colorSpace; self.rotation = rotation; self.sar = sar; self.subtitleCount = subtitleCount
    }
}

public enum VideoCodec: String, CaseIterable, Codable, Sendable { case h264 = "H.264", hevc = "HEVC", av1 = "AV1", vp9 = "VP9"
    public var maximumCRF: Double { self == .av1 || self == .vp9 ? 63 : 51 }
}
public enum EncoderMode: String, CaseIterable, Codable, Sendable { case software = "软件 · 体积优先", hardware = "硬件 · 速度优先" }
public enum Container: String, CaseIterable, Codable, Sendable { case mp4 = "MP4", mkv = "MKV"; public var ext: String { rawValue.lowercased() } }
public enum QualityMode: String, CaseIterable, Codable, Sendable { case constant = "恒定质量", bitrate = "目标码率" }
public enum SizeRule: String, CaseIterable, Codable, Sendable { case keep = "保持原尺寸", ratio = "按比例缩放", limit = "限制长边", conditional = "超过阈值后缩放" }
public enum FPSRule: String, CaseIterable, Codable, Sendable { case keep = "保持原帧率", ratio = "按比例降低", limit = "限制最高帧率" }
public enum AudioMode: String, CaseIterable, Codable, Sendable { case copy = "复制原音轨", aac = "AAC", remove = "移除音频" }
public enum Scaling: String, CaseIterable, Codable, Sendable { case lanczos = "Lanczos", spline = "Spline", bicubic = "Bicubic"; public var flag: String { rawValue.lowercased() } }
public enum Rotation: String, CaseIterable, Codable, Sendable { case none = "不旋转", clockwise = "顺时针 90°", half = "180°", counterclockwise = "逆时针 90°" }
public enum EncodingSpeed: String, CaseIterable, Codable, Sendable {
    case fast = "fast", medium = "medium", slow = "slow"
    public var label: String {
        switch self { case .fast: "快速"; case .medium: "均衡"; case .slow: "精细" }
    }
}

public struct TranscodeSettings: Codable, Sendable, Equatable {
    public static let currentSettingsVersion = 2
    public var settingsVersion: Int? = TranscodeSettings.currentSettingsVersion
    public var codec: VideoCodec = .av1
    public var encoder: EncoderMode = .software
    public var container: Container = .mp4
    public var qualityMode: QualityMode = .constant
    public var crf: Double = 30
    public var hardwareQuality: Int?
    public var videoKbps: Int = 2500
    public var preset: String = "medium"
    public var sizeRule: SizeRule = .keep
    public var scale: Double = 0.5
    public var longEdge: Int = 1920
    public var threshold: Int = 1920
    public var fpsRule: FPSRule = .keep
    public var fpsScale: Double = 0.5
    public var maxFPS: Double = 30
    public var audioMode: AudioMode = .copy
    public var audioKbps: Int = 160
    public var scaling: Scaling = .lanczos
    public var trimStart: Double = 0
    public var trimEnd: Double = 0 // 0 means source end
    public var cropLeft: Int = 0
    public var cropRight: Int = 0
    public var cropTop: Int = 0
    public var cropBottom: Int = 0
    public var rotation: Rotation = .none
    public var denoise: Bool = false
    public var deinterlace: Bool = false
    public var videoFilter: String = ""
    public var audioFilter: String = ""
    // Optional envelope keeps all v0.1 queues readable with the new defaults.
    public var advanced: AdvancedSettings?
    public var options: AdvancedSettings {
        get { advanced ?? AdvancedSettings() }
        set { advanced = newValue }
    }
    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let storedVersion = try c.decodeIfPresent(Int.self, forKey: .settingsVersion)
        codec = try c.decodeIfPresent(VideoCodec.self, forKey: .codec) ?? .av1
        encoder = try c.decodeIfPresent(EncoderMode.self, forKey: .encoder) ?? .software
        container = try c.decodeIfPresent(Container.self, forKey: .container) ?? .mp4
        var decodedQualityMode = try c.decodeIfPresent(QualityMode.self, forKey: .qualityMode) ?? .constant
        crf = try c.decodeIfPresent(Double.self, forKey: .crf) ?? 30
        hardwareQuality = try c.decodeIfPresent(Int.self, forKey: .hardwareQuality)
        videoKbps = try c.decodeIfPresent(Int.self, forKey: .videoKbps) ?? 2500
        preset = try c.decodeIfPresent(String.self, forKey: .preset) ?? "medium"
        sizeRule = try c.decodeIfPresent(SizeRule.self, forKey: .sizeRule) ?? .keep
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 0.5
        longEdge = try c.decodeIfPresent(Int.self, forKey: .longEdge) ?? 1920
        threshold = try c.decodeIfPresent(Int.self, forKey: .threshold) ?? 1920
        fpsRule = try c.decodeIfPresent(FPSRule.self, forKey: .fpsRule) ?? .keep
        fpsScale = try c.decodeIfPresent(Double.self, forKey: .fpsScale) ?? 0.5
        maxFPS = try c.decodeIfPresent(Double.self, forKey: .maxFPS) ?? 30
        audioMode = try c.decodeIfPresent(AudioMode.self, forKey: .audioMode) ?? .copy
        audioKbps = try c.decodeIfPresent(Int.self, forKey: .audioKbps) ?? 160
        scaling = try c.decodeIfPresent(Scaling.self, forKey: .scaling) ?? .lanczos
        trimStart = try c.decodeIfPresent(Double.self, forKey: .trimStart) ?? 0
        trimEnd = try c.decodeIfPresent(Double.self, forKey: .trimEnd) ?? 0
        cropLeft = try c.decodeIfPresent(Int.self, forKey: .cropLeft) ?? 0
        cropRight = try c.decodeIfPresent(Int.self, forKey: .cropRight) ?? 0
        cropTop = try c.decodeIfPresent(Int.self, forKey: .cropTop) ?? 0
        cropBottom = try c.decodeIfPresent(Int.self, forKey: .cropBottom) ?? 0
        rotation = try c.decodeIfPresent(Rotation.self, forKey: .rotation) ?? .none
        denoise = try c.decodeIfPresent(Bool.self, forKey: .denoise) ?? false
        deinterlace = try c.decodeIfPresent(Bool.self, forKey: .deinterlace) ?? false
        videoFilter = try c.decodeIfPresent(String.self, forKey: .videoFilter) ?? ""
        audioFilter = try c.decodeIfPresent(String.self, forKey: .audioFilter) ?? ""
        advanced = try c.decodeIfPresent(AdvancedSettings.self, forKey: .advanced)
        // Legacy queues/presets predating hardware constant quality (-q:v) always encoded hardware jobs in bitrate mode.
        if (storedVersion ?? 1) < 2 && encoder == .hardware && decodedQualityMode == .constant && hardwareQuality == nil {
            decodedQualityMode = .bitrate
        }
        qualityMode = decodedQualityMode
        settingsVersion = max(storedVersion ?? Self.currentSettingsVersion, Self.currentSettingsVersion)
    }
    public var vtQuality: Int {
        get { hardwareQuality ?? 65 }
        set { hardwareQuality = newValue == 65 ? nil : newValue }
    }
    public var vtQualityValue: Double {
        get { Double(vtQuality) }
        set { vtQuality = Int(newValue.rounded()) }
    }
    public var speed: EncodingSpeed {
        get { EncodingSpeed(rawValue: preset) ?? .medium }
        set { preset = newValue.rawValue }
    }
    public var encoderName: String {
        if encoder == .hardware { return codec == .h264 ? "h264_videotoolbox" : "hevc_videotoolbox" }
        switch codec { case .h264: return "libx264"; case .hevc: return "libx265"; case .av1: return "libsvtav1"; case .vp9: return "libvpx-vp9" }
    }
    public var usesBitrate: Bool { qualityMode == .bitrate }
    public var usesCRF: Bool { encoder == .software && qualityMode == .constant }
}

public struct ResolvedPlan: Sendable {
    public var width: Int
    public var height: Int
    public var fps: Double
    public var duration: Double
    public var start: Double
    public var filters: [String]
    public var warnings: [String]
    public var expectedBytes: ClosedRange<Int64>
    public var customGeometry: Bool
    public var bitDepth: Int
    public var dynamicRange: String
}

public struct SizeEstimate: Sendable, Equatable {
    public var lower: Int64
    public var upper: Int64
    public var sampleSeconds: Double
    public var method: String
    public var previews: [ComparisonAsset] = []
}

public enum Display {
    public static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    public static func seconds(_ s: Double) -> String {
        let t = max(0, Int(s.isFinite ? s : 0)); return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
    }
    public static func fps(_ f: Double) -> String { String(format: "%.3g", f) }
    public static func sizeRatio(input: Int64, output: Int64) -> String {
        guard input > 0, output >= 0 else { return "—" }
        return String(format: "%.1f%%", Double(output) / Double(input) * 100)
    }
}
