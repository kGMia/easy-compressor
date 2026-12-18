import Foundation
import Observation
import CompressorCore

struct ComparisonRequest: Identifiable {
    let id = UUID()
    var title: String
    var assets: [ComparisonAsset]
}

struct ComparisonReadSession: Sendable {
    let id = UUID()
    let left = EncodingControl()
    let right = EncodingControl()
    func cancel() {
        left.cancel()
        right.cancel()
    }
}

struct TrialPreview {
    var jobID: UUID
    var settings: TranscodeSettings
    var source: MediaInfo
    var modifiedAt: Date?
    var sampling: EstimateSampling
    var estimate: SizeEstimate
}

struct TrialHistoryEntry: Identifiable, Equatable {
    let id = UUID()
    let jobID: UUID
    let source: MediaInfo
    let modifiedAt: Date?
    let createdAt: Date
    let settings: TranscodeSettings
    let sampling: EstimateSampling
    let estimate: SizeEstimate
    let feedback: TrialFeedback?

    var parameterSummary: String {
        var parts: [String] = [settings.codec.rawValue]
        if settings.usesBitrate {
            parts.append("\(settings.videoKbps) kb/s")
        } else if settings.encoder == .hardware {
            parts.append(L10n.fmt("硬件质量 %lld", settings.vtQuality))
        } else {
            parts.append("CRF \(Display.fps(settings.crf))")
        }
        let segCount = settings.options.qualitySegments?.count ?? 0
        if segCount > 0 {
            parts.append(L10n.fmt("%lld 段", segCount))
        }
        return parts.joined(separator: " · ")
    }

    var sizeRangeText: String {
        "\(Display.bytes(estimate.lower)) – \(Display.bytes(estimate.upper))"
    }

    var ratioRangeText: String? {
        guard let feedback else { return nil }
        return String(format: "%.1f%%–%.1f%%", feedback.lowerRatio * 100, feedback.upperRatio * 100)
    }

    static func == (lhs: TrialHistoryEntry, rhs: TrialHistoryEntry) -> Bool {
        lhs.id == rhs.id
    }
}

@Observable @MainActor
final class ComparisonStore {
    var request: ComparisonRequest?
    var activeReadID: UUID?
    @ObservationIgnored private var sessions: [UUID: ComparisonReadSession] = [:]
    var isReading: Bool { !sessions.isEmpty }
    @ObservationIgnored private(set) var trialPreview: TrialPreview?
    private(set) var trialHistory: [UUID: [TrialHistoryEntry]] = [:]
    let previewRoot = FileManager.default.temporaryDirectory.appendingPathComponent("easycompressor-preview-\(UUID().uuidString)")

    private static let maxHistoryPerJob = 6

    func beginRead() -> ComparisonReadSession {
        if let activeID = activeReadID { sessions[activeID]?.cancel() }
        let session = ComparisonReadSession()
        activeReadID = session.id
        sessions[session.id] = session
        return session
    }

    func finishRead(_ id: UUID) {
        sessions.removeValue(forKey: id)
        if activeReadID == id { activeReadID = nil }
    }

    func cancelReads() {
        for session in sessions.values { session.cancel() }
    }

    func isTrialCurrent(_ trial: TrialPreview, for job: Job) -> Bool {
        guard trial.jobID == job.id, trial.settings == job.settings, trial.source == job.source,
              let values = try? job.source.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, modified == trial.modifiedAt,
              let bytes = values.fileSize, Int64(bytes) == trial.source.bytes else { return false }
        return trial.estimate.previews.allSatisfy { FileManager.default.fileExists(atPath: $0.output.url.path) }
    }

    func hasTrialPreview(for job: Job) -> Bool {
        trialPreview?.jobID == job.id && trialPreview?.estimate.previews.isEmpty == false
    }

    func reusableTrial(for job: Job, sampling: EstimateSampling) -> TrialPreview? {
        guard let cached = trialPreview, cached.sampling == sampling, isTrialCurrent(cached, for: job) else { return nil }
        return cached
    }

    func trialFeedback(for job: Job, canShow: Bool) -> TrialFeedback? {
        guard canShow, let trialPreview, isTrialCurrent(trialPreview, for: job) else { return nil }
        return TrialFeedback.make(source: job.source, settings: job.settings, estimate: trialPreview.estimate)
    }

    func storeTrialPreview(jobID: UUID, settings: TranscodeSettings, source: MediaInfo, sampling: EstimateSampling, estimate: SizeEstimate) {
        guard !estimate.previews.isEmpty else { return }
        trialPreview = TrialPreview(
            jobID: jobID,
            settings: settings,
            source: source,
            modifiedAt: try? source.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
            sampling: sampling,
            estimate: estimate
        )
    }

    func recordTrialHistory(jobID: UUID, source: MediaInfo, settings: TranscodeSettings, sampling: EstimateSampling, estimate: SizeEstimate) {
        let feedback = TrialFeedback.make(source: source, settings: settings, estimate: estimate)
        let modifiedAt = try? source.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        // Only the active trial owns preview files. History retains numeric estimates.
        var summary = estimate
        summary.previews = []
        let entry = TrialHistoryEntry(
            jobID: jobID,
            source: source,
            modifiedAt: modifiedAt,
            createdAt: Date(),
            settings: settings,
            sampling: sampling,
            estimate: summary,
            feedback: feedback
        )
        var list = trialHistory[jobID] ?? []
        list.removeAll {
            $0.source != source || $0.modifiedAt != modifiedAt || ($0.settings == settings && $0.sampling == sampling)
        }
        list.insert(entry, at: 0)
        if list.count > Self.maxHistoryPerJob {
            list.removeLast(list.count - Self.maxHistoryPerJob)
        }
        trialHistory[jobID] = list
    }

    func history(for job: Job) -> [TrialHistoryEntry] {
        guard let entries = trialHistory[job.id], entries.first?.source == job.source else { return [] }
        return entries
    }

    func canRestore(_ entry: TrialHistoryEntry, for job: Job) -> Bool {
        guard history(for: job).contains(entry),
              let modified = entry.modifiedAt,
              let values = try? job.source.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let bytes = values.fileSize else { return false }
        return values.contentModificationDate == modified && Int64(bytes) == job.source.bytes
    }

    func clearHistory(for jobID: UUID) {
        trialHistory.removeValue(forKey: jobID)
    }

    func clearTrialPreview() {
        trialPreview = nil
        // Detach deletion of the old directory before another estimate creates its own folder.
        if let folders = try? FileManager.default.contentsOfDirectory(at: previewRoot, includingPropertiesForKeys: nil) {
            Task.detached(priority: .utility) { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        }
    }

    func cleanupPreviews() {
        clearTrialPreview()
        trialHistory.removeAll()
        try? FileManager.default.removeItem(at: previewRoot)
    }
}
