import SwiftUI
import CompressorCore

struct ExportOptions: View {
    @Bindable var store: AppStore
    var body: some View {
        Picker("保存位置", selection: $store.exportLocation) {
            ForEach(ExportLocation.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        if store.exportLocation == .folder {
            LabeledContent("文件夹", value: store.outputFolder?.path ?? L10n.tr("尚未选择"))
            Button("选择文件夹…", action: store.chooseOutput)
        }
        Toggle("文件名后加入 -compressed", isOn: $store.compressedSuffix)
        Picker("任务失败时", selection: $store.failurePolicy) {
            ForEach(BatchFailurePolicy.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        Text("下次转码时生效。重名文件自动编号，不覆盖已有文件。")
            .font(.caption).foregroundStyle(.secondary)
        if let job = store.selected, let url = store.outputURL(for: job) {
            LabeledContent("所选首项预览") { Text(url.path).textSelection(.enabled) }
        }
    }
}

struct ExportSettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack { Text("导出设置").font(.title2.bold()); Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(20)
            Form { Section("位置与文件名") { ExportOptions(store: store) }.disabled(store.isBusy) }.formStyle(.grouped)
        }.frame(width: 590, height: 410)
    }
}

struct JobProgressView: View {
    let job: Job
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: job.progress)
            ViewThatFits(in: .horizontal) {
                HStack { Text(job.progress, format: .percent.precision(.fractionLength(1))); Spacer(); Text(detail) }
                Text(detail)
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
    private var detail: String {
        if job.status == .paused { return L10n.tr("已暂停 · 保留编码进度") }
        guard let stats = job.statistics else { return L10n.tr("准备中 · FPS / ETA 待计算") }
        if let preparation = stats.preparation { return L10n.tr(preparation) }
        if stats.verifying { return L10n.tr("编码完成 · 正在校验输出") }
        let fps = stats.fps.map { L10n.fmt("近期 %.1f fps", $0) } ?? L10n.tr("FPS 待计算")
        let speed = stats.speed.map { String(format: "%.2f×", $0) } ?? "—"
        let eta = stats.eta.map(Display.seconds) ?? L10n.tr("计算中")
        return "\(fps) · \(speed) · ETA \(eta)"
    }
}

struct QueueProgressView: View {
    @Bindable var store: AppStore
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(store.isPaused ? "队列已暂停" : store.isCancelling ? "正在停止队列" : "正在处理", systemImage: store.isPaused ? "pause.circle" : "waveform.path")
                    .font(.headline)
                Text("已处理 \(store.runFinishedCount)/\(store.runIDs.count) 项").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(store.isPaused ? "继续" : "暂停", systemImage: store.isPaused ? "play.fill" : "pause.fill", action: store.togglePause)
                Menu {
                    Button(store.stopAfterCurrent ? "取消预定停止，继续队列" : "当前项结束后停止", action: store.toggleStopAfterCurrent)
                    Divider()
                    Button("立即取消当前项并停止", action: store.cancel)
                } label: { Label("停止", systemImage: "stop.fill") }
            }.disabled(store.isCancelling)
            if store.stopAfterCurrent {
                Text(store.isPaused ? "已预定当前项后停止；需先继续当前项。" : "当前项编码与复核结束后停止，剩余任务保留。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(store.activity).font(.caption).lineLimit(1)
            if let job = store.activeJob { JobProgressView(job: job) }
            HStack {
                Text("队列进度").font(.caption2).foregroundStyle(.secondary)
                ProgressView(value: store.queueProgress)
            }
        }.padding(16).modifier(GlassSurface(radius: 16))
    }
}

struct RemainingQueueView: View {
    @Bindable var store: AppStore
    var body: some View {
        HStack(spacing: 12) {
            Label("上轮 \(store.remainingRunIDs.count) 项尚未开始", systemImage: "list.bullet.rectangle")
            Spacer()
            Button("继续剩余任务", action: store.continueRemaining).buttonStyle(.glass).disabled(!store.canStartWork)
                .help("按这些任务的当前设置执行；不包含上轮失败或取消的当前项。")
            Button(action: store.dismissRemaining) { Image(systemName: "xmark") }.buttonStyle(.borderless)
                .help("收起本次续跑入口，任务仍保留在列表中。")
        }.font(.caption).padding(12).modifier(GlassSurface(radius: 14))
    }
}

struct RecommendedButton: View {
    @Bindable var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var hasAnalysis: Bool {
        store.selectedJobs.contains { $0.analysis != nil }
    }
    private var canAdjustCRFOnly: Bool {
        store.selectedJobs.contains { $0.analysis != nil && $0.settings.usesCRF }
    }
    private var isEnabled: Bool {
        !store.isBusy && !store.isImporting && !store.selectionIDs.isEmpty && hasAnalysis
    }
    var body: some View {
        Menu {
            Button("采用全部推荐（编码、质量与色彩）") { store.applyRecommended() }
            Button("仅更新建议质量（CRF）", action: store.recommendSelectedQuality)
                .disabled(!canAdjustCRFOnly || !store.canStartWork)
            Button("同时采用现有采样的降采样建议") { store.applyRecommended(includeAnalysis: true) }
            Divider()
            Text("采样可能误判细节与帧率，应用后请比较画质。")
        } label: {
            Label("采用建议", systemImage: "sparkles")
        } primaryAction: {
            store.applyRecommended()
        }
        .menuStyle(.borderedButton)
        .controlSize(.regular)
        .fixedSize()
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.6)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: isEnabled)
        .help(hasAnalysis
              ? "基于画面分析结果采用推荐编码、质量与色彩（优先 AV1，跟随源位深、保留 HDR）；支持整组撤销。"
              : "请先完成「分析画面」，分析完成后即可采用推荐参数。")
    }
}

