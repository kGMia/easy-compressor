import SwiftUI
import Observation
import CompressorCore
import UniformTypeIdentifiers

enum JobStatus: String, Codable, Sendable { case ready = "待处理", running = "转码中", paused = "已暂停", done = "已完成", failed = "失败", cancelled = "已取消" }

enum QueueFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case ready = "待处理"
    case done = "已完成"
    case failed = "失败"
    var id: Self { self }
    func matches(_ status: JobStatus) -> Bool {
        switch self {
        case .all: true
        case .ready: status == .ready
        case .done: status == .done
        case .failed: status == .failed
        }
    }
}

enum BatchApplyScope: String, CaseIterable, Identifiable, Sendable {
    case geometry = "尺寸规则"
    case frameRate = "帧率规则"
    case codec = "编码格式"
    case color = "色彩设置"
    case all = "全部设置"
    var id: Self { self }
}

struct Job: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var source: MediaInfo
    var settings = TranscodeSettings()
    var status: JobStatus = .ready
    var progress: Double = 0
    var statistics: EncodingProgress?
    var result: MediaInfo?
    var error: String?
    var estimate: SizeEstimate?
    var analysis: ContentAnalysis?
    var analysisError: String?
    var completedComparison: ComparisonAsset?
    var replacedOriginal: Bool = false
    enum CodingKeys: CodingKey { case id, source, settings, status, result, error, completedComparison, replacedOriginal }
    init(source: MediaInfo) {
        self.source = source
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        source = try c.decode(MediaInfo.self, forKey: .source)
        settings = try c.decodeIfPresent(TranscodeSettings.self, forKey: .settings) ?? TranscodeSettings()
        status = try c.decodeIfPresent(JobStatus.self, forKey: .status) ?? .ready
        result = try c.decodeIfPresent(MediaInfo.self, forKey: .result)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        completedComparison = try c.decodeIfPresent(ComparisonAsset.self, forKey: .completedComparison)
        replacedOriginal = try c.decodeIfPresent(Bool.self, forKey: .replacedOriginal) ?? false
    }
    var comparisonAsset: ComparisonAsset? {
        guard !replacedOriginal else { return nil }
        return completedComparison ?? result.map { ComparisonAsset(source: source, output: $0, sourceStart: nil, settings: nil) }
    }
}

/// Serial, atomic writes off the UI actor. A delayed older snapshot cannot replace a newer one.
private actor QueueWriter {
    private var latestRevision = 0
    func write(_ jobs: [Job], to url: URL, revision: Int) throws {
        guard revision > latestRevision else { return }
        latestRevision = revision
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(jobs).write(to: url, options: .atomic)
    }
}

struct PreflightReport: Identifiable {
    let id = UUID()
    let entries: [PreflightEntry]
    let preserveRemaining: Bool
    var readyIDs: [UUID] { entries.filter(\.canEncode).map(\.id) }
    var blockedIDs: Set<UUID> { Set(entries.filter { !$0.canEncode }.map(\.id)) }
}

struct SourceRecoveryRequest: Identifiable {
    let id = UUID()
    let jobID: UUID
    let original: MediaInfo
    let replacement: MediaInfo
    let comparison: ComparisonAsset?
    var canRelinkComparison: Bool {
        comparison?.source.url == original.url && comparison?.relocatingSource(to: replacement) != nil
    }
}

@Observable @MainActor
final class AppStore {
    let engine = EngineStore()
    let presetStore = PresetStore()
    let comparison = ComparisonStore()

    var jobs: [Job] = []
    var selectionIDs: Set<UUID> = []
    var selection: UUID? {
        get { jobs.first { selectionIDs.contains($0.id) }?.id }
        set { selectionIDs = newValue.map { [$0] } ?? [] }
    }
    var selectedJobs: [Job] { jobs.filter { selectionIDs.contains($0.id) } }
    var isMultipleSelection: Bool { selectedJobs.count > 1 }
    var selectionTitle: String { isMultipleSelection ? "已选 \(selectedJobs.count) 项" : "当前文件" }
    var selectionIssues: [(job: Job, message: String)] { selectedJobs.compactMap { job in validationMessage(job).map { (job, $0) } } }
    private var settingsUndo: [[UUID: TranscodeSettings]] = []
    private var settingsUndoToken: UUID?
    private var removedUndo: [[(index: Int, job: Job)]] = []
    var canUndoRemoval: Bool { !removedUndo.isEmpty }

    // Forwarded sub-store properties keep Observation tracking scoped to each sub-store.
    var tools: EngineTools? { engine.tools }
    var engineMessage: String { engine.message }
    var isConnectingEngine: Bool { engine.isConnecting }
    var isDownloadingEngine: Bool { engine.isDownloading }
    var engineDownloadProgress: PreparationProgress? { engine.downloadProgress }
    var engineDownloadError: String? { engine.downloadError }
    var filterCatalog: String { engine.filterCatalog }

