import SwiftUI
import CompressorCore

struct BatchWorkspace: View {
    @Bindable var store: AppStore
    private var inputBytes: Int64 { store.selectedJobs.reduce(0) { $0 + $1.source.bytes } }
    private var plannedBytes: String {
        let ranges = store.selectedJobs.compactMap { job -> ClosedRange<Int64>? in
            if let estimate = job.estimate { return estimate.lower...estimate.upper }
            return store.resolvedPlan(for: job)?.expectedBytes
        }
        guard ranges.count == store.selectedJobs.count else { return L10n.tr("待调整") }
        return "\(Display.bytes(ranges.reduce(0) { $0 + $1.lowerBound })) – \(Display.bytes(ranges.reduce(0) { $0 + $1.upperBound }))"
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("批量处理").font(.system(.title, design: .rounded, weight: .bold))
                        Text("已选择 \(store.selectedJobs.count) 个文件 · 右侧设置会同步到所有选中项").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "square.stack.3d.up.fill").font(.largeTitle).foregroundStyle(.tint)
                }
                HStack(spacing: 10) {
                    MetricTile(title: "原始总大小", value: Display.bytes(inputBytes))
                    MetricTile(title: "预计总大小", value: plannedBytes)
                    MetricTile(title: "需要调整", value: L10n.fmt("%lld 项", store.selectionIssues.count), accent: true)
                }
                HStack(spacing: 12) {
                    RecommendedButton(store: store).fixedSize()
                    Text("逐文件推荐质量与色彩设置，支持整组撤销。").font(.caption).foregroundStyle(.secondary)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { actions; Spacer(); runButton }
                    VStack(alignment: .leading, spacing: 12) { actions; runButton }
                }.disabled(store.isBusy || store.isImporting)
                WorkspaceCard(title: "画面分析", icon: "waveform.path") {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("已分析 \(store.selectedJobs.filter { $0.analysis != nil }.count)/\(store.selectedJobs.count) 项").font(.headline)
                            Text("按文件提供尺寸、帧率和质量建议。").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        AnalyzeButton(store: store)
                    }
                    if store.selectedJobs.contains(where: { $0.analysis != nil && $0.settings.usesCRF }) {
                        Button("采用所选文件的建议质量", action: store.recommendSelectedQuality)
                            .disabled(!store.canStartWork)
                        Text("仅调整软件恒定质量任务的 CRF。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                WorkspaceCard(title: "逐项计划", icon: "list.bullet.rectangle") {
                    Text("规则按文件分别计算。点击文件名查看预览。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(store.selectedJobs) { job in
                        VStack(alignment: .leading, spacing: 7) {
                            Button { store.selection = job.id } label: { Text(job.source.url.lastPathComponent).font(.headline).lineLimit(1) }.buttonStyle(.plain)
                            HStack {
                                Text("\(job.source.displayWidth) × \(job.source.displayHeight) · \(Display.fps(job.source.fps)) fps").foregroundStyle(.secondary)
                                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                                if let plan = store.resolvedPlan(for: job) {
                                    Text("\(plan.width) × \(plan.height) · \(Display.fps(plan.fps)) fps · \(job.settings.codec.rawValue)")
                                } else { Text("设置待调整").foregroundStyle(.orange) }
                            }.font(.caption).monospacedDigit()
                            if let error = store.validationMessage(job) { Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange) }
                            if job.status == .running || job.status == .paused { JobProgressView(job: job) }
                            if job.error != nil { JobFailureView(store: store, job: job) }
                            if let analysis = job.analysis {
                                if job.settings.usesCRF {
                                    let quality = Planner.recommend(job.source, settings: job.settings, analysis: analysis, preset: store.qualityRecommendationPreset)
                                    DisclosureGroup("已分析 · 建议 CRF \(Int(quality.crf))") {
                                        AnalysisSummary(analysis: analysis).padding(.top, 8)
                                        Text(quality.explanation).font(.caption).foregroundStyle(.secondary)
                                    }.font(.caption)
                                } else {
                                    DisclosureGroup("画面分析") { AnalysisSummary(analysis: analysis).padding(.top, 8) }
                                        .font(.caption)
                                }
                            } else if let error = job.analysisError {
                                DisclosureGroup("分析失败") { Text(error).textSelection(.enabled) }
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            HStack {
                                Text(LocalizedStringKey(job.status.rawValue))
                                Spacer()
                                if let result = job.result { Text("实际 \(Display.bytes(result.bytes)) · 占原文件 \(Display.sizeRatio(input: job.source.bytes, output: result.bytes))") }
                                else if let estimate = job.estimate { Text("试编码估算 \(Display.bytes(estimate.lower)) – \(Display.bytes(estimate.upper))") }
                            }.font(.caption2).foregroundStyle(.secondary)
                        }.padding(.vertical, 6)
                        Divider()
                    }
                }
                Text("⌘ 点选增减项目 · Shift＋方向键扩展选择 · ⌘⌫ 从队列移除 · 队列内 ⌘Z 撤销移除")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(24).frame(maxWidth: 1080).frame(maxWidth: .infinity)
        }
    }
    private var actions: some View {
        HStack(spacing: 10) {
            Button("预设", systemImage: "slider.horizontal.3") { store.showPresets = true }
            EstimateButton(store: store)
            Button("转码前检查", systemImage: "checklist", action: store.checkSelectedBeforeEncoding)
                .disabled(!store.canStartWork)
            Button(action: store.undoSettings) { Image(systemName: "arrow.uturn.backward") }.help("撤销上次整组设置操作").disabled(!store.canUndoSettings)
        }.buttonStyle(.borderless).controlSize(.small).padding(12).modifier(GlassSurface())
    }
    private var runButton: some View {
        HStack {
            if store.retryableSelectionCount > 0 {
                Button("重试 \(store.retryableSelectionCount) 项", systemImage: "arrow.clockwise", action: store.retrySelection)
                    .buttonStyle(.glass).disabled(!store.canStartWork)
            }
            Button("转码所选 \(store.selectedJobs.count) 项", systemImage: "play.fill", action: store.startSelected)
                .buttonStyle(.glassProminent).disabled(!store.canStartWork)
                .help("处理所有选中项，包含选中的已完成项；只重试失败或取消项请使用重试按钮。")
        }
    }
}