struct EstimateButton: View {
    @Bindable var store: AppStore
    var body: some View {
        Menu {
            Button("快速估算 · 单片段，最多 2 秒") { store.analyze(estimate: true, sampling: .quick) }
            Button("多片段估算 · 最多 3 × 4 秒") { store.analyze(estimate: true, sampling: .representative) }
            Divider()
            Button("重新快速估算（不使用缓存）") { store.analyze(estimate: true, sampling: .quick, force: true) }
            Button("清理试编码预览缓存", action: store.clearTrialPreview)
        } label: {
            Label("试编码", systemImage: "gauge.with.dots.needle.33percent")
        } primaryAction: {
            store.analyze(estimate: true, sampling: .quick)
        }
        .menuStyle(.borderedButton)
        .controlSize(.regular)
        .fixedSize()
        .disabled(store.isBusy || store.isImporting || !store.selectionIssues.isEmpty)
        .help("单项试编码会保留片段供画面对比，设置未变时复用结果；菜单可选多片段或重新估算。")
    }
}

struct AnalyzeButton: View {
    @Bindable var store: AppStore
    var body: some View {
        Menu {
            Button("分析全部所选文件") { store.analyze(estimate: false) }
            Button("仅分析未完成项") { store.analyze(estimate: false, onlyUnanalyzed: true) }
                .disabled(!store.selectedJobs.contains { $0.analysis == nil })
        } label: {
            Label(store.isMultipleSelection ? "分析 \(store.selectedJobs.count) 项" : "分析画面", systemImage: "waveform.path")
        } primaryAction: { store.analyze(estimate: false) }
        .menuStyle(.borderedButton)
        .controlSize(.regular)
        .fixedSize()
        .disabled(!store.canStartWork || store.selectionIDs.isEmpty)
        .help("逐文件分析，不修改转码设置。支持暂停和取消。")
    }
}

