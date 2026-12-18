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

public struct FileReplacementPreview: Equatable, Sendable {
    public let sourceURL: URL
    public let outputURL: URL
    public let targetURL: URL
    public let extensionChanged: Bool
    public let outputAlreadyAtTarget: Bool
}

public struct FileReplacementResult: Equatable, Sendable {
    public let finalURL: URL
    public let trashedOriginalURL: URL?
    public let extensionChanged: Bool
}

public enum FileReplacementError: LocalizedError, Equatable, Sendable {
    case sourceMissing(String)
    case outputMissing(String)
    case symlinkNotSupported(String)
    case sameFile
    case outputEmpty(String)
    case outputSizeMismatch(expected: Int64, actual: Int64)
    case destinationNotWritable(String)
    case targetConflict(String)
    case stagingFailed(String)
    case trashFailed(String)
    case finalizeFailed(String, rolledBack: Bool)

    public var errorDescription: String? {
        switch self {
        case .sourceMissing(let name):
            return L10n.fmt("原文件「%@」不存在或无法访问，已取消替换。", name)
        case .outputMissing(let name):
            return L10n.fmt("输出文件「%@」不存在或无法访问，已取消替换。", name)
        case .symlinkNotSupported(let name):
            return L10n.fmt("暂不支持直接替换符号链接「%@」，请手动处理。", name)
        case .sameFile:
            return L10n.tr("原文件与输出文件指向同一文件，无需替换。")
        case .outputEmpty(let name):
            return L10n.fmt("输出文件「%@」为空，为保护原文件已取消替换。", name)
        case .outputSizeMismatch(let expected, let actual):
            return L10n.fmt("输出文件大小已变化（预期 %@，当前 %@），为保护原文件已取消替换。", Display.bytes(expected), Display.bytes(actual))
        case .destinationNotWritable(let folder):
            return L10n.fmt("原文件所在文件夹「%@」不可写，请检查权限后重试。", folder)
        case .targetConflict(let name):
            return L10n.fmt("目标位置已存在同名文件「%@」，为避免误覆盖已取消替换。", name)
        case .stagingFailed(let detail):
            return L10n.fmt("准备替换文件失败，原文件未受影响：%@", detail)
        case .trashFailed(let detail):
            return L10n.fmt("无法将原文件移至废纸篓（当前卷可能不支持废纸篓或权限不足），已取消替换：%@", detail)
        case .finalizeFailed(let detail, let rolledBack):
            return rolledBack
                ? L10n.fmt("写入替换文件失败，已自动恢复原文件：%@", detail)
                : L10n.fmt("写入替换文件失败，原文件位于废纸篓中，请手动检查：%@", detail)
        }
    }
}

