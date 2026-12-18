import SwiftUI
import AVKit
import QuickLook
import CompressorCore

struct WorkspaceView: View {
    @Bindable var store: AppStore
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) { Text("资料库").font(.title3.bold()); Text("视频压缩工作台").font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Text("\(store.jobs.count)").foregroundStyle(.secondary).monospacedDigit()
                }.padding()
                Picker("显示任务", selection: $store.queueFilter) {
                    ForEach(QueueFilter.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 8)
                QueueList(store: store)
                    .searchable(text: $store.search, prompt: "搜索文件")
                    .onChange(of: store.search) { store.pruneSelection() }
                    .onChange(of: store.queueFilter) { store.pruneSelection() }
                    .onChange(of: store.visibleJobs.map(\.id)) { store.pruneSelection() }
                HStack {
                    Button(action: store.importFiles) { Image(systemName: "plus") }.help("添加视频 ⌘O").disabled(store.isBusy || store.tools == nil)
                    Button(action: store.removeSelection) { Image(systemName: "minus") }.help("从队列移除").disabled(store.isBusy || store.isImporting || store.selection == nil)
                    if store.canUndoRemoval { Button(action: store.undoRemoval) { Image(systemName: "arrow.uturn.backward") }.help("撤销移除（队列内 ⌘Z）").disabled(store.isBusy || store.isImporting) }
                    Spacer()
                    if store.isImporting { ProgressView().controlSize(.small) }
                    Text(store.selectionIDs.isEmpty ? "\(store.readyCount) 项待处理" : "已选 \(store.selectionIDs.count) 项").font(.caption).foregroundStyle(.secondary)
                }.buttonStyle(.borderless).padding()
                if store.failedCount > 0 {
                    HStack {
                        Label("\(store.failedCount) 项失败", systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                        Spacer()
                        Button("重试失败项", action: store.retryFailed).controlSize(.small).buttonStyle(.borderless).disabled(!store.canStartWork)
                            .help("重试队列中全部失败项，包括当前筛选未显示的项目。")
                    }.padding(10).modifier(GlassSurface(radius: 12)).padding(.horizontal, 12).padding(.bottom, 10)
                }
                if store.completedBytesSaved > 0 {
                    Label("已节省 \(Display.bytes(store.completedBytesSaved))", systemImage: "externaldrive.badge.checkmark").font(.caption).foregroundStyle(.secondary).padding(.bottom, 14)
                }
            }.navigationSplitViewColumnWidth(min: 220, ideal: 265, max: 350)
        } detail: {
            Group {
                if store.isMultipleSelection { BatchWorkspace(store: store) }
                else if let job = store.selected { JobDetailView(store: store, job: job) }
                else {
                    ContentUnavailableView {
                        Label("添加视频", systemImage: "film.stack")
                    } description: {
                        Text(store.tools == nil ? "先在设置中下载或选择 FFmpeg。" : "拖入视频，或添加文件开始压缩。")
                    } actions: {
                        Button("添加视频…", action: store.importFiles).buttonStyle(.glassProminent).disabled(store.tools == nil || store.isBusy)
                        if store.tools == nil { Button("设置转码引擎…") { openSettings() }.buttonStyle(.glass) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                GlassEffectContainer(spacing: 8) {
                    VStack(spacing: 8) {
                        if store.isEncoding { QueueProgressView(store: store) }
                        else if store.isPreparing { PreparationProgressView(store: store) }
                        else if !store.isBusy && !store.isImporting && !store.remainingRunIDs.isEmpty { RemainingQueueView(store: store) }
                        statusBar
                    }.frame(maxWidth: 1040).padding(.horizontal, 16).padding(.bottom, 12).padding(.top, 8)
                }
            }
        }
        .inspector(isPresented: $store.showInspector) {
            if let job = store.selected { SettingsInspector(store: store, source: job.source).id(job.id) }
            else { ContentUnavailableView("转码设置", systemImage: "slider.horizontal.3", description: Text("添加并选择视频后调整设置。")) }
        }.inspectorColumnWidth(min: 340, ideal: 370, max: 460)
        .toolbar {
            ToolbarItemGroup {
                Button(action: store.importFiles) { Label("添加", systemImage: "plus") }.disabled(store.isBusy || store.tools == nil)
                Button { store.showInspector.toggle() } label: { Label("检查器", systemImage: "sidebar.right") }
                Button { store.showExportSettings = true } label: { Label("导出设置", systemImage: "square.and.arrow.up") }.disabled(store.isBusy)
                if store.canPause || store.isEncoding {
                    Button(action: store.togglePause) { Label(store.isPaused ? "继续" : "暂停", systemImage: store.isPaused ? "play.fill" : "pause.fill") }.disabled(store.isCancelling)
                    Button(action: store.cancel) { Label(store.isEncoding ? "停止队列" : "取消操作", systemImage: "stop.fill") }.disabled(store.isCancelling)
                } else if store.isBusy || store.isImporting {
                    Button(action: store.cancel) { Label("取消", systemImage: "stop.fill") }.disabled(store.isCancelling)
                } else {
                    Button(action: store.start) { Label("开始队列", systemImage: "play.fill") }
                        .buttonStyle(.glassProminent).disabled(store.readyCount == 0 || !store.canStartWork)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !store.isBusy, !store.isImporting, store.tools != nil else { return false }; store.beginImport(urls); return true
        }
        .disabled(store.isClosing)
        .sheet(isPresented: $store.showExportSettings) { ExportSettingsView(store: store) }
        .sheet(isPresented: $store.showPresets) { PresetPicker(store: store) }
        .sheet(item: $store.preflightReport) { report in PreflightReportView(store: store, report: report) }
        .sheet(item: $store.sourceRecoveryRequest) { request in SourceRecoveryView(store: store, request: request) }
        .sheet(item: $store.comparisonRequest) { request in ComparisonView(store: store, request: request) }
        .alert("无法完成操作", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("好", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
    }
    private var statusBar: some View {
        HStack(spacing: 10) {
            if store.isBusy || store.isImporting {
                if store.isPaused { Image(systemName: "pause.circle") } else { ProgressView().controlSize(.small) }
                Text(store.activity.isEmpty ? "正在导入…" : store.activity).lineLimit(1)
            }
            else { Image(systemName: store.tools == nil ? "exclamationmark.circle" : "checkmark.circle").foregroundStyle(store.tools == nil ? .orange : .green); Text(store.notice ?? store.engineMessage).lineLimit(1) }
            Spacer(minLength: 10)
            if store.tools == nil { Button("设置引擎") { openSettings() } }
            Button { store.showExportSettings = true } label: {
                Label(store.exportLocation == .source ? "原文件夹" : store.outputFolder?.lastPathComponent ?? "设置导出位置", systemImage: "folder")
            }.disabled(store.isBusy).help(store.exportDescription)
        }.font(.caption).padding(.horizontal, 16).padding(.vertical, 12)
            .modifier(GlassSurface(radius: 16))
            .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }
}

struct QueueRow: View {
    let job: Job
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: job.status == .done ? "checkmark.circle.fill" : job.status == .failed ? "exclamationmark.triangle.fill" : "film")
                .font(.title2).foregroundStyle(job.status == .done ? .green : job.status == .failed ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.source.url.lastPathComponent).font(.system(.body, weight: .medium)).lineLimit(2)
                Text("\(job.source.displayWidth) × \(job.source.displayHeight) · \(Display.bytes(job.source.bytes))").font(.caption).foregroundStyle(.secondary)
                HStack { Text(LocalizedStringKey(job.status.rawValue)); Spacer(); Text(job.settings.codec.rawValue) }.font(.caption2).foregroundStyle(.secondary)
                if job.status == .running || job.status == .paused { ProgressView(value: job.progress) }
            }
        }.padding(.vertical, 4)
    }
}

struct JobDetailView: View {
    @Bindable var store: AppStore
    let job: Job
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showOutput = false
    @State private var quickLookURL: URL?
    @State private var confirmReplaceOriginal = false
    private var plan: ResolvedPlan? { store.resolvedPlan(for: job) }
    private var plannedAudio: String {
        if job.settings.audioMode == .remove { return L10n.tr("无") }
        guard let indices = try? job.settings.options.audioIndices(count: job.source.audio.count) else { return L10n.tr("请检查音轨选择") }
        if indices.isEmpty { return L10n.tr("无") }
        return job.settings.audioMode == .copy ? L10n.fmt("复制 %lld 条音轨", indices.count) : L10n.fmt("AAC · %lld 轨 · %lld kb/s / 轨", indices.count, job.settings.audioKbps)
    }
    private var planError: String? { store.validationMessage(job) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(job.source.url.deletingPathExtension().lastPathComponent).font(.system(.title2, design: .rounded, weight: .bold)).textSelection(.enabled)
                        Text("\(Display.seconds(job.source.duration)) · \(job.source.videoCodec.uppercased()) · \(job.source.dynamicRangeLabel) · \(job.source.bitDepth)-bit")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if job.replacedOriginal {
                        Label("已替换原文件", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    }
                    if let result = job.result {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([result.url]) } label: { Image(systemName: "folder") }.help("显示输出文件")
                    }
                }
                VStack(spacing: 8) {
                    EditorPlayer(media: showOutput ? (job.result ?? job.source) : job.source,
                                 tools: store.tools,
                                 trimStart: showOutput ? 0 : job.settings.trimStart, trimEnd: showOutput ? 0 : job.settings.trimEnd,
                                 suspended: store.comparisonRequest != nil || store.sourceRecoveryRequest != nil || quickLookURL != nil,
                                 playhead: $store.playhead, timelineSeek: store.timelineSeek)
                    HStack {
                        HStack(spacing: 8) {
                            Button("设为入点") { store.change { $0.trimStart = min(store.playhead, max(0, job.source.duration - 0.1)) } }
                            Button("设为出点") { if store.playhead > job.settings.trimStart { store.change { $0.trimEnd = min(store.playhead, job.source.duration) } } }
                        }.controlSize(.small).disabled(showOutput || store.isBusy)
                        Spacer()
                        Button("系统预览", systemImage: "eye") {
                            let url = showOutput ? (job.result?.url ?? job.source.url) : job.source.url
                            if FileManager.default.fileExists(atPath: url.path) { quickLookURL = url }
                            else { store.error = "文件已移走或不可访问，无法快速查看。" }
                        }.controlSize(.small).help("用 macOS 快速查看当前原片或输出；格式支持取决于系统。")
                        Picker("预览", selection: $showOutput) { Text("原文件").tag(false); Text("输出").tag(true) }
                            .pickerStyle(.segmented).frame(width: 150).disabled(job.result == nil)
                    }
                    if let segments = job.settings.options.qualitySegments, !segments.isEmpty {
                        QualitySegmentTimelineView(
                            segments: segments,
                            sourceDuration: job.source.duration,
                            settings: job.settings,
                            playhead: store.playhead,
                            canSeek: !showOutput && !store.isBusy,
                            onSeek: store.seekSource(to:),
                            compact: false,
                            onCommit: { updated in
                                store.change { current in
                                    var list = current.options.qualitySegments ?? []
                                    if let idx = list.firstIndex(where: { $0.id == updated.id }) {
                                        list[idx] = updated
                                        list.sort { $0.start < $1.start }
                                        current.options.qualitySegments = list
                                    }
                                }
                            }
                        )
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                    }
                }
                primaryActionBar
                if let error = planError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if job.error != nil {
                    JobFailureView(store: store, job: job)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                compressionOverview
                if hasInsights {
                    insightsSection
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                comparison
                WorkspaceCard(title: "导出", icon: "folder") {
                    HStack(alignment: .top) {
                        Text(job.result?.url.path ?? store.outputURL(for: job)?.path ?? "请选择导出文件夹")
                            .font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Button("设置…") { store.showExportSettings = true }.disabled(store.isBusy)
                    }
                }
                if let plan {
                    DisclosureGroup("处理说明") {
                        VStack(alignment: .leading, spacing: 6) { ForEach(plan.warnings, id: \.self) { Text("• " + $0).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) } }
                    }.font(.caption)
                    DisclosureGroup("查看执行参数") {
                        if let args = try? Planner.arguments(source: job.source, settings: job.settings,
                            output: URL(fileURLWithPath: "/OUTPUT/preview.\(job.settings.container.ext)")) {
                            Text(args.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " "))
                                .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.font(.caption)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.30), value: hasInsights)
            .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: job.analysis != nil)
            .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: job.analysisError != nil)
            .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: job.estimate != nil)
            .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: job.replacedOriginal)
            .padding(24).frame(maxWidth: 1080).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .quickLookPreview($quickLookURL)
        .confirmationDialog("替换原文件", isPresented: $confirmReplaceOriginal, titleVisibility: .visible) {
            Button("移至废纸篓并替换", role: .destructive) {
                store.replaceOriginal(jobID: job.id)
            }
            Button("取消", role: .cancel) {}
        } message: {
            replaceConfirmationMessage
        }
        .onChange(of: job.id) { quickLookURL = nil; showOutput = job.replacedOriginal }
        .onChange(of: job.source.url) { quickLookURL = nil; showOutput = job.replacedOriginal }
        .onChange(of: job.replacedOriginal) { if job.replacedOriginal { showOutput = true } }
        .onChange(of: showOutput) { quickLookURL = nil; store.previewingOutput = showOutput }
        .onDisappear { quickLookURL = nil; store.previewingOutput = false }
        .onChange(of: job.result) { if job.result == nil { showOutput = false } }
    }

    private var replaceConfirmationMessage: Text {
        if let preview = store.replacementPreview(for: job), preview.extensionChanged {
            return Text("将用压缩后的成片替换原文件「\(job.source.url.lastPathComponent)」，原文件会移至废纸篓以便随时恢复。由于输出格式不同，替换后的文件名为「\(preview.targetURL.lastPathComponent)」。")
        }
        return Text("将用压缩后的成片替换原文件「\(job.source.url.lastPathComponent)」，原文件会移至废纸篓以便随时恢复。")
    }

    private var hasAnalysisPanelContent: Bool {
        job.analysis != nil || job.analysisError != nil
    }

    private var hasSecondaryActionsRow: Bool {
        store.hasTrialPreview(job) || job.comparisonAsset != nil || store.canReplaceOriginal(job) || job.replacedOriginal
    }

    private var hasInsights: Bool {
        store.trialFeedback(for: job) != nil
            || !store.trialHistory(for: job).isEmpty
            || (job.result == nil && job.comparisonAsset != nil)
    }

    private var primaryActionBar: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 10) {
                        flowControls
                        Spacer(minLength: 16)
                        runButton
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        flowControls
                        runButton
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if hasAnalysisPanelContent {
                    Divider().padding(.horizontal, 16)
                    analysisDrawer
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if hasSecondaryActionsRow {
                    Divider().padding(.horizontal, 16)
                    secondaryActionsBar
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .modifier(GlassSurface(radius: 18))
            .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: hasAnalysisPanelContent)
            .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: hasSecondaryActionsRow)
            .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: job.replacedOriginal)
        }
        .disabled(store.isBusy || store.isImporting)
    }

    private var flowControls: some View {
        HStack(alignment: .center, spacing: 10) {
            AnalyzeButton(store: store)
            RecommendedButton(store: store)
            EstimateButton(store: store)
        }
    }

    private var secondaryActionsBar: some View {
        HStack(alignment: .center, spacing: 10) {
            if job.replacedOriginal {
                Label("已替换原文件，原文件位于废纸篓", systemImage: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if job.result != nil {
                Label("转码已完成，可对比画质或替换原文件", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if store.hasTrialPreview(job) {
                Label("试编码片段已就绪", systemImage: "sparkles.rectangle.stack")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if job.comparisonAsset != nil {
                Label("保留上次成片可供对比", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if store.hasTrialPreview(job) {
                Button {
                    store.showTrialComparison(job)
                } label: {
                    Label("对比试编码", systemImage: "rectangle.split.2x1")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if job.comparisonAsset != nil {
                Button {
                    store.showCompletedComparison(job)
                } label: {
                    Label(job.result == nil ? "对比上次成片" : "对比成片", systemImage: "rectangle.split.2x1")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if store.canReplaceOriginal(job) {
                Button {
                    confirmReplaceOriginal = true
                } label: {
                    Label("替换原文件", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("用本次压缩成片替换原文件，原文件会安全移至废纸篓。")
            }
        }
    }

    private var analysisDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let analysis = job.analysis {
                let recommendedCRF: Int? = job.settings.usesCRF
                    ? Int(Planner.recommend(job.source, settings: job.settings, analysis: analysis, preset: store.qualityRecommendationPreset).crf)
                    : nil
                AnalysisSummary(analysis: analysis, recommendedCRF: recommendedCRF)
                if analysis.suggestsHalfSize || analysis.suggestedFPS != nil {
                    HStack(spacing: 10) {
                        if analysis.suggestsHalfSize {
                            Button("尝试半尺寸 · Lanczos") {
                                store.change { $0.sizeRule = .ratio; $0.scale = 0.5; $0.scaling = .lanczos }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isBusy)
                        }
                        if let fps = analysis.suggestedFPS {
                            Button("尝试 \(Display.fps(fps)) fps") {
                                store.change { $0.fpsRule = .limit; $0.maxFPS = fps }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isBusy)
                        }
                    }
                }
                if job.settings.usesCRF {
                    let quality = Planner.recommend(job.source, settings: job.settings, analysis: analysis, preset: store.qualityRecommendationPreset)
                    DisclosureGroup("质量建议依据") {
                        Text(quality.explanation).font(.caption).foregroundStyle(.secondary)
                    }.font(.caption)
                }
            } else if let error = job.analysisError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    private var insightsSection: some View {
        WorkspaceCard(title: "试编码与对比", icon: "gauge.with.dots.needle.33percent") {
            VStack(alignment: .leading, spacing: 14) {
                if let feedback = store.trialFeedback(for: job) {
                    DisclosureGroup("试编码反馈 · \(feedback.headline)") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(feedback.detail).foregroundStyle(.secondary)
                            if feedback.samplesUseSegmentQuality {
                                Text("采样包含独立质量分段，请在分段设置中调整后重新试编码。")
                                    .foregroundStyle(.secondary)
                            } else if job.settings.usesCRF {
                                HStack {
                                    Button("画质不足：CRF −2") { store.adjustTrialQuality(id: job.id, favorQuality: true) }
                                        .disabled(TrialFeedback.adjustedCRF(job.settings, favorQuality: true) == nil)
                                    Button("画质满意，试更小：CRF +2") { store.adjustTrialQuality(id: job.id, favorQuality: false) }
                                        .disabled(TrialFeedback.adjustedCRF(job.settings, favorQuality: false) == nil)
                                }.controlSize(.small).disabled(!store.canStartWork)
                                Text("调整后需重新试编码。其他设置保持不变。")
                                    .foregroundStyle(.secondary)
                            } else if job.settings.usesBitrate {
                                Text("目标码率模式请在右侧调整视频码率，再重新试编码。").foregroundStyle(.secondary)
                            } else {
                                let higher = TrialFeedback.adjustedVTQuality(job.settings, favorQuality: true, feedback: feedback)
                                let smaller = TrialFeedback.adjustedVTQuality(job.settings, favorQuality: false, feedback: feedback)
                                HStack {
                                    Button(higher.map { L10n.fmt("画质不足：硬件质量 → %lld", $0) } ?? L10n.tr("已达最高硬件质量")) {
                                        store.adjustTrialQuality(id: job.id, favorQuality: true)
                                    }.disabled(higher == nil)
                                    Button(smaller.map { L10n.fmt("画质满意，试更小：硬件质量 → %lld", $0) } ?? L10n.tr("已达最低硬件质量")) {
                                        store.adjustTrialQuality(id: job.id, favorQuality: false)
                                    }.disabled(smaller == nil)
                                }.controlSize(.small).disabled(!store.canStartWork)
                                Text("步进幅度结合本次试编码体积占比校准，调整后需重新试编码。")
                                    .foregroundStyle(.secondary)
                            }
                        }.padding(.top, 6)
                    }.font(.caption)
                }

                let trialHistory = store.trialHistory(for: job)
                if !trialHistory.isEmpty {
                    DisclosureGroup(L10n.fmt("试编码参数对比（%lld 次）", trialHistory.count)) {
                        VStack(alignment: .leading, spacing: 6) {
                            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                                GridRow {
                                    Text("参数").foregroundStyle(.secondary)
                                    Text("预计体积").foregroundStyle(.secondary)
                                    Text("占原片").foregroundStyle(.secondary)
                                    Text("采样").foregroundStyle(.secondary)
                                    Text("").foregroundStyle(.secondary)
                                }.font(.caption2)
                                Divider().gridCellColumns(5)
                                ForEach(trialHistory) { entry in
                                    let isCurrent = entry.settings == job.settings
                                    GridRow {
                                        Text(entry.parameterSummary)
                                            .fontWeight(isCurrent ? .semibold : .regular)
                                        Text(entry.sizeRangeText).monospacedDigit()
                                        Text(entry.ratioRangeText ?? "—").monospacedDigit()
                                        Text(LocalizedStringKey(entry.sampling.rawValue))
                                            .foregroundStyle(.secondary)
                                        if isCurrent {
                                            Text("当前").font(.caption2).foregroundStyle(.secondary)
                                        } else {
                                            Button("应用") { store.applyTrialHistory(entry) }
                                                .controlSize(.mini).disabled(!store.canStartWork)
                                        }
                                    }
                                }
                            }
                            HStack {
                                Spacer()
                                Button("清除对比记录", role: .destructive) {
                                    store.clearTrialHistory(for: job.id)
                                }.controlSize(.mini).buttonStyle(.borderless)
                            }
                        }.padding(.top, 6)
                    }.font(.caption)
                }

                if job.result == nil, job.comparisonAsset != nil {
                    Text("上次成片仍可对比；下面的参数与大小为当前待执行计划。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var compressionOverview: some View {
        WorkspaceCard(title: "压缩概览", icon: "chart.pie.fill") {
            VStack(alignment: .leading, spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 26) {
                        CompressionRatioDonutView(
                            inputBytes: job.source.bytes,
                            outputBytes: job.result?.bytes,
                            estimateRange: estimateRange,
                            isActual: job.result != nil,
                            size: 132
                        )
                        overviewDetails
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Spacer()
                            CompressionRatioDonutView(
                                inputBytes: job.source.bytes,
                                outputBytes: job.result?.bytes,
                                estimateRange: estimateRange,
                                isActual: job.result != nil,
                                size: 124
                            )
                            Spacer()
                        }
                        overviewDetails
                    }
                }
                Divider()
                quickControls
            }
        }
    }

    private var overviewDetails: some View {
        VStack(alignment: .leading, spacing: 14) {
            SizeComparisonBarView(
                inputBytes: job.source.bytes,
                outputBytes: job.result?.bytes,
                estimateRange: estimateRange,
                isActual: job.result != nil
            )
            HStack(spacing: 10) {
                MetricTile(
                    title: "输出色彩",
                    value: job.result.map { "\($0.bitDepth)-bit · \($0.dynamicRangeLabel)" }
                        ?? plan.map { "\($0.bitDepth)-bit · \($0.dynamicRange)" }
                        ?? L10n.tr("待调整"),
                    accent: true
                )
                MetricTile(
                    title: "编码质量",
                    value: qualitySummary
                )
                MetricTile(
                    title: "数据来源",
                    value: job.result != nil ? L10n.tr("实测成片")
                        : job.estimate != nil ? L10n.tr("试编码采样")
                        : L10n.tr("参数粗估")
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var qualitySummary: String {
        let codec = job.settings.codec.rawValue
        if job.settings.usesCRF { return "\(codec) · CRF \(Int(job.settings.crf))" }
        if job.settings.usesBitrate { return "\(codec) · \(job.settings.videoKbps)k" }
        return "\(codec) · Q\(job.settings.vtQuality)"
    }

    private var runButton: some View {
        Button(job.status == .done ? "再次转码此项" : job.status == .cancelled ? "重新开始此项" : "转码此项", systemImage: "play.fill", action: store.startSelected)
            .buttonStyle(.glassProminent)
            .controlSize(.regular)
            .fixedSize()
            .disabled(planError != nil)
    }
    private var quickControls: some View {
        HStack(spacing: 10) {
            Button { store.showPresets = true } label: { Label("预设", systemImage: "slider.horizontal.3") }
            Menu("仅改编码", systemImage: "arrow.triangle.2.circlepath") {
                ForEach(VideoCodec.allCases, id: \.self) { codec in Button(codec.rawValue) { store.change { $0.codec = codec } } }
            }
            Menu("尺寸", systemImage: "arrow.down.right.and.arrow.up.left") {
                Button("保持原尺寸") { store.change { $0.sizeRule = .keep } }
                Button("宽高各减半") { store.change { $0.sizeRule = .ratio; $0.scale = 0.5 } }
                Button("长边最高 1920") { store.change { $0.sizeRule = .limit; $0.longEdge = 1920 } }
            }
            Menu("帧率", systemImage: "speedometer") {
                Button("保持原帧率") { store.change { $0.fpsRule = .keep } }
                Button("最高 30 fps") { store.change { $0.fpsRule = .limit; $0.maxFPS = 30 } }
                Button("帧率减半") { store.change { $0.fpsRule = .ratio; $0.fpsScale = 0.5 } }
            }
            Button { store.detectQualitySegments() } label: { Label("自动分段", systemImage: "timeline.selection") }
                .disabled(!store.canStartWork || store.selectedJobs.count != 1)
                .help("扫描全片复杂度变化，自动生成差异化质量分段。")
            Spacer(minLength: 0)
            Button(action: store.undoSettings) { Image(systemName: "arrow.uturn.backward") }.help("撤销设置修改").disabled(!store.canUndoSettings)
        }.buttonStyle(.borderless).controlSize(.small).disabled(store.isBusy || store.isImporting)
    }

    private var comparison: some View {
        WorkspaceCard(title: "参数对照", icon: "rectangle.split.2x1") {
            VStack(spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                    GridRow { Text("参数").foregroundStyle(.secondary); Text("原文件").bold(); Text(job.result == nil ? "转码计划" : "实际输出").bold() }
                    Divider().gridCellColumns(3)
                    row("视频", job.source.videoCodec.uppercased(), job.result?.videoCodec.uppercased() ?? job.settings.codec.rawValue)
                    row("位深 / 范围", "\(job.source.bitDepth)-bit · \(job.source.dynamicRangeLabel)", job.result.map { "\($0.bitDepth)-bit · \($0.dynamicRangeLabel)" } ?? plan.map { "\($0.bitDepth)-bit · \($0.dynamicRange)" } ?? "—")
                    row("尺寸", "\(job.source.displayWidth) × \(job.source.displayHeight)", job.result.map { "\($0.displayWidth) × \($0.displayHeight)" } ?? plan.map { "\($0.width) × \($0.height)\($0.customGeometry ? " *" : "")" } ?? "—")
                    row("像素宽高比", String(format: "%.4g : 1", job.source.sar), job.result.map { String(format: "%.4g : 1", $0.sar) } ?? (plan?.customGeometry == true ? "1:1 · 自定义滤镜前" : "1:1"))
                    row("帧率", Display.fps(job.source.fps), (job.result?.fps ?? plan?.fps).map { Display.fps($0) } ?? "—")
                    row("时长", Display.seconds(job.source.duration), (job.result?.duration ?? plan?.duration).map { Display.seconds($0) } ?? "—")
                    row("音频", audioText(job.source.audio), job.result.map { audioText($0.audio) } ?? plannedAudio)
                    row("大小", Display.bytes(job.source.bytes), outputSize)
                    if let result = job.result { row("压缩率 · 占原文件", "100%", Display.sizeRatio(input: job.source.bytes, output: result.bytes)) }
                    else if let range = estimateRange { row("预计占原文件", "100%", "\(Display.sizeRatio(input: job.source.bytes, output: range.lowerBound)) 至 \(Display.sizeRatio(input: job.source.bytes, output: range.upperBound))") }
                }.font(.callout).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                if job.result == nil {
                    HStack(alignment: .top) {
                        Text(job.estimate?.method ?? "大小为启发式粗估，非承诺值；试编码可缩小估算范围。")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                if let notes = job.result?.verificationNotes, !notes.isEmpty {
                    DisclosureGroup("导出复核与字幕处理") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(notes, id: \.self) { Text($0).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.caption)
                }
                DisclosureGroup("音轨与色彩详情") {
                    VStack(alignment: .leading, spacing: 6) {
                        mediaDetail(job.source, title: "原文件")
                        HStack {
                            Button("重新读取媒体信息") { store.refreshMetadata(id: job.id) }
                            Button("重新定位原文件…") { store.relocateSource(id: job.id) }
                        }.disabled(!store.canStartWork)
                        if let result = job.result { mediaDetail(result, title: "输出") }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption)
            }.padding(8)
        }
    }
    private var estimateRange: ClosedRange<Int64>? { job.estimate.map { $0.lower...$0.upper } ?? plan?.expectedBytes }
    private var outputSize: String {
        if let result = job.result { return Display.bytes(result.bytes) }
        return estimateRange.map { "\(Display.bytes($0.lowerBound)) – \(Display.bytes($0.upperBound))" } ?? "—"
    }
    private func row(_ title: String, _ original: String, _ output: String) -> some View {
        GridRow { Text(LocalizedStringKey(title)).foregroundStyle(.secondary); Text(original).textSelection(.enabled); Text(output).textSelection(.enabled) }
    }
    private func audioText(_ tracks: [AudioInfo]) -> String { tracks.isEmpty ? L10n.tr("无") : L10n.fmt("%lld 轨 · %@", tracks.count, Array(Set(tracks.map { $0.codec.uppercased() })).sorted().joined(separator: "/")) }
    private func mediaDetail(_ info: MediaInfo, title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(title)：\(info.pixelFormat) · \(info.colorPrimaries) / \(info.colorTransfer) / \(info.colorSpace) · SAR \(info.sar, specifier: "%.2f") · \(Int(info.videoBitRate / 1000)) kb/s")
            ForEach(Array(info.audio.enumerated()), id: \.offset) { index, track in
                Text("音轨 \(index + 1)：\(track.codec) · \(track.channels) 声道 · \(track.sampleRate) Hz · \(Int(track.bitRate / 1000)) kb/s · \(track.language)")
            }
            Text("封装：\(info.formatName ?? "未知") · Profile：\(info.videoProfile ?? "未知") · Level 原始值：\(info.videoLevel.map(String.init) ?? "未知")")
            Text("存储尺寸：\(info.width) × \(info.height) · 平均 / 标称帧率：\(Display.fps(info.fps)) / \(Display.fps(info.nominalFPS)) · 旋转：\(info.rotation)°")
            Text("色彩范围：\(info.colorRange ?? "未知") · 扫描顺序：\(info.fieldOrder ?? "未知") · 总平均码率：\(info.duration > 0 ? Display.fps(Double(info.bytes) * 8 / info.duration / 1000) : "—") kb/s")
            ForEach(Array(info.audio.enumerated()), id: \.offset) { index, track in
                Text("音轨 \(index + 1) 标记：\(track.title ?? "无标题") · \(track.channelLayout ?? "未知布局") · 默认：\(track.isDefault.map { $0 ? "是" : "否" } ?? "未知")")
            }
            Text("附件：\(info.attachments.map { String($0.count) } ?? "未读取")")
            ForEach(Array((info.attachments ?? []).enumerated()), id: \.offset) { index, item in
                Text("附件 \(index + 1)：\(item.filename ?? "无名称") · \(item.mimeType ?? item.codec) · \(item.isFont ? "字体" : "其他附件")")
            }
            Text("字幕流：\(info.subtitleCount)")
            ForEach(Array((info.subtitles ?? []).enumerated()), id: \.offset) { index, track in
                Text("字幕 \(index + 1)：\(track.codec) · \(track.language) · \(track.title ?? "无标题") · 默认 \(track.isDefault ? "是" : "否") · 强制 \(track.isForced ? "是" : "否")")
            }
        }.foregroundStyle(.secondary)
    }
}