struct SourceRecoveryView: View {
    @Bindable var store: AppStore
    let request: SourceRecoveryRequest
    @State private var relinkComparison = false
    private var settingsIssue: String? {
        guard var job = store.jobs.first(where: { $0.id == request.jobID }) else { return nil }
        job.source = request.replacement
        return store.validationMessage(job)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("确认原文件位置").font(.title2.bold())
            VStack(alignment: .leading, spacing: 8) {
                Text("原位置").font(.caption).foregroundStyle(.secondary)
                Text(request.original.url.path).lineLimit(3).textSelection(.enabled)
                Text("新位置").font(.caption).foregroundStyle(.secondary)
                Text(request.replacement.url.path).lineLimit(3).textSelection(.enabled)
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow { Text("参数"); Text("原记录"); Text("所选文件") }.fontWeight(.semibold)
                GridRow { Text("画面"); Text(geometry(request.original)); Text(geometry(request.replacement)) }
                GridRow { Text("时长"); Text(Display.seconds(request.original.duration)); Text(Display.seconds(request.replacement.duration)) }
                GridRow { Text("大小"); Text(Display.bytes(request.original.bytes)); Text(Display.bytes(request.replacement.bytes)) }
                GridRow { Text("音轨"); Text("\(request.original.audio.count)"); Text("\(request.replacement.audio.count)") }
            }.font(.callout).monospacedDigit()
            Text("保留编码设置，清除分析和试编码结果；不会自动开始转码。")
                .font(.callout).foregroundStyle(.secondary)
            if let issue = settingsIssue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            if request.canRelinkComparison {
                Toggle("我确认是同一原片，并更新上次成片的对比位置", isOn: $relinkComparison)
                Text("参数一致不代表内容相同。未勾选时，成片对比保留原位置。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if request.comparison != nil {
                Text("上次成片保留在历史对比中，原片关联不变。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("取消") { store.sourceRecoveryRequest = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("采用此位置") { store.confirmSourceRecovery(request, relinkComparison: relinkComparison) }
                    .buttonStyle(.glassProminent)
            }
        }.padding(24).frame(width: 620).disabled(store.isBusy || store.isClosing)
    }
    private func geometry(_ info: MediaInfo) -> String {
        "\(info.displayWidth) × \(info.displayHeight) · \(Display.fps(info.fps)) fps"
    }
}

struct PreparationProgressView: View {
    @Bindable var store: AppStore
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(store.isCancelling ? "正在取消" : store.isPaused ? "已暂停" : store.isAnalyzing ? "正在分析画面" : "正在准备", systemImage: store.isPaused ? "pause.circle" : "sparkle.magnifyingglass")
                    .font(.headline)
                Spacer()
                Button(store.isPaused ? "继续" : "暂停", systemImage: store.isPaused ? "play.fill" : "pause.fill", action: store.togglePause)
                Button("取消", systemImage: "stop.fill", action: store.cancel)
            }.disabled(store.isCancelling)
            Text(store.activity).font(.caption).lineLimit(1)
            if store.isImporting {
                HStack { Text("已处理 \(store.importProcessed)/\(store.importTotal) 项"); Spacer(); Text("当前文件阶段") }.font(.caption2).foregroundStyle(.secondary)
            }
            if store.isAnalyzing {
                HStack { Text("已处理 \(store.analysisProcessed)/\(store.analysisTotal) 项"); Spacer(); Text("当前文件") }
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            ProgressView(value: store.preparationProgress?.fraction ?? 0)
            HStack {
                Text(store.isPaused ? "保留当前采样进度；继续后接着处理" : store.preparationProgress?.message ?? "准备中")
                    .lineLimit(1)
                Spacer()
                if let start = store.preparationStartedAt {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        Text("本项耗时 \(Display.seconds(context.date.timeIntervalSince(start)))")
                    }.help("包含暂停与解码定位时间")
                }
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }.padding(16).modifier(GlassSurface(radius: 16))
    }
}
