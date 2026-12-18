import SwiftUI
import CompressorCore

struct BatchWorkspace: View {
    @Bindable var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmBatchReplace = false
    private var inputBytes: Int64 { store.selectedJobs.reduce(0) { $0 + $1.source.bytes } }
    private var analyzedJobs: [Job] { store.selectedJobs.filter { $0.analysis != nil } }
    private var totalPlannedRange: ClosedRange<Int64>? {
        let ranges = store.selectedJobs.compactMap { job -> ClosedRange<Int64>? in
            if let result = job.result { return result.bytes...result.bytes }
            if let estimate = job.estimate { return estimate.lower...estimate.upper }
            return store.resolvedPlan(for: job)?.expectedBytes
        }
        guard ranges.count == store.selectedJobs.count, !ranges.isEmpty else { return nil }
        return ranges.reduce(0) { $0 + $1.lowerBound }...ranges.reduce(0) { $0 + $1.upperBound }
    }
    private var allDone: Bool {
        !store.selectedJobs.isEmpty && store.selectedJobs.allSatisfy { $0.result != nil }
    }
    private var actualOutputBytes: Int64? {
        allDone ? store.selectedJobs.reduce(0) { $0 + ($1.result?.bytes ?? 0) } : nil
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
                WorkspaceCard(title: "批量压缩概览", icon: "chart.pie.fill") {
                    HStack(alignment: .center, spacing: 24) {
                        CompressionRatioDonutView(
                            inputBytes: inputBytes,
                            outputBytes: actualOutputBytes,
                            estimateRange: totalPlannedRange,
                            isActual: allDone,
                            size: 118
                        )
                        VStack(alignment: .leading, spacing: 12) {
                            SizeComparisonBarView(
                                inputBytes: inputBytes,
                                outputBytes: actualOutputBytes,
                                estimateRange: totalPlannedRange,
                                isActual: allDone
                            )
                            HStack(spacing: 10) {
                                MetricTile(title: "已分析", value: "\(store.selectedJobs.filter { $0.analysis != nil }.count)/\(store.selectedJobs.count)")
                                MetricTile(title: "需要调整", value: L10n.fmt("%lld 项", store.selectionIssues.count), accent: store.selectionIssues.count > 0)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                GlassEffectContainer(spacing: 10) {
                    VStack(alignment: .leading, spacing: 0) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .center, spacing: 10) {
                                primaryBatchControls
                                Spacer(minLength: 16)
                                runButton
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                primaryBatchControls
                                runButton
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        if !analyzedJobs.isEmpty {
                            Divider().padding(.horizontal, 16)
                            batchAnalysisSummaryStrip
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        Divider().padding(.horizontal, 16)
                        batchUtilityStrip
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    .modifier(GlassSurface(radius: 18))
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: analyzedJobs.count)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: store.replaceableSelectedJobs.count)
                }.disabled(store.isBusy || store.isImporting)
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
        .confirmationDialog("批量替换原文件", isPresented: $confirmBatchReplace, titleVisibility: .visible) {
            Button("移至废纸篓并替换（\(store.replaceableSelectedJobs.count) 项）", role: .destructive) {
                store.replaceOriginals(ids: store.replaceableSelectedJobs.map(\.id))
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将用压缩后的成片替换已完成的 \(store.replaceableSelectedJobs.count) 个原文件，原文件会移至废纸篓以便随时恢复。")
        }
    }
    private var primaryBatchControls: some View {
        HStack(alignment: .center, spacing: 10) {
            AnalyzeButton(store: store)
            RecommendedButton(store: store)
            EstimateButton(store: store)
        }
    }
    private var batchAnalysisSummaryStrip: some View {
        let downscaleCount = analyzedJobs.filter { $0.analysis?.suggestsHalfSize == true }.count
        let fpsCount = analyzedJobs.filter { $0.analysis?.suggestedFPS != nil }.count
        return HStack(alignment: .center, spacing: 12) {
            Label("已完成 \(analyzedJobs.count)/\(store.selectedJobs.count) 项画面分析", systemImage: "sparkles")
                .font(.caption.weight(.medium))
            if downscaleCount > 0 {
                Text("\(downscaleCount) 项可降尺寸")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if fpsCount > 0 {
                Text("\(fpsCount) 项可降帧率")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("现可点击「采用建议」应用推荐参数")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
    private var batchUtilityStrip: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button("预设", systemImage: "slider.horizontal.3") { store.showPresets = true }
                Button("转码前检查", systemImage: "checklist", action: store.checkSelectedBeforeEncoding)
                    .disabled(!store.canStartWork)
                Button(action: store.undoSettings) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .help("撤销上次整组设置操作")
                .disabled(!store.canUndoSettings)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            Spacer(minLength: 12)
            if store.retryableSelectionCount > 0 {
                Button("重试 \(store.retryableSelectionCount) 项", systemImage: "arrow.clockwise", action: store.retrySelection)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!store.canStartWork)
            }
            if !store.replaceableSelectedJobs.isEmpty {
                Button {
                    confirmBatchReplace = true
                } label: {
                    Label("替换原文件（\(store.replaceableSelectedJobs.count)）", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("用本次压缩成片替换已完成项的原文件，原文件会安全移至废纸篓。")
            }
        }
    }
    private var runButton: some View {
        Button("转码所选 \(store.selectedJobs.count) 项", systemImage: "play.fill", action: store.startSelected)
            .buttonStyle(.glassProminent)
            .controlSize(.regular)
            .fixedSize()
            .disabled(!store.canStartWork)
            .help("处理所有选中项，包含选中的已完成项；只重试失败或取消项请使用重试按钮。")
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