struct PreflightReportView: View {
    @Bindable var store: AppStore
    let report: PreflightReport
    private var orderedEntries: [PreflightEntry] {
        report.entries.filter { !$0.canEncode } + report.entries.filter(\.canEncode)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("转码检查").font(.title2.bold())
                    Text("\(report.readyIDs.count) 项可转码 · \(report.blockedIDs.count) 项需调整")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { store.preflightReport = nil }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(orderedEntries) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: entry.canEncode ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(entry.canEncode ? .green : .orange)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(entry.source.lastPathComponent).font(.headline).lineLimit(2)
                                    .help(entry.source.path)
                                if let summary = entry.outputSummary {
                                    Text(summary).font(.caption).foregroundStyle(.secondary)
                                }
                                if let folder = entry.folder {
                                    Label(folder.path, systemImage: "folder").font(.caption)
                                        .foregroundStyle(.secondary).lineLimit(2).help(folder.path)
                                }
                                ForEach(entry.issues.indices, id: \.self) { index in
                                    Text(entry.issues[index]).font(.callout).foregroundStyle(.orange)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }
                        Divider()
                    }
                }.padding(.trailing, 8)
            }
            Text("按现有媒体信息检查设置与文件访问；转码时会再次检查源文件。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if !report.blockedIDs.isEmpty {
                    Button("选中需调整项") { store.selectPreflightIssues(report) }
                }
                Spacer()
                Button(report.blockedIDs.isEmpty ? "开始转码" : "仅转码通过项（\(report.readyIDs.count)）") {
                    store.startPreflightReady(report)
                }.buttonStyle(.glassProminent).disabled(report.readyIDs.isEmpty)
            }
        }.padding(24).frame(width: 640, height: 520).disabled(store.isClosing)
    }
}
