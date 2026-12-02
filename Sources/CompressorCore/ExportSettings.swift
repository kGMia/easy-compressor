import Foundation

public enum ExportLocation: String, CaseIterable, Sendable {
    case source = "原文件所在文件夹", folder = "指定文件夹"
}

public enum ExportNaming {
    public static func availableURL(source: URL, folder: URL, container: Container, compressedSuffix: Bool) -> URL {
        let stem = source.deletingPathExtension().lastPathComponent + (compressedSuffix ? "-compressed" : "")
        var number = 1
        while true {
            let name = stem + (number == 1 ? "" : "-\(number)") + "." + container.ext
            let candidate = folder.appendingPathComponent(name)
            if candidate.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL,
               !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            number += 1
        }
    }
}

public enum QualityRecommendationPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case higherQuality = "画质优先"
    case balanced = "均衡（默认）"
    case smallerSize = "体积优先"

    public var id: Self { self }

    /// Offset relative to the baseline recommended CRF (lower CRF = higher quality).
    public var crfOffset: Double {
        switch self {
        case .higherQuality: -1
        case .balanced: 0
        case .smallerSize: 1
        }
    }

    public var description: String {
        switch self {
        case .higherQuality: "在基准建议上 CRF −1（例如 30 → 29），优先保留细节"
        case .balanced: "采用默认基准建议 CRF（例如 30）"
        case .smallerSize: "在基准建议上 CRF +1（例如 30 → 31），优先缩小体积"
        }
    }
}

public enum Recommendation {
    /// Keep per-file editing and user filters, and never grant dynamic HDR loss consent.
    public static func apply(to s: inout TranscodeSettings, source: MediaInfo, analysis: ContentAnalysis? = nil,
                             includeGeometrySuggestions: Bool = true, availableEncoders: Set<String>? = nil,
                             qualityPreset: QualityRecommendationPreset = .balanced) {
        s.codec = .av1; s.encoder = .software; s.qualityMode = .constant
        if let availableEncoders {
            // Keep AV1 as first choice. Never silently tone-map HDR to fit an encoder.
            let candidates: [VideoCodec] = source.isHDR ? [.av1, .hevc] : [.av1, .hevc, .h264]
            if let codec = candidates.first(where: { codec in
                var candidate = s; candidate.codec = codec
                return availableEncoders.contains(candidate.encoderName)
            }) { s.codec = codec }
        }
        s.preset = "medium"
        s.options.bitDepth = .auto; s.options.hdrMode = .preserve
        s.options.tune = .none; s.options.maxVideoKbps = 0
        s.options.encoding = EncodingControls()
        if s.audioMode == .copy && (!s.audioFilter.isEmpty || s.options.filters.editsAudio || s.options.audioChannels != .source || s.options.audioSampleRate != 0 || s.options.audioGainDB != 0) {
            s.audioMode = .aac
        }
        let tracks = ((try? s.options.audioIndices(count: source.audio.count)) ?? []).map { source.audio[$0] }
        if s.options.copyFonts || s.options.subtitles != .drop || (s.audioMode == .copy && tracks.contains { !["aac", "alac", "mp3", "ac3", "eac3"].contains($0.codec) }) {
            s.container = .mkv
        }
        if includeGeometrySuggestions, let analysis {
            if analysis.suggestsHalfSize { s.sizeRule = .ratio; s.scale = 0.5; s.scaling = .lanczos }
            if let fps = analysis.suggestedFPS { s.fpsRule = .limit; s.maxFPS = fps }
        }
        // Resolve quality after applying optional dimensions/FPS and color decisions.
        s.crf = Planner.recommend(source, settings: s, analysis: analysis, preset: qualityPreset).crf
    }
}
