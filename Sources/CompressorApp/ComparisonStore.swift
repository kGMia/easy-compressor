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

@Observable @MainActor
final class ComparisonStore {
    var request: ComparisonRequest?
    var activeReadID: UUID?
    @ObservationIgnored private var sessions: [UUID: ComparisonReadSession] = [:]
    var isReading: Bool { !sessions.isEmpty }
    @ObservationIgnored private(set) var trialPreview: TrialPreview?
    let previewRoot = FileManager.default.temporaryDirectory.appendingPathComponent("easycompressor-preview-\(UUID().uuidString)")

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

    func clearTrialPreview() {
        trialPreview = nil
        // Detach deletion of the old directory before another estimate creates its own folder.
        if let folders = try? FileManager.default.contentsOfDirectory(at: previewRoot, includingPropertiesForKeys: nil) {
            Task.detached(priority: .utility) { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        }
    }

    func cleanupPreviews() {
        clearTrialPreview()
        try? FileManager.default.removeItem(at: previewRoot)
    }
}