    var error: String?
    var isImporting = false { didSet { synchronizeSystemActivity(); scheduleSystemImport() } }
    var importTotal = 0
    var importProcessed = 0
    var isClosing = false { didSet { synchronizeSystemActivity(); synchronizeDockProgress() } }
    var isBusy = false { didSet { synchronizeSystemActivity(); scheduleSystemImport() } }
    var activity = ""
    var outputFolder: URL?
    var exportLocation: ExportLocation = .source {
        didSet { UserDefaults.standard.set(exportLocation.rawValue, forKey: "exportLocation") }
    }
    var compressedSuffix = true {
        didSet { UserDefaults.standard.set(compressedSuffix, forKey: "compressedSuffix") }
    }
    var showExportSettings = false
    var isEncoding = false { didSet { synchronizeDockProgress() } }
    var isPaused = false { didSet { synchronizeSystemActivity(); synchronizeDockProgress() } }
    var preventIdleSleep = UserDefaults.standard.object(forKey: "preventIdleSleep") as? Bool ?? true {
        didSet { UserDefaults.standard.set(preventIdleSleep, forKey: "preventIdleSleep"); synchronizeSystemActivity() }
    }
    var notifyOnCompletion = UserDefaults.standard.object(forKey: "notifyOnCompletion") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(notifyOnCompletion, forKey: "notifyOnCompletion")
            if notifyOnCompletion { SystemFeedback.prepareNotifications() }
        }
    }
    @ObservationIgnored private var systemActivity: NSObjectProtocol?
    @ObservationIgnored private var pendingSystemURLs: [URL] = []
    @ObservationIgnored private var systemImportScheduled = false
    var preparationProgress: PreparationProgress?
    var preparationStartedAt: Date?
    var isAnalyzing = false
    var analysisTotal = 0
    var analysisProcessed = 0
    private var preparationID: UUID?
    var canPause: Bool { encodingControl != nil && !isCancelling }
    var isPreparing: Bool { !isEncoding && (isBusy || isImporting) && encodingControl != nil }
    var isCancelling = false
    private var batchRun: BatchRunState?
    private var pendingContinuation: [UUID] = []
    var runIDs: [UUID] { batchRun?.ids ?? [] }
    var runFinishedCount: Int { batchRun?.outcomes.count ?? 0 }
    var stopAfterCurrent: Bool { batchRun?.stopReason == .afterCurrent }
    var failurePolicy: BatchFailurePolicy = .continueQueue {
        didSet { UserDefaults.standard.set(failurePolicy.rawValue, forKey: "batchFailurePolicy") }
    }
    var remainingRunIDs: [UUID] {
        let existing = Set(jobs.map(\.id))
        return pendingContinuation.filter { existing.contains($0) }
    }
    private var runDurations: [UUID: Double] = [:]
    var activeJobID: UUID?
    private var encodingControl: EncodingControl?
    var activeJob: Job? { jobs.first { $0.id == activeJobID } }
    var exportDescription: String { exportLocation == .source ? "原文件所在文件夹" : outputFolder?.path ?? "尚未选择文件夹" }
    var queueProgress: Double {
        let total = runDurations.values.reduce(0, +)
        guard total > 0 else { return 0 }
        return jobs.reduce(0) { value, job in
            let outcome = batchRun?.outcomes[job.id]
            let fraction = outcome == .completed || outcome == .failed ? 1.0 : batchRun?.active == job.id ? job.progress : 0
            return value + (runDurations[job.id] ?? 0) * fraction
        } / total
    }
    func outputURL(for job: Job) -> URL? {
        guard let folder = exportLocation == .source ? job.source.url.deletingLastPathComponent() : outputFolder else { return nil }
        return ExportNaming.availableURL(source: job.source.url, folder: folder, container: job.settings.container, compressedSuffix: compressedSuffix)
    }
    var showInspector = true
    var search = ""
    var queueFilter: QueueFilter = .all
    var autoAnalyze = false {
        didSet { UserDefaults.standard.set(autoAnalyze, forKey: "autoAnalyze") }
    }
    var qualityRecommendationPreset: QualityRecommendationPreset = .balanced {
        didSet { UserDefaults.standard.set(qualityRecommendationPreset.rawValue, forKey: "qualityRecommendationPreset") }
    }
    var appLanguage: AppLanguage = L10n.loadSavedLanguage() {
        didSet { L10n.setLanguage(appLanguage) }
    }
    var presets: [SavedPreset] { presetStore.presets }
    var showPresets = false
    var presetNotice: String? {
        get { presetStore.notice }
        set { presetStore.notice = newValue }
    }
    var presetError: String? {
        get { presetStore.error }
        set { presetStore.error = newValue }
    }
    var canUndoPresets: Bool { presetStore.canUndo }
    var notice: String?
    var playhead: Double = 0
    struct TimelineSeek: Equatable {
        let id = UUID()
        let url: URL
        let time: Double
    }
    private(set) var timelineSeek: TimelineSeek?
    func seekSource(to time: Double) {
        guard let source = selected?.source, !previewingOutput, !isBusy, time.isFinite else { return }
        timelineSeek = TimelineSeek(url: source.url, time: time)
    }
    var previewingOutput = false
    var comparisonRequest: ComparisonRequest? {
        get { comparison.request }
        set { comparison.request = newValue; scheduleSystemImport() }
    }
    var preflightReport: PreflightReport? { didSet { scheduleSystemImport() } }
    var sourceRecoveryRequest: SourceRecoveryRequest? { didSet { scheduleSystemImport() } }
    var activeComparisonReadID: UUID? { comparison.activeReadID }
    var isReadingComparison: Bool { comparison.isReading }
    var canUndoSettings: Bool { !settingsUndo.isEmpty }
    var completedBytesSaved: Int64 { jobs.reduce(0) { total, job in total + (job.result.map { max(0, job.source.bytes - $0.bytes) } ?? 0) } }
    private var task: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private let stateURL: URL
    private let queueWriter = QueueWriter()
    private var saveTask: Task<Void, Never>?
    private var saveRevision = 0
    private struct CachedJobPlan {
        let source: MediaInfo
        let settings: TranscodeSettings
        let toolsSignature: String
        let plan: ResolvedPlan?
        let validationError: String?
    }
    @ObservationIgnored private var planCache: [UUID: CachedJobPlan] = [:]
    var selected: Job? { jobs.first { $0.id == selection } }
    var readyCount: Int { jobs.filter { $0.status != .done && $0.status != .running }.count }
    var visibleJobs: [Job] { jobs.filter { queueFilter.matches($0.status) && (search.isEmpty || $0.source.url.lastPathComponent.localizedCaseInsensitiveContains(search)) } }

    init() {
        stateURL = URL.applicationSupportDirectory.appendingPathComponent("Compressor/queue.json")
        // Keep preferences when moving from the original app identity to EasyCompressor.
        let defaults = UserDefaults.standard
        failurePolicy = defaults.string(forKey: "batchFailurePolicy").flatMap(BatchFailurePolicy.init(rawValue:)) ?? .continueQueue
        autoAnalyze = defaults.bool(forKey: "autoAnalyze")
        qualityRecommendationPreset = defaults.string(forKey: "qualityRecommendationPreset").flatMap(QualityRecommendationPreset.init(rawValue:)) ?? .balanced
        appLanguage = L10n.loadSavedLanguage()
        if Bundle.main.bundleIdentifier == "studio.local.EasyCompressor", !defaults.bool(forKey: "didMigrateCompressorPreferences") {
            let legacy = defaults.persistentDomain(forName: "studio.local.Compressor") ?? [:]
            for key in ["outputFolder", "exportLocation", "compressedSuffix", "engineFolder", "savedPresets", "presetLibraryV1", "presetLibraryV2"] where defaults.object(forKey: key) == nil {
                if let value = legacy[key] { defaults.set(value, forKey: key) }
            }
            defaults.set(true, forKey: "didMigrateCompressorPreferences")
        }
        if let data = try? Data(contentsOf: stateURL), let saved = try? JSONDecoder().decode([Job].self, from: data) {
            jobs = saved.map { job in var j = job; if j.status == .running || j.status == .paused { j.status = .ready }; return j }
            selection = jobs.first?.id
        }
        if let path = UserDefaults.standard.string(forKey: "outputFolder") { outputFolder = URL(fileURLWithPath: path) }
        exportLocation = UserDefaults.standard.string(forKey: "exportLocation").flatMap(ExportLocation.init(rawValue:)) ?? (outputFolder == nil ? .source : .folder)
        if UserDefaults.standard.object(forKey: "compressedSuffix") != nil { compressedSuffix = UserDefaults.standard.bool(forKey: "compressedSuffix") }
        if let presetLoadError = presetStore.loadInitial() {
            self.error = presetLoadError
        }
    }

    func connect(force: Bool = false) async {
        await engine.connect(
            force: force,
            isClosing: isClosing,
            onBeforeReset: { [weak self] in
                self?.clearTrialPreview()
                self?.planCache.removeAll()
            },
            onAfterConnect: { [weak self] in
                self?.planCache.removeAll()
                self?.scheduleSystemImport()
            }
        )
    }
    func downloadEngine() {
        engine.download(
            canStart: !isBusy && !isImporting && !isClosing,
            isClosing: { [weak self] in self?.isClosing ?? true },
            onNotice: { [weak self] message in self?.notice = message },
            onActivated: { [weak self] in self?.planCache.removeAll() },
            onFinished: { [weak self] in self?.scheduleSystemImport() }
        )
    }
    func cancelEngineDownload() { engine.cancelDownload() }
    private func synchronizeSystemActivity() {
        // Release on pause, completion, failure and shutdown. Display sleep is unaffected.
        let running = (isBusy || isImporting) && !isPaused && !isClosing
        if let systemActivity { ProcessInfo.processInfo.endActivity(systemActivity); self.systemActivity = nil }
        if running {
            var options: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep]
            if preventIdleSleep { options.insert(.idleSystemSleepDisabled) }
            systemActivity = ProcessInfo.processInfo.beginActivity(options: options, reason: "处理用户的视频转码任务")
        }
    }
    private func synchronizeDockProgress() {
        SystemFeedback.updateDockProgress(active: isEncoding && !isClosing, progress: queueProgress, paused: isPaused)
    }
    func openFromSystem(_ urls: [URL]) {
        guard !isClosing else { return }
        var known = Set(pendingSystemURLs)
        for url in urls where url.isFileURL {
            let url = url.standardizedFileURL
            if known.insert(url).inserted { pendingSystemURLs.append(url) }
        }
        guard !pendingSystemURLs.isEmpty else { return }
        if !canStartWork { notice = "已接收 \(pendingSystemURLs.count) 个文件，当前操作结束且引擎就绪后导入" }
        scheduleSystemImport()
    }
    private func scheduleSystemImport() {
        guard !pendingSystemURLs.isEmpty, !systemImportScheduled else { return }
        systemImportScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.systemImportScheduled = false
            guard self.canStartWork, self.importTask == nil else { return }
            let urls = self.pendingSystemURLs; self.pendingSystemURLs = []
            self.beginImport(urls)
        }
    }
    func save() {
        saveRevision += 1
        let revision = saveRevision
        saveTask?.cancel()
        saveTask = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            _ = await persistQueue(revision: revision)
            if revision == saveRevision { saveTask = nil }
        }
    }
    func flushQueue() async -> Bool {
        saveTask?.cancel(); saveTask = nil; saveRevision += 1
        return await persistQueue(revision: saveRevision)
    }
    private func persistQueue(revision: Int) async -> Bool {
        do {
            try await queueWriter.write(jobs, to: stateURL, revision: revision)
            return true
        } catch {
            if revision == saveRevision { self.error = "队列保存失败，当前修改仍保留在窗口中：\(error.localizedDescription)" }
            return false
        }
    }
    func isMixed<Value: Equatable>(_ path: KeyPath<TranscodeSettings, Value>) -> Bool {
        guard let first = selectedJobs.first?.settings[keyPath: path] else { return false }
        return selectedJobs.dropFirst().contains { $0.settings[keyPath: path] != first }
    }
    func field<Value: Equatable>(_ path: WritableKeyPath<TranscodeSettings, Value>) -> Binding<Value> {
        Binding(get: { (self.selected?.settings ?? TranscodeSettings())[keyPath: path] }, set: { value in
            self.change { $0[keyPath: path] = value }
        })
    }
    func setField<Value>(_ path: WritableKeyPath<TranscodeSettings, Value>, value: Value, editToken: UUID) {
        edit(ids: selectionIDs, token: editToken) { settings, _ in settings[keyPath: path] = value }
    }
    func enumField<Value: Hashable>(_ path: WritableKeyPath<TranscodeSettings, Value>) -> Binding<Value?> {
        Binding(get: { self.isMixed(path) ? nil : (self.selected?.settings ?? TranscodeSettings())[keyPath: path] }, set: { value in
            if let value { self.change { $0[keyPath: path] = value } }
        })
    }
    func edit(ids: Set<UUID>, token: UUID? = nil, _ update: (inout TranscodeSettings, MediaInfo) -> Void) {
        guard !isBusy, !isClosing, comparisonRequest == nil else { return }
        var previous: [UUID: TranscodeSettings] = [:]
        for i in jobs.indices where ids.contains(jobs[i].id) {
            var value = jobs[i].settings
            update(&value, jobs[i].source)
            guard value != jobs[i].settings else { continue }
            previous[jobs[i].id] = jobs[i].settings
            jobs[i].settings = value; resetResult(i)
        }
        if !previous.isEmpty {
            if let token, token == settingsUndoToken, !settingsUndo.isEmpty {
                for (id, value) in previous where settingsUndo[settingsUndo.count - 1][id] == nil { settingsUndo[settingsUndo.count - 1][id] = value }
            } else { settingsUndo.append(previous) }
            settingsUndoToken = token
            if settingsUndo.count > 50 { settingsUndo.removeFirst() }
            notice = "已同步修改 \(previous.count) 项 · 其他设置各自保留"; save()
        }
    }
    private func resetResult(_ index: Int) {
        // Keep the last completed file available for comparison while editing the next plan.
        jobs[index].completedComparison = jobs[index].comparisonAsset
        if comparison.trialPreview?.jobID == jobs[index].id { clearTrialPreview() }
        jobs[index].estimate = nil; jobs[index].error = nil; jobs[index].result = nil
        jobs[index].replacedOriginal = false
        jobs[index].statistics = nil; jobs[index].progress = 0; jobs[index].status = .ready
    }
    func change(_ update: (inout TranscodeSettings) -> Void) {
        edit(ids: selectionIDs) { settings, _ in update(&settings) }
    }
    func applyToAll(_ scope: BatchApplyScope) {
        guard let selected else { return }
        let reference = selected.settings
        edit(ids: Set(jobs.filter { $0.status != .done }.map(\.id))) { value, _ in
            switch scope {
            case .geometry:
                value.sizeRule = reference.sizeRule; value.scale = reference.scale; value.longEdge = reference.longEdge; value.threshold = reference.threshold; value.scaling = reference.scaling
            case .frameRate:
                value.fpsRule = reference.fpsRule; value.fpsScale = reference.fpsScale; value.maxFPS = reference.maxFPS
            case .codec:
                value.codec = reference.codec
            case .color:
                value.options.bitDepth = reference.options.bitDepth; value.options.hdrMode = reference.options.hdrMode; value.options.toneMap = reference.options.toneMap; value.options.sdrWhiteNits = reference.options.sdrWhiteNits
            case .all:
                let segments = value.options.qualitySegments
                value = reference
                value.options.qualitySegments = segments
                value.options.allowDynamicHDRLoss = false
            }
        }
        notice = "已将参考文件的\(scope.rawValue)套用到所有待处理项"
    }
    func undoSettings() {
        guard !isBusy, !isClosing, comparisonRequest == nil, let previous = settingsUndo.popLast() else { return }
        settingsUndoToken = nil
        var count = 0
        for i in jobs.indices { if let value = previous[jobs[i].id] { jobs[i].settings = value; resetResult(i); count += 1 } }
        notice = "已撤销上次设置操作（\(count) 项）"; save()
    }
    func applyPreset(_ preset: BuiltinPreset) {
        edit(ids: selectionIDs) { settings, source in preset.apply(to: &settings, source: source) }
        notice = "已向所选文件应用\(preset.rawValue) · 可整组撤销"
    }
    func applyRecommended(includeAnalysis: Bool = false) {
        let encoders = tools?.encoders
        let preset = qualityRecommendationPreset
        var analyses: [URL: ContentAnalysis] = [:]
        for job in selectedJobs { if let analysis = job.analysis { analyses[job.source.url] = analysis } }
        edit(ids: selectionIDs) { settings, source in
            Recommendation.apply(to: &settings, source: source, analysis: analyses[source.url],
                                 includeGeometrySuggestions: includeAnalysis, availableEncoders: encoders,
                                 qualityPreset: preset)
        }
        notice = includeAnalysis ? "已采用编码与现有采样建议 · 请比较画质，可整组撤销" : "已更新推荐编码、质量与色彩 · 保留剪辑、尺寸和帧率，可整组撤销；不兼容项请查看参数提示"
    }
    func recommendSelectedQuality() {
        let preset = qualityRecommendationPreset
        let eligible = selectedJobs.filter { $0.settings.usesCRF }
        guard !eligible.isEmpty else { return }
        let analyses = Dictionary(eligible.compactMap { job in job.analysis.map { (job.source.url, $0) } }, uniquingKeysWith: { first, _ in first })
        edit(ids: Set(eligible.map(\.id))) { settings, source in
            settings.crf = Planner.recommend(source, settings: settings, analysis: analyses[source.url], preset: preset).crf
        }
        notice = L10n.fmt("已按各文件及现有采样更新 CRF（%@） · 可整组撤销", L10n.tr(preset.rawValue))
    }
    func detectQualitySegments() {
        guard canStartWork, let tools, selectedJobs.count == 1, let job = selected else { return }
        let control = EncodingControl(); encodingControl = control
        isBusy = true; isPaused = false; isCancelling = false
        preparationStartedAt = Date()
        preparationProgress = .init(fraction: 0, message: "准备扫描画面复杂度")
        activity = "自动识别分段 · \(job.source.url.lastPathComponent)"
        let report = preparationReporter(control)
        task = Task {
            var detected: [QualitySegment]?
            var failureMessage: String?
            do {
                let refreshed = try await Probe.inspect(job.source.url, tools: tools, control: control, reuseRecent: true)
                try await control.waitUntilResumed()
                if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    jobs[i].source = refreshed
                }
                detected = try await ContentAnalyzer.detectQualitySegments(for: refreshed, settings: job.settings, tools: tools, control: control, progress: report)
            } catch is CancellationError {
                notice = "已取消自动分段识别"
            } catch {
                failureMessage = error.localizedDescription
            }
            isBusy = false; isCancelling = false; activity = ""; task = nil; finishPreparation()
            if let failureMessage {
                self.error = failureMessage
                return
            }
            guard !Task.isCancelled, let segments = detected, !isClosing else { return }
            if segments.isEmpty {
                notice = "画面复杂度分布较均匀，无需额外分段覆盖（建议保持全局质量）"
            } else {
                edit(ids: [job.id]) { settings, _ in
                    settings.options.qualitySegments = segments
                }
                notice = "已自动识别 \(segments.count) 个差异化质量分段 · 可手动微调或整组撤销"
            }
        }
    }

    // MARK: - Presets (delegated to PresetStore)
    private var canMutatePresets: Bool { !isBusy && !isImporting }
    func savePreset(name: String) {
        guard let selected else { return }
        presetStore.save(name: name, settings: selected.settings, canMutate: canMutatePresets)
    }
    func renamePreset(_ id: UUID, name: String) { presetStore.rename(id, name: name, canMutate: canMutatePresets) }
    func duplicatePreset(_ id: UUID) { presetStore.duplicate(id, canMutate: canMutatePresets) }
    func updatePreset(_ id: UUID) {
        guard let selected else { return }
        presetStore.update(id, with: selected.settings, canMutate: canMutatePresets)
    }
    @discardableResult
    func restorePreset(_ id: UUID, revision: Int) -> Bool {
        presetStore.restore(id, revision: revision, canMutate: canMutatePresets)
    }
    func deletePreset(_ id: UUID) { presetStore.delete(id, canMutate: canMutatePresets) }
    func undoPresetChange() { presetStore.undo(canMutate: canMutatePresets) }
    func importPresets() { presetStore.importFromPanel(canMutate: canMutatePresets) }
    func exportPresets(_ values: [SavedPreset]) { presetStore.exportToPanel(values, canMutate: canMutatePresets) }
    func applySavedPreset(_ preset: SavedPreset, scope: PresetScope = .all) {
        guard canMutatePresets else { return }
        change { current in scope.apply(preset, to: &current) }
        notice = "已应用\(preset.name) · \(scope.rawValue) · 可整组撤销"
    }

    func duplicateSelection() {
        guard !isBusy, !isClosing, comparisonRequest == nil else { return }
        let copies = selectedJobs.map { job in
            var copy = job; copy.id = UUID(); copy.status = .ready; copy.progress = 0; copy.statistics = nil; copy.result = nil; copy.replacedOriginal = false; copy.completedComparison = nil; copy.estimate = nil; copy.error = nil; return copy
        }
        jobs.append(contentsOf: copies); selectionIDs = Set(copies.map(\.id)); save()
    }
    var canReorderQueue: Bool {
        !isBusy && !isImporting && !isClosing && comparisonRequest == nil && queueFilter == .all && search.isEmpty
    }
    func moveSelection(_ offset: Int) {
        guard !isBusy, !isClosing, comparisonRequest == nil else { return }
        if offset < 0 {
            for i in jobs.indices.dropFirst() where selectionIDs.contains(jobs[i].id) && !selectionIDs.contains(jobs[i - 1].id) { jobs.swapAt(i, i - 1) }
        } else if jobs.count > 1 {
            for i in (0..<(jobs.count - 1)).reversed() where selectionIDs.contains(jobs[i].id) && !selectionIDs.contains(jobs[i + 1].id) { jobs.swapAt(i, i + 1) }
        }
        save()
    }
    func reorderJobs(ids: Set<UUID>, toIndex targetIndex: Int) {
        guard canReorderQueue, !ids.isEmpty else { return }
        let clampedTarget = min(max(0, targetIndex), jobs.count)
        let moving = jobs.filter { ids.contains($0.id) }
        guard !moving.isEmpty else { return }
        let removedBefore = jobs.prefix(clampedTarget).filter { ids.contains($0.id) }.count
        var remaining = jobs.filter { !ids.contains($0.id) }
        let insertion = min(max(0, clampedTarget - removedBefore), remaining.count)
        remaining.insert(contentsOf: moving, at: insertion)
        guard remaining.map(\.id) != jobs.map(\.id) else { return }
        jobs = remaining
        selectionIDs = ids
        save()
    }
    func pruneSelection() { selectionIDs.formIntersection(Set(visibleJobs.map(\.id))) }
    func selectAllVisible() { selectionIDs = Set(visibleJobs.map(\.id)) }
    func clearCompleted() { remove(ids: Set(jobs.filter { $0.status == .done }.map(\.id))) }
    private func remove(ids: Set<UUID>) {
        guard !isBusy, !isImporting, !isClosing, comparisonRequest == nil, !ids.isEmpty else { return }
        let removed = jobs.enumerated().filter { ids.contains($0.element.id) }.map { (index: $0.offset, job: $0.element) }
        guard !removed.isEmpty else { return }
        if let trialPreview = comparison.trialPreview, ids.contains(trialPreview.jobID) { clearTrialPreview() }
        for item in removed { comparison.clearHistory(for: item.job.id) }
        removedUndo.append(removed); if removedUndo.count > 30 { removedUndo.removeFirst() }
        jobs.removeAll { ids.contains($0.id) }; selectionIDs.subtract(ids)
        if selectionIDs.isEmpty, !visibleJobs.isEmpty { selection = visibleJobs[min(removed[0].index, visibleJobs.count - 1)].id }
        notice = "已从队列移除 \(removed.count) 项，源文件未删除 · 可撤销"; save()
    }
    func undoRemoval() {
        guard !isBusy, !isImporting, !isClosing, comparisonRequest == nil, let removed = removedUndo.popLast() else { return }
        for entry in removed.sorted(by: { $0.index < $1.index }) where !jobs.contains(where: { $0.id == entry.job.id }) {
            jobs.insert(entry.job, at: min(entry.index, jobs.count))
        }
        search = ""; queueFilter = .all; selectionIDs = Set(removed.map { $0.job.id })
        notice = "已恢复 \(removed.count) 项"; save()
    }
    private var toolsSignature: String {
        guard let tools else { return "none" }
        return "\(tools.ffmpeg.path)|\(tools.encoders.count)|\(tools.filters.count)|\(tools.encoderOptions.count)|\(tools.hwaccels.count)"
    }
    private func cachedEvaluation(for job: Job) -> CachedJobPlan {
        let signature = toolsSignature
        if let cached = planCache[job.id], cached.toolsSignature == signature,
           cached.source == job.source, cached.settings == job.settings {
            return cached
        }
        let plan = try? Planner.resolve(job.source, job.settings)
        var validationError: String? = nil
        do {
            if let tools { try tools.validate(source: job.source, settings: job.settings) }
            else if plan == nil { _ = try Planner.resolve(job.source, job.settings) }
        } catch { validationError = error.localizedDescription }
        let entry = CachedJobPlan(source: job.source, settings: job.settings, toolsSignature: signature, plan: plan, validationError: validationError)
        if planCache.count > 512 { planCache.removeAll() }
        planCache[job.id] = entry
        return entry
    }
    func resolvedPlan(for job: Job) -> ResolvedPlan? { cachedEvaluation(for: job).plan }
    func validationMessage(_ job: Job) -> String? { cachedEvaluation(for: job).validationError }
    func refreshSelectedMetadata() {
        guard let id = selected?.id else { return }
        refreshMetadata(id: id)
    }
    func refreshMetadata(id: UUID) {
        guard canStartWork, let tools,
              let job = jobs.first(where: { $0.id == id }) else { return }
        let control = EncodingControl(); encodingControl = control
        isPaused = false; preparationStartedAt = Date()
        preparationProgress = .init(fraction: 0, message: "读取流信息与色彩参数")
        isBusy = true; activity = "重新读取媒体信息…"
        task = Task {
            defer { isBusy = false; isCancelling = false; activity = ""; task = nil; finishPreparation() }
            do {
                let media = try await Probe.inspect(job.source.url, tools: tools, control: control)
                try await control.waitUntilResumed()
                if comparison.trialPreview?.jobID == job.id { clearTrialPreview() }
                comparison.clearHistory(for: job.id)
                if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    if jobs[i].source != media { resetResult(i) }
                    jobs[i].source = media; jobs[i].estimate = nil; jobs[i].analysis = nil; jobs[i].analysisError = nil
                }; save()
                notice = "已刷新 \(job.source.url.lastPathComponent) 的媒体信息，可检查设置后重试"
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    func relocateSelectedSource() {
        guard selectedJobs.count == 1, let id = selected?.id else { return }
        relocateSource(id: id)
    }
    func relocateSource(id: UUID) {
        guard canStartWork, let tools, let job = jobs.first(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .data]
        panel.title = "重新定位原文件"; panel.prompt = "读取文件"
        panel.message = "选择「\(job.source.url.lastPathComponent)」的新位置，读取后可核对参数。"
        panel.directoryURL = job.source.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url, canStartWork else { return }
        let control = EncodingControl(); encodingControl = control
        isPaused = false; isCancelling = false; preparationStartedAt = Date()
        preparationProgress = .init(fraction: 0, message: "读取所选文件")
        isBusy = true; activity = "读取原文件的新位置…"
        task = Task {
            defer { isBusy = false; isCancelling = false; activity = ""; task = nil; finishPreparation() }
            do {
                let media = try await Probe.inspect(url, tools: tools, control: control)
                try await control.waitUntilResumed()
                guard !isClosing, jobs.contains(where: { $0.id == job.id && $0.source == job.source }) else { return }
                sourceRecoveryRequest = SourceRecoveryRequest(jobID: job.id, original: job.source,
                    replacement: media, comparison: job.comparisonAsset)
            } catch is CancellationError { notice = "已取消重新定位" }
            catch { self.error = error.localizedDescription }
        }
    }
    func confirmSourceRecovery(_ request: SourceRecoveryRequest, relinkComparison: Bool) {
        guard sourceRecoveryRequest?.id == request.id, !isBusy, !isImporting, !isClosing else { return }
        guard let index = jobs.firstIndex(where: { $0.id == request.jobID }), jobs[index].source == request.original else {
            sourceRecoveryRequest = nil; error = "任务已变化，请重新选择原文件。"; return
        }
        resetResult(index)
        comparison.clearHistory(for: request.jobID)
        jobs[index].source = request.replacement
        jobs[index].analysis = nil; jobs[index].analysisError = nil
        if relinkComparison, request.canRelinkComparison {
            jobs[index].completedComparison = request.comparison?.relocatingSource(to: request.replacement)
        }
        playhead = 0
        sourceRecoveryRequest = nil
        search = ""; queueFilter = .all; selection = request.jobID
        notice = "已更新原文件位置 · 编码设置保留，请检查剪切范围与轨道选择"
        save()
    }
    func importFiles() {
        guard canStartWork else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .data]
        panel.message = "添加视频；每个文件会单独解析并应用相对规则。"
        if panel.runModal() == .OK { beginImport(panel.urls) }
    }
    func beginImport(_ urls: [URL]) {
        guard importTask == nil, canStartWork else { return }
        importTask = Task { await add(urls); importTask = nil; scheduleSystemImport() }
    }
    func add(_ urls: [URL]) async {
        guard let tools, !isBusy, !isImporting, !isClosing, !Task.isCancelled else { return }
        let control = EncodingControl(); encodingControl = control
        isPaused = false; isCancelling = false
        isImporting = true; defer { isImporting = false; isCancelling = false; activity = ""; finishPreparation() }
        var failures: [String] = []
        let inputs = urls.filter(\.isFileURL)
        importTotal = inputs.count; importProcessed = 0
        let initialCount = jobs.count
        var known = Set(jobs.map { $0.source.url.standardizedFileURL })
        var skipped = 0
        for (offset, url) in inputs.enumerated() {
            if Task.isCancelled { break }
            defer { importProcessed += 1 }
            do {
                if known.contains(url.standardizedFileURL) { skipped += 1; continue }
                preparationStartedAt = Date(); activity = "读取 \(offset + 1)/\(inputs.count) · \(url.lastPathComponent)"
                preparationProgress = .init(fraction: 0, message: "读取媒体信息")
                let report = preparationReporter(control)
                let info = try await Probe.inspect(url, tools: tools, control: control, reuseRecent: true)
                try await control.waitUntilResumed()
                let job = Job(source: info); jobs.append(job); if selection == nil { selection = job.id }
                known.insert(url.standardizedFileURL); save()
                if autoAnalyze {
                    activity = "分析 \(offset + 1)/\(inputs.count) · \(url.lastPathComponent)"
                    do {
                        let analysis = try await ContentAnalyzer.analyze(info, tools: tools, control: control, progress: report)
                        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].analysis = analysis }
                    } catch is CancellationError { break }
                    catch {
                        failures.append("\(url.lastPathComponent) 已导入，但分析失败：\(error.localizedDescription)")
                        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].analysisError = error.localizedDescription }
                    }
                }
            } catch is CancellationError { break }
            catch { failures.append("\(url.lastPathComponent)：\(error.localizedDescription)") }
        }
        notice = "\(Task.isCancelled ? "导入已取消" : "导入完成") · 新增 \(jobs.count - initialCount) 项 · 跳过重复 \(skipped) 项"
        save(); if !failures.isEmpty { error = failures.joined(separator: "\n\n") }
    }
    func chooseOutput() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "选择输出目录"
        if panel.runModal() == .OK { outputFolder = panel.url; exportLocation = .folder; UserDefaults.standard.set(panel.url?.path, forKey: "outputFolder") }
    }
    func chooseEngine() {
        engine.chooseDirectory(canChoose: !isBusy && !isImporting && !isClosing) { [weak self] in
            Task { await self?.connect(force: true) }
        }
    }
    func removeSelection() { remove(ids: selectionIDs) }
    func cancel() {
        if isReadingComparison { cancelComparisonReads() }
        importTask?.cancel()
        guard isBusy || isImporting else { return }
        isCancelling = true; isPaused = false
        encodingControl?.cancel(); task?.cancel(); importTask?.cancel(); activity = "正在取消…"
    }
    func togglePause() {
        guard canPause, let encodingControl else { return }
        guard encodingControl.setPaused(!isPaused) else { error = "未能切换暂停状态，请重试。"; return }
        isPaused.toggle()
        if isEncoding, let i = jobs.firstIndex(where: { $0.id == activeJobID }), [.running, .paused].contains(jobs[i].status) {
            jobs[i].status = isPaused ? .paused : .running
        }
    }
    func start() {
        if canPause && isPaused { togglePause(); return }
        start(ids: jobs.filter { $0.status != .done }.map(\.id))
    }
    func startSelected() { start(ids: selectedJobs.map(\.id)) }
    func toggleStopAfterCurrent() {
        guard isEncoding, !isCancelling else { return }
        let enabled = !stopAfterCurrent
        batchRun?.stopAfterCurrent(enabled)
    }
    func continueRemaining() { start(ids: remainingRunIDs) }
    func dismissRemaining() { guard !isBusy else { return }; pendingContinuation = [] }
    var failedCount: Int { jobs.filter { $0.status == .failed }.count }
    var retryableSelectionCount: Int { selectedJobs.filter { [.failed, .cancelled].contains($0.status) }.count }
    var canStartWork: Bool { !isBusy && !isImporting && !isClosing && comparisonRequest == nil && preflightReport == nil && sourceRecoveryRequest == nil && tools != nil }
    func retryFailed() { start(ids: jobs.filter { $0.status == .failed }.map(\.id), preserveRemaining: true) }
    func retrySelection() { retry(ids: selectionIDs) }
    func retry(ids: Set<UUID>) {
        start(ids: jobs.filter { ids.contains($0.id) && [.failed, .cancelled].contains($0.status) }.map(\.id), preserveRemaining: true)
    }
    private func start(ids: [UUID], preserveRemaining: Bool = false) {
        guard canStartWork, !ids.isEmpty else { return }
        if exportLocation == .folder && outputFolder == nil { chooseOutput() }
        guard exportLocation == .source || outputFolder != nil else { return }
        preflight(ids: ids, startWhenValid: true, preserveRemaining: preserveRemaining)
    }
    func checkSelectedBeforeEncoding() {
        preflight(ids: selectedJobs.map(\.id), startWhenValid: false, preserveRemaining: false)
    }
    func startPreflightReady(_ report: PreflightReport) {
        guard preflightReport?.id == report.id, !isClosing else { return }
        preflightReport = nil
        // Recheck current settings and access; never treat a displayed report as a lock.
        start(ids: report.readyIDs, preserveRemaining: report.preserveRemaining)
    }
    func selectPreflightIssues(_ report: PreflightReport) {
        guard preflightReport?.id == report.id, !isClosing else { return }
        preflightReport = nil; search = ""; queueFilter = .all
        selectionIDs = report.blockedIDs.intersection(Set(jobs.map(\.id)))
    }
    private func preflight(ids: [UUID], startWhenValid: Bool, preserveRemaining: Bool) {
        guard canStartWork, let tools else { return }
        let idSet = Set(ids)
        let inputs = jobs.filter { idSet.contains($0.id) }.map { job in
            PreflightInput(id: job.id, source: job.source, settings: job.settings,
                           folder: exportLocation == .source ? job.source.url.deletingLastPathComponent() : outputFolder)
        }
        guard !inputs.isEmpty else { return }
        isBusy = true; isCancelling = false; activity = "检查 \(inputs.count) 项转码任务…"
        task = Task {
            var report: PreflightReport?
            do {
                report = PreflightReport(entries: try await BatchPreflight.inspect(inputs, tools: tools), preserveRemaining: preserveRemaining)
            } catch is CancellationError { notice = "已取消转码检查" }
            catch { self.error = error.localizedDescription }
            isBusy = false; isCancelling = false; activity = ""; task = nil
            guard !Task.isCancelled, !isClosing, let report else { return }
            if startWhenValid && report.blockedIDs.isEmpty {
                beginValidatedBatch(ids: ids, preserveRemaining: preserveRemaining)
            } else { preflightReport = report }
        }
    }
    private func beginValidatedBatch(ids: [UUID], preserveRemaining: Bool) {
        guard canStartWork, !ids.isEmpty, let tools else { return }
        if exportLocation == .folder && outputFolder == nil { chooseOutput() }
        guard exportLocation == .source || outputFolder != nil else { return }
        let destinations = Dictionary(uniqueKeysWithValues: ids.compactMap { id -> (UUID, URL)? in
            guard let job = jobs.first(where: { $0.id == id }) else { return nil }
            return (id, exportLocation == .source ? job.source.url.deletingLastPathComponent() : outputFolder!)
        })
        let suffix = compressedSuffix
        let snapshots = Dictionary(uniqueKeysWithValues: jobs.filter { ids.contains($0.id) }.map { ($0.id, $0) })
        let control = EncodingControl(); encodingControl = control
        let idSet = Set(ids)
        let inherited = preserveRemaining ? remainingRunIDs.filter { !idSet.contains($0) } : []
        pendingContinuation = []
        batchRun = BatchRunState(ids: ids, failurePolicy: failurePolicy)
        isPaused = false; isCancelling = false
        runDurations = Dictionary(uniqueKeysWithValues: jobs.filter { idSet.contains($0.id) }.map {
            ($0.id, max(0.1, resolvedPlan(for: $0)?.duration ?? $0.source.duration))
        })
        if notifyOnCompletion { SystemFeedback.prepareNotifications() }
        isBusy = true; isEncoding = true; activity = "准备转码"
        task = Task {
            defer {
                isBusy = false; isEncoding = false; isPaused = false; isCancelling = false
                activeJobID = nil; encodingControl = nil; activity = ""; task = nil; save()
            }
            var batchSavedBytes: Int64 = 0
            while !Task.isCancelled, let id = batchRun?.next() {
                guard let index = jobs.firstIndex(where: { $0.id == id }), let folder = destinations[id], let job = snapshots[id] else {
                    batchRun?.finish(.failed); continue
                }
                activeJobID = id
                // Reset only the item actually starting; queued reruns retain their old result.
                jobs[index].completedComparison = jobs[index].comparisonAsset
                jobs[index].progress = 0; jobs[index].statistics = nil; jobs[index].error = nil; jobs[index].result = nil
                jobs[index].replacedOriginal = false
                jobs[index].status = isPaused ? .paused : .running
                activity = "\(runFinishedCount + 1)/\(ids.count) · \(job.source.url.lastPathComponent)"; save()
                synchronizeDockProgress()
                do {
                    try await control.waitUntilResumed()
                    jobs[index].statistics = .preparing("检查编码器与源文件")
                    try tools.validate(job.settings)
                    let refreshed = try await Probe.inspect(job.source.url, tools: tools, control: control, reuseRecent: true)
                    if jobs[index].source != refreshed { jobs[index].analysis = nil; jobs[index].analysisError = nil }
                    jobs[index].source = refreshed
                    try await control.waitUntilResumed()
                    let output = ExportNaming.availableURL(source: refreshed.url, folder: folder, container: job.settings.container, compressedSuffix: suffix)
                    let result = try await Transcoder.encode(source: refreshed, settings: job.settings, output: output, tools: tools, control: control, statistics: { stats in
                        Task { @MainActor in
                            guard self.encodingControl === control, self.isEncoding, !self.isCancelling, let i = self.jobs.firstIndex(where: { $0.id == id }), [.running, .paused].contains(self.jobs[i].status) else { return }
                            self.jobs[i].progress = max(self.jobs[i].progress, stats.fraction)
                            self.jobs[i].statistics = stats
                            self.synchronizeDockProgress()
                        }
                    })
                    jobs[index].result = result; jobs[index].status = .done; jobs[index].progress = 1
                    batchSavedBytes += max(0, refreshed.bytes - result.bytes)
                    jobs[index].completedComparison = ComparisonAsset(source: refreshed, output: result, sourceStart: job.settings.trimStart, settings: job.settings)
                    batchRun?.finish(.completed)
                } catch is CancellationError { jobs[index].status = .cancelled; batchRun?.finish(.cancelled); break }
                catch { jobs[index].status = .failed; jobs[index].error = error.localizedDescription; batchRun?.finish(.failed) }
                activeJobID = nil; synchronizeDockProgress(); save()
            }
            pendingContinuation = (batchRun?.remaining ?? []) + inherited
            let completed = batchRun?.outcomes.values.filter { $0 == .completed }.count ?? 0
            let failed = batchRun?.outcomes.values.filter { $0 == .failed }.count ?? 0
            let cancelled = batchRun?.outcomes.values.filter { $0 == .cancelled }.count ?? 0
            let reason = Task.isCancelled ? "队列已取消" : batchRun?.stopReason == .failure ? "遇到失败，队列已停止" : stopAfterCurrent ? "已在当前项后停止" : "本轮处理结束"
            notice = "\(reason) · 成功 \(completed) 项 · 失败 \(failed) 项 · 取消 \(cancelled) 项 · 未开始 \(remainingRunIDs.count) 项"
            if !Task.isCancelled, !isClosing {
                let title = failed > 0 ? "转码已结束（含 \(failed) 项失败）" : "转码已完成"
                let savedText = batchSavedBytes > 0 ? "，节省 \(Display.bytes(batchSavedBytes))" : ""
                let body = "成功 \(completed) 项\(savedText)" + (failed > 0 ? " · 失败 \(failed) 项" : "")
                SystemFeedback.notifyBatchFinished(title: title, body: body, notifyUser: notifyOnCompletion)
            }
        }
    }
    private func finishPreparation() {
        encodingControl = nil; isPaused = false; preparationID = nil
        preparationProgress = nil; preparationStartedAt = nil
    }
    private func preparationReporter(_ control: EncodingControl) -> @Sendable (PreparationProgress) -> Void {
        let id = UUID(); preparationID = id
        return { [weak self] update in
            Task { @MainActor in
                guard let self, self.encodingControl === control, self.preparationID == id, !self.isCancelling else { return }
                // Asynchronous callbacks cannot move an operation's progress backwards.
                self.preparationProgress = .init(fraction: max(self.preparationProgress?.fraction ?? 0, update.fraction), message: update.message)
            }
        }
    }

    // MARK: - Comparison & Trial Previews (delegated to ComparisonStore)
    func showCompletedComparison(_ job: Job) {
        guard !isBusy, !isImporting, preflightReport == nil, sourceRecoveryRequest == nil, let asset = job.comparisonAsset else { return }
        comparisonRequest = ComparisonRequest(title: "成片画面对比", assets: [asset])
    }
    func beginComparisonRead() -> ComparisonReadSession { comparison.beginRead() }
    func finishComparisonRead(_ id: UUID) { comparison.finishRead(id) }
    func cancelComparisonReads() { comparison.cancelReads() }
    func showTrialComparison(_ job: Job) {
        guard !isBusy, !isImporting, preflightReport == nil, sourceRecoveryRequest == nil,
              let trialPreview = comparison.trialPreview, trialPreview.jobID == job.id, !trialPreview.estimate.previews.isEmpty else { return }
        guard comparison.isTrialCurrent(trialPreview, for: job) else {
            clearTrialPreview(); notice = "原片或试编码缓存已变化，请重新试编码后对比"; return
        }
        comparisonRequest = ComparisonRequest(title: "试编码画面对比", assets: trialPreview.estimate.previews)
    }
    func hasTrialPreview(_ job: Job) -> Bool { comparison.hasTrialPreview(for: job) }
    func trialFeedback(for job: Job) -> TrialFeedback? {
        comparison.trialFeedback(for: job, canShow: !isBusy && !isImporting)
    }
    func adjustTrialQuality(id: UUID, favorQuality: Bool) {
        guard canStartWork, let job = jobs.first(where: { $0.id == id }), let feedback = trialFeedback(for: job),
              !feedback.samplesUseSegmentQuality else { return }
        if let crf = TrialFeedback.adjustedCRF(job.settings, favorQuality: favorQuality) {
            edit(ids: [id]) { settings, _ in settings.crf = crf }
            notice = "CRF \(Int(job.settings.crf)) → \(Int(crf)) · 请重新试编码并比较画质，可撤销；其他参数保持"
        } else if let vtQuality = TrialFeedback.adjustedVTQuality(job.settings, favorQuality: favorQuality, feedback: feedback) {
            edit(ids: [id]) { settings, _ in settings.vtQuality = vtQuality }
            notice = L10n.fmt("硬件质量 %lld → %lld · 请重新试编码并比较画质，可撤销；其他参数保持", job.settings.vtQuality, vtQuality)
        }
    }
    func trialHistory(for job: Job) -> [TrialHistoryEntry] {
        comparison.history(for: job)
    }
    func applyTrialHistory(_ entry: TrialHistoryEntry) {
        guard canStartWork, let job = selected, job.id == entry.jobID else { return }
        guard comparison.canRestore(entry, for: job) else {
            comparison.clearHistory(for: job.id)
            notice = L10n.tr("原片或试编码缓存已变化，请重新试编码后对比")
            return
        }
        edit(ids: [entry.jobID]) { settings, _ in
            let consent = settings.options.allowDynamicHDRLoss
            settings = entry.settings
            if !consent && settings.options.allowDynamicHDRLoss { settings.options.allowDynamicHDRLoss = false }
        }
        notice = L10n.fmt("已应用试编码参数：%@ · 可整组撤销", entry.parameterSummary)
    }
    func clearTrialHistory(for jobID: UUID) {
        comparison.clearHistory(for: jobID)
    }
    func clearTrialPreview() {
        for i in jobs.indices { jobs[i].estimate?.previews = [] }
        comparison.clearTrialPreview()
    }
    func cleanupPreviews() {
        for i in jobs.indices { jobs[i].estimate?.previews = [] }
        comparison.cleanupPreviews()
    }

    func analyze(estimate: Bool, sampling: EstimateSampling = .quick, force: Bool = false, onlyUnanalyzed: Bool = false) {
        guard canStartWork, let tools, !selectedJobs.isEmpty else { return }
        let targets = selectedJobs.filter { estimate || !onlyUnanalyzed || $0.analysis == nil }
        guard !targets.isEmpty else { return }
        if estimate, targets.count == 1, let job = targets.first, !force,
           comparison.reusableTrial(for: job, sampling: sampling) != nil {
            notice = "已复用本次会话的试编码结果 · 可直接对比画面，菜单可强制重新估算"
            showTrialComparison(job); return
        }
        if estimate { clearTrialPreview() }
        let control = EncodingControl(); encodingControl = control
        isBusy = true; isPaused = false; isCancelling = false
        isAnalyzing = !estimate
        if !estimate { analysisTotal = targets.count; analysisProcessed = 0 }
        task = Task {
            defer { isAnalyzing = false; isBusy = false; isCancelling = false; activity = ""; task = nil; finishPreparation(); save() }
            var failures: [String] = []
            var completed = 0
            for (offset, job) in targets.enumerated() {
                if Task.isCancelled { break }
                defer { if !estimate { analysisProcessed += 1 } }
                if !estimate, let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    jobs[i].analysis = nil; jobs[i].analysisError = nil
                }
                preparationStartedAt = Date()
                preparationProgress = .init(fraction: 0, message: "读取媒体信息")
                let report = preparationReporter(control)
                activity = "\(estimate ? sampling.rawValue : "画面分析") \(offset + 1)/\(targets.count) · \(job.source.url.lastPathComponent)"
                do {
                    if estimate { try tools.validate(job.settings) }
                    let refreshed = try await Probe.inspect(job.source.url, tools: tools, control: control, reuseRecent: true)
                    try await control.waitUntilResumed()
                    if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                        if jobs[i].source != refreshed { jobs[i].analysis = nil; jobs[i].analysisError = nil }
                        jobs[i].source = refreshed
                    }
                    if estimate {
                        let result = try await Transcoder.estimate(source: refreshed, settings: job.settings, tools: tools, sampling: sampling, control: control,
                                                                   previewDirectory: targets.count == 1 ? comparison.previewRoot : nil, progress: report)
                        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].estimate = result }
                        comparison.storeTrialPreview(jobID: job.id, settings: job.settings, source: refreshed, sampling: sampling, estimate: result)
                        comparison.recordTrialHistory(jobID: job.id, source: refreshed, settings: job.settings, sampling: sampling, estimate: result)
                    } else {
                        let result = try await ContentAnalyzer.analyze(refreshed, tools: tools, control: control, progress: report)
                        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].analysis = result }
                    }
                    completed += 1
                } catch is CancellationError { break }
                catch {
                    failures.append("\(job.source.url.lastPathComponent)：\(error.localizedDescription)")
                    if !estimate, let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].analysisError = error.localizedDescription }
                }
            }
            notice = "\(Task.isCancelled ? "操作已取消" : "操作已完成") · 成功 \(completed)/\(targets.count) 项"
            if estimate, targets.count == 1, comparison.trialPreview != nil { notice = "试编码完成 · 可打开画面对比，再次估算可复用片段" }
            if !failures.isEmpty { error = failures.joined(separator: "\n\n") }
        }
    }

    // MARK: - Replace Original File

    func canReplaceOriginal(_ job: Job) -> Bool {
        job.status == .done && job.result != nil && !job.replacedOriginal
    }

    var replaceableSelectedJobs: [Job] {
        selectedJobs.filter { canReplaceOriginal($0) }
    }

    func replacementPreview(for job: Job) -> FileReplacementPreview? {
        guard canReplaceOriginal(job), let result = job.result else { return nil }
        return try? SafeFileReplacer.preview(source: job.source.url, output: result.url, expectedOutputBytes: result.bytes)
    }

    func replaceOriginal(jobID: UUID) {
        replaceOriginals(ids: [jobID])
    }

    func replaceOriginals(ids: [UUID]) {
        guard !isBusy, !isImporting, !isClosing, comparisonRequest == nil else { return }
        let idSet = Set(ids)
        let targets: [(id: UUID, sourceURL: URL, outputURL: URL, expectedBytes: Int64)] = jobs.compactMap { job in
            guard idSet.contains(job.id), canReplaceOriginal(job), let result = job.result else { return nil }
            return (job.id, job.source.url, result.url, result.bytes)
        }
        guard !targets.isEmpty else { return }

        isBusy = true
        activity = targets.count == 1
            ? L10n.fmt("正在替换原文件 · %@", targets[0].sourceURL.lastPathComponent)
            : L10n.fmt("正在替换 %lld 个原文件…", targets.count)

        task = Task {
            defer {
                isBusy = false
                activity = ""
                task = nil
                save()
            }
            var replacedCount = 0
            var failures: [String] = []
            for item in targets {
                let outcome: Result<FileReplacementResult, Error> = await Task.detached(priority: .userInitiated) {
                    Result {
                        try SafeFileReplacer.replace(
                            source: item.sourceURL,
                            output: item.outputURL,
                            expectedOutputBytes: item.expectedBytes
                        )
                    }
                }.value

                switch outcome {
                case .success(let replacement):
                    if let idx = jobs.firstIndex(where: { $0.id == item.id }) {
                        jobs[idx].result?.url = replacement.finalURL
                        jobs[idx].replacedOriginal = true
                        jobs[idx].completedComparison = nil
                    }
                    replacedCount += 1
                case .failure(let err):
                    failures.append("\(item.sourceURL.lastPathComponent)：\(err.localizedDescription)")
                }
            }

            if replacedCount > 0 {
                notice = targets.count == 1
                    ? L10n.tr("已替换原文件，原文件已移至废纸篓")
                    : L10n.fmt("已替换 %lld/%lld 项原文件（原文件已移至废纸篓）", replacedCount, targets.count)
            }
            if !failures.isEmpty {
                error = failures.joined(separator: "\n\n")
            }
        }
    }
}
