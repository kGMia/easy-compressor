import Foundation

public struct PreflightInput: Sendable {
    public var id: UUID
    public var source: MediaInfo
    public var settings: TranscodeSettings
    public var folder: URL?
    public init(id: UUID, source: MediaInfo, settings: TranscodeSettings, folder: URL?) {
        self.id = id; self.source = source; self.settings = settings; self.folder = folder
    }
}

public struct PreflightEntry: Identifiable, Sendable {
    public var id: UUID
    public var source: URL
    public var folder: URL?
    public var outputSummary: String?
    public var issues: [String]
    public var canEncode: Bool { issues.isEmpty }
}

public enum BatchPreflight {
    /// Reads filesystem access and existing metadata only; no media decode or subprocess.
    public static func inspect(_ inputs: [PreflightInput], tools: EngineTools) async throws -> [PreflightEntry] {
        try await BackgroundWork.run {
            let fm = FileManager.default
            var results: [PreflightEntry] = []
            // A batch commonly shares its destination. Avoid repeating folder I/O.
            var folderIssues: [URL: String] = [:]
            var checkedFolders = Set<URL>()
            let toolsAccessible = [tools.ffmpeg, tools.ffprobe].allSatisfy { fm.isExecutableFile(atPath: $0.path) }
            for item in inputs {
                try Task.checkCancellation()
                var issues: [String] = []
                var summary: String?
                do {
                    try tools.validate(source: item.source, settings: item.settings)
                    let plan = try Planner.resolve(item.source, item.settings)
                    summary = "\(plan.width) × \(plan.height) · \(Display.fps(plan.fps)) fps · \(item.settings.codec.rawValue) · \(plan.bitDepth)-bit"
                } catch { issues.append(error.localizedDescription) }
                if !toolsAccessible { issues.append("引擎不可执行，请在设置中重新选择或下载。") }
                let source = item.source.url.resolvingSymlinksInPath()
                let regular = (try? source.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                if !regular || !fm.isReadableFile(atPath: source.path) { issues.append("源文件不存在或无法读取，请检查位置与访问权限。") }
                if let folder = item.folder?.standardizedFileURL {
                    if checkedFolders.insert(folder).inserted {
                        var isDirectory: ObjCBool = false
                        if !fm.fileExists(atPath: folder.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                            folderIssues[folder] = "输出文件夹不存在，请重新选择。"
                        } else if !fm.isWritableFile(atPath: folder.path) {
                            folderIssues[folder] = "输出文件夹不可写，请更换位置或检查权限。"
                        }
                    }
                    if let issue = folderIssues[folder] { issues.append(issue) }
                } else { issues.append("尚未选择输出文件夹。") }
                results.append(PreflightEntry(id: item.id, source: item.source.url, folder: item.folder, outputSummary: summary, issues: issues))
            }
            try Task.checkCancellation()
            return results
        }
    }
}

public enum BatchFailurePolicy: String, CaseIterable, Sendable {
    case continueQueue = "继续后续任务", stopQueue = "停止，保留剩余任务"
}
public enum BatchOutcome: Sendable, Equatable { case completed, failed, cancelled }
public enum BatchStopReason: Sendable, Equatable { case afterCurrent, failure, cancelled }

/// Batch membership is separate from persisted job status. An unstarted rerun keeps
/// its previous result, and can still be resumed even if that result was successful.
public struct BatchRunState: Sendable {
    public let ids: [UUID]
    public let failurePolicy: BatchFailurePolicy
    public private(set) var active: UUID?
    public private(set) var outcomes: [UUID: BatchOutcome] = [:]
    public private(set) var stopReason: BatchStopReason?
    private var cursor = 0
    public var remaining: [UUID] { Array(ids.dropFirst(cursor)) }
    public init(ids: [UUID], failurePolicy: BatchFailurePolicy) {
        var seen = Set<UUID>()
        self.ids = ids.filter { seen.insert($0).inserted }
        self.failurePolicy = failurePolicy
    }
    public mutating func stopAfterCurrent(_ enabled: Bool) {
        if enabled && stopReason == nil { stopReason = .afterCurrent }
        else if !enabled && stopReason == .afterCurrent { stopReason = nil }
    }
    public mutating func next() -> UUID? {
        guard active == nil, stopReason == nil, cursor < ids.count else { return nil }
        let id = ids[cursor]; cursor += 1; active = id
        return id
    }
    public mutating func finish(_ outcome: BatchOutcome) {
        guard let active else { return }
        outcomes[active] = outcome; self.active = nil
        if outcome == .cancelled { stopReason = .cancelled }
        else if outcome == .failed && failurePolicy == .stopQueue { stopReason = .failure }
    }
}

public enum FailureKind: String, Sendable {
    case storage = "存储空间", access = "文件访问", source = "源文件变化"
    case configuration = "设置或引擎兼容性", verification = "输出复核", other = "引擎处理"
    public static func classify(_ detail: String) -> Self {
        let message = detail.lowercased()
        func has(_ terms: [String]) -> Bool { terms.contains { message.contains($0) } }
        if has(["no space left", "空间不足", "disk full"]) { return .storage }
        if has(["源文件已变化", "源文件已被", "读取期间", "试编码期间源文件", "编码期间源文件"]) { return .source }
        if has(["复核失败", "校验失败", "未提交输出", "未保留", "未正确写入"]) { return .verification }
        if has(["permission denied", "operation not permitted", "不可写", "不可读取", "no such file", "未找到 ffmpeg"]) { return .access }
        if has(["编码器", "滤镜", "不支持", "参数", "请选择", "请切换", "必须", "超出范围", "unknown encoder", "unknown filter", "no such filter"]) { return .configuration }
        return .other
    }
    public var guidance: String {
        switch self {
        case .storage: "日志提示存储空间问题。清理空间或更换导出目录，再手动重试。"
        case .access: "检查源文件、引擎和导出目录是否可访问；外置磁盘需保持连接。"
        case .source: "等待源文件写入完成，再重新读取媒体信息后重试。"
        case .configuration: "检查当前编码、滤镜、轨道选择与引擎能力；调整设置后再转码。"
        case .verification: "输出参数未通过复核。查看具体字段，刷新源信息或调整对应设置后重试。"
        case .other: "请查看详细日志，检查素材与编码设置后手动重试；保留上次成功成片。"
        }
    }
}

public struct TrialFeedback: Sendable {
    public let samplesUseSegmentQuality: Bool
    public let headline: String
    public let detail: String
    public let lowerRatio: Double
    public let upperRatio: Double
    public static func make(source: MediaInfo, settings: TranscodeSettings, estimate: SizeEstimate) -> Self? {
        guard source.bytes > 0, estimate.lower >= 0, estimate.upper >= estimate.lower,
              let plan = try? Planner.resolve(source, settings) else { return nil }
        // Compare equivalent duration so trimming alone is not reported as codec savings.
        let baseline = Double(source.bytes) * plan.duration / source.duration
        guard baseline.isFinite, baseline > 0 else { return nil }
        let lower = Double(estimate.lower) / baseline, upper = Double(estimate.upper) / baseline
        let headline = lower >= 1 ? "体积可能不降反升" : upper >= 1 ? "体积收益尚不确定" : "估算有体积收益"
        let reference = plan.start > 0 || plan.duration < source.duration ? "按片段时长折算原文件" : "原文件"
        let range = String(format: "%.1f%%–%.1f%%", lower * 100, upper * 100)
        let overrides = settings.options.qualitySegments ?? []
        let samplesUseSegmentQuality = estimate.previews.contains { sample in
            guard let start = sample.sourceStart else { return false }
            let center = start + sample.output.duration / 2
            return overrides.contains { $0.start <= center && center < $0.end }
        }
        return Self(samplesUseSegmentQuality: samplesUseSegmentQuality,
                    headline: headline, detail: "估算为\(reference)的 \(range)。短片段和源码率波动会影响结果；体积不能说明画质，请先对比画面。",
                    lowerRatio: lower, upperRatio: upper)
    }
    public static func adjustedCRF(_ settings: TranscodeSettings, favorQuality: Bool) -> Double? {
        guard settings.usesCRF, settings.crf.isFinite, (0...settings.codec.maximumCRF).contains(settings.crf) else { return nil }
        let value = min(settings.codec.maximumCRF, max(0, settings.crf + (favorQuality ? -2 : 2)))
        return value == settings.crf ? nil : value
    }

    /// Calibrates the next VideoToolbox `-q:v` step using actual trial output size ratio
    /// without altering global default quality scales prior to real trial data.
    public static func adjustedVTQuality(_ settings: TranscodeSettings, favorQuality: Bool, feedback: TrialFeedback? = nil) -> Int? {
        guard settings.encoder == .hardware, !settings.usesBitrate, feedback?.samplesUseSegmentQuality != true,
              (1...100).contains(settings.vtQuality) else { return nil }
        let step: Int
        if let feedback {
            if favorQuality {
                step = feedback.upperRatio <= 0.35 ? 10 : feedback.lowerRatio >= 0.85 ? 4 : 6
            } else {
                step = feedback.lowerRatio >= 0.95 ? 10 : feedback.upperRatio <= 0.55 ? 4 : 6
            }
        } else {
            step = 6
        }
        let next = min(100, max(1, settings.vtQuality + (favorQuality ? step : -step)))
        return next == settings.vtQuality ? nil : next
    }
}
