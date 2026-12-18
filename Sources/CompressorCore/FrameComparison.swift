import Foundation

/// Carries the source and settings at encoding time, never the current editable plan.
public struct ComparisonAsset: Codable, Sendable, Equatable, Identifiable {
    public var id: URL { output.url }
    public var source: MediaInfo
    public var output: MediaInfo
    public var sourceStart: Double?
    public var settings: TranscodeSettings?
    public init(source: MediaInfo, output: MediaInfo, sourceStart: Double?, settings: TranscodeSettings?) {
        self.source = source; self.output = output; self.sourceStart = sourceStart; self.settings = settings
    }
    public var lastTime: Double { max(0, output.duration - 1 / max(1, output.fps)) }
    /// Metadata equality is a compatibility gate, not proof of identical content.
    /// Call only after the user explicitly confirms this is the same source.
    public func relocatingSource(to media: MediaInfo) -> Self? {
        var comparable = media; comparable.url = source.url
        // Projects saved before video stream timing was recorded lack these fields.
        if source.videoDuration == nil { comparable.videoDuration = nil }
        if source.videoFrameCount == nil { comparable.videoFrameCount = nil }
        guard comparable == source else { return nil }
        var relocated = self; relocated.source.url = media.url
        return relocated
    }
    public func sourceTime(outputTime: Double, adjustment: Double = 0) -> Double {
        min(max(0, (sourceStart ?? 0) + outputTime + adjustment), max(0, source.duration - 1 / max(1, source.fps)))
    }
}

public struct PreviewCompatibility: Sendable, Equatable {
    public let prefersEngineFallback: Bool
    public let reason: String?

    private static let unsupportedExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "ogv", "ogg", "wmv", "asf", "rm", "rmvb", "ts", "m2ts", "mts", "vob", "mpg", "mpeg"
    ]
    private static let unsupportedFormats: [String] = [
        "matroska", "webm", "avi", "flv", "ogg", "asf", "mpegts", "mpeg"
    ]
    private static let unsupportedCodecs: Set<String> = [
        "vp9", "vp8", "theora", "wmv1", "wmv2", "wmv3", "vc1", "mpeg2video", "mpeg1video", "ffv1", "msmpeg4v3", "rv40"
    ]

    public static func diagnose(_ media: MediaInfo) -> Self {
        if media.hdrMetadata?.hasDolbyVision == true && media.hdrMetadata?.dolbyVisionProfile != 8 {
            return Self(prefersEngineFallback: false, reason: "此 Dolby Vision 格式（Profile \(media.hdrMetadata?.dolbyVisionProfile.map(String.init) ?? "未知")）可能不被系统播放器支持。")
        }
        let ext = media.url.pathExtension.lowercased()
        let format = (media.formatName ?? "").lowercased()
        if unsupportedExtensions.contains(ext) || unsupportedFormats.contains(where: { format.contains($0) }) {
            let label = ext.isEmpty ? (media.formatName ?? "此容器") : ext.uppercased()
            return Self(prefersEngineFallback: true, reason: "\(label) 封装不被系统播放器原生支持")
        }
        let codec = media.videoCodec.lowercased()
        if unsupportedCodecs.contains(codec) {
            return Self(prefersEngineFallback: true, reason: "\(codec.uppercased()) 视频编码不被系统播放器原生支持")
        }
        if codec == "h264" && media.bitDepth >= 10 {
            return Self(prefersEngineFallback: true, reason: "H.264 \(media.bitDepth)-bit 不被系统播放器原生支持")
        }
        return Self(prefersEngineFallback: false, reason: nil)
    }
}

public enum ComparisonFrames {
    public static func arguments(media: MediaInfo, time: Double, longEdge: Int, tools: EngineTools) throws -> [String] {
        guard time.isFinite, time >= 0, [960, 1280, 2560].contains(longEdge) else {
            throw CompressorError.invalid("画面对比时间或预览尺寸无效。")
        }
        if media.hdrMetadata?.hasDolbyVision == true && media.hdrMetadata?.dolbyVisionProfile != 8 {
            throw CompressorError.invalid("此 Dolby Vision 素材暂不支持可靠的静帧预览，请使用支持该格式的播放器。")
        }
        var filters: [String] = []
        if media.isHDR {
            guard tools.filters.contains("zscale"), tools.filters.contains("tonemap") else {
                throw CompressorError.invalid("HDR 对比预览需要含 zscale / tonemap 的引擎，避免把 HDR 错误显示为普通图片。可用外部播放器查看原片与输出。")
            }
            filters += ["zscale=t=linear:npl=100", "format=gbrpf32le", "zscale=p=bt709",
                        "tonemap=tonemap=hable:desat=2", "zscale=t=bt709:m=bt709:r=tv", "format=yuv420p"]
        }
        // ffmpeg autorotates first; use probed display dimensions to normalize non-square pixels.
        let width = max(1, media.displayWidth), height = max(1, media.displayHeight)
        let ratio = min(1, Double(longEdge) / Double(max(width, height)))
        let w = max(2, Int(Double(width) * ratio) / 2 * 2)
        let h = max(2, Int(Double(height) * ratio) / 2 * 2)
        filters += ["scale=\(w):\(h):flags=lanczos", "setsar=1", "format=rgb24"]
        return ["-hide_banner", "-nostdin", "-loglevel", "error", "-threads", "2", "-filter_threads", "1",
                "-ss", Planner.decimal(time), "-i", media.url.path, "-map", "0:V:0", "-an", "-sn", "-dn",
                "-frames:v", "1", "-vf", filters.joined(separator: ","), "-c:v", "png", "-threads", "1", "-f", "image2pipe", "pipe:1"]
    }
    public static func read(media: MediaInfo, time: Double, longEdge: Int, tools: EngineTools,
                            control: EncodingControl) async throws -> Data {
        guard FileManager.default.fileExists(atPath: media.url.path) else {
            throw CompressorError.invalid("文件已移走或试编码缓存已清理：\(media.url.lastPathComponent)")
        }
        let result = try await ProcessRunner.run(tools.ffmpeg, arguments(media: media, time: time, longEdge: longEdge, tools: tools), control: control)
        guard !result.stdout.isEmpty else { throw CompressorError.engine("此时间点未能读取画面，请稍向前移动后重试。") }
        return result.stdout
    }
}

public enum PlaybackSyncAction: Sendable, Equatable {
    case hold
    case adjustFollowerRate(Float)
    case resync
}

public enum PlaybackSyncPolicy {
    public static let deadbandSeconds = 0.025
    public static let resyncThresholdSeconds = 0.25

    /// Evaluates follower error (`followerActual - followerExpected`) in seconds.
    /// Positive means follower is ahead (slow down slightly); negative means follower is behind (speed up slightly).
    public static func evaluate(followerError: Double) -> PlaybackSyncAction {
        guard followerError.isFinite else { return .hold }
        let magnitude = abs(followerError)
        if magnitude <= deadbandSeconds { return .hold }
        if magnitude > resyncThresholdSeconds { return .resync }
        let rate = min(1.06, max(0.94, 1.0 - followerError * 0.5))
        return .adjustFollowerRate(Float(rate))
    }
}