public enum SafeFileReplacer {
    /// Validates paths and computes the exact target URL without modifying the filesystem.
    /// Uses `URL` / POSIX UTF-8 filesystem representation and `fileResourceIdentifierKey`
    /// so non-ASCII, NFC/NFD, spaces, `%`, `#`, and case-insensitive volumes are handled safely.
    public static func preview(source sourceURL: URL, output outputURL: URL, expectedOutputBytes: Int64? = nil) throws -> FileReplacementPreview {
        let fm = FileManager.default
        if isSymbolicLink(sourceURL) { throw FileReplacementError.symlinkNotSupported(sourceURL.lastPathComponent) }
        if isSymbolicLink(outputURL) { throw FileReplacementError.symlinkNotSupported(outputURL.lastPathComponent) }

        let sourceValues = try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .fileResourceIdentifierKey])
        guard sourceValues?.isRegularFile == true, fm.fileExists(atPath: sourceURL.path) else {
            throw FileReplacementError.sourceMissing(sourceURL.lastPathComponent)
        }
        let outputValues = try? outputURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .fileResourceIdentifierKey])
        guard outputValues?.isRegularFile == true, fm.fileExists(atPath: outputURL.path) else {
            throw FileReplacementError.outputMissing(outputURL.lastPathComponent)
        }

        if refersToSameItem(sourceURL, sourceValues?.fileResourceIdentifier, outputURL, outputValues?.fileResourceIdentifier) {
            throw FileReplacementError.sameFile
        }

        let actualSize = Int64(outputValues?.fileSize ?? 0)
        guard actualSize > 0 else {
            throw FileReplacementError.outputEmpty(outputURL.lastPathComponent)
        }
        if let expectedOutputBytes, expectedOutputBytes > 0, actualSize != expectedOutputBytes {
            throw FileReplacementError.outputSizeMismatch(expected: expectedOutputBytes, actual: actualSize)
        }

        let sourceDir = sourceURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: sourceDir.path) else {
            throw FileReplacementError.destinationNotWritable(sourceDir.lastPathComponent)
        }

        let sourceExt = sourceURL.pathExtension
        let outputExt = outputURL.pathExtension
        let sameExtension = !sourceExt.isEmpty && sourceExt.lowercased() == outputExt.lowercased()
        let targetURL: URL
        if sameExtension {
            targetURL = sourceURL
        } else {
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            let targetName = outputExt.isEmpty ? stem : "\(stem).\(outputExt)"
            targetURL = sourceDir.appendingPathComponent(targetName, isDirectory: false)
        }

        let targetValues = try? targetURL.resourceValues(forKeys: [.fileResourceIdentifierKey])
        let outputAlreadyAtTarget = !sameExtension
            && refersToSameItem(outputURL, outputValues?.fileResourceIdentifier, targetURL, targetValues?.fileResourceIdentifier)

        if !sameExtension && !outputAlreadyAtTarget {
            // `attributesOfItem` detects regular files, directories, and even broken symlinks.
            if (try? fm.attributesOfItem(atPath: targetURL.path)) != nil {
                throw FileReplacementError.targetConflict(targetURL.lastPathComponent)
            }
        }

        return FileReplacementPreview(
            sourceURL: sourceURL,
            outputURL: outputURL,
            targetURL: targetURL,
            extensionChanged: !sameExtension,
            outputAlreadyAtTarget: outputAlreadyAtTarget
        )
    }

    /// Safely replaces `sourceURL` with `outputURL` using a two-phase protocol:
    /// 1. Stage `outputURL` into `sourceURL`'s directory first (instant rename on same volume, copy on cross-volume).
    /// 2. Move `sourceURL` to the macOS Trash (recoverable; never permanently deletes).
    /// 3. Atomically rename the staged file to `targetURL`, rolling back if step 3 fails.
    public static func replace(source sourceURL: URL, output outputURL: URL, expectedOutputBytes: Int64? = nil) throws -> FileReplacementResult {
        let plan = try preview(source: sourceURL, output: outputURL, expectedOutputBytes: expectedOutputBytes)
        let fm = FileManager.default

        if plan.outputAlreadyAtTarget {
            var trashed: NSURL?
            do {
                try fm.trashItem(at: plan.sourceURL, resultingItemURL: &trashed)
            } catch {
                throw FileReplacementError.trashFailed(error.localizedDescription)
            }
            return FileReplacementResult(
                finalURL: plan.targetURL,
                trashedOriginalURL: trashed as URL?,
                extensionChanged: plan.extensionChanged
            )
        }

        let sourceDir = plan.sourceURL.deletingLastPathComponent()
        let outputExt = plan.outputURL.pathExtension
        let stagingName = ".easycompressor-replace-\(UUID().uuidString)" + (outputExt.isEmpty ? "" : ".\(outputExt)")
        let stagingURL = sourceDir.appendingPathComponent(stagingName, isDirectory: false)
        let sameVolume = areOnSameVolume(plan.outputURL, sourceDir)

        // Phase 1: Stage output into source directory before touching the original file.
        do {
            if sameVolume {
                try fm.moveItem(at: plan.outputURL, to: stagingURL)
            } else {
                try fm.copyItem(at: plan.outputURL, to: stagingURL)
            }
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw FileReplacementError.stagingFailed(error.localizedDescription)
        }

        func rollbackStaging() {
            if sameVolume {
                try? fm.moveItem(at: stagingURL, to: plan.outputURL)
            } else {
                try? fm.removeItem(at: stagingURL)
            }
        }

        // Phase 2: Move original to macOS Trash so the user can always recover it.
        var trashed: NSURL?
        do {
            try fm.trashItem(at: plan.sourceURL, resultingItemURL: &trashed)
        } catch {
            rollbackStaging()
            throw FileReplacementError.trashFailed(error.localizedDescription)
        }

        // Phase 3: Atomic same-directory rename of staged output to target path.
        do {
            try fm.moveItem(at: stagingURL, to: plan.targetURL)
        } catch {
            var rolledBack = false
            if let trashedURL = trashed as URL? {
                if (try? fm.moveItem(at: trashedURL, to: plan.sourceURL)) != nil {
                    rolledBack = true
                }
            }
            rollbackStaging()
            throw FileReplacementError.finalizeFailed(error.localizedDescription, rolledBack: rolledBack)
        }

        // Phase 4: Remove cross-volume source output after target is safely in place.
        if !sameVolume {
            try? fm.removeItem(at: plan.outputURL)
        }

        return FileReplacementResult(
            finalURL: plan.targetURL,
            trashedOriginalURL: trashed as URL?,
            extensionChanged: plan.extensionChanged
        )
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    private static func refersToSameItem(_ lhs: URL, _ lhsID: Any?, _ rhs: URL, _ rhsID: Any?) -> Bool {
        if let a = lhsID as? NSObject, let b = rhsID as? NSObject {
            return a.isEqual(b)
        }
        let a = lhs.resolvingSymlinksInPath().standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let b = rhs.resolvingSymlinksInPath().standardizedFileURL.path.precomposedStringWithCanonicalMapping
        return a == b
    }

    private static func areOnSameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let a = (try? lhs.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject,
              let b = (try? rhs.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject else {
            return false
        }
        return a.isEqual(b)
    }
}
