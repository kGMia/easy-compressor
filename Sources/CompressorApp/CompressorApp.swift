import SwiftUI
import AppKit
import UserNotifications
import CompressorCore

@MainActor
enum SystemFeedback {
    private static var lastRenderedProgress: Double = -1
    private static var lastRenderedPaused = false
    private static var isShowingProgress = false

    static func updateDockProgress(active: Bool, progress: Double, paused: Bool) {
        let clamped = min(1, max(0, progress))
        if !active {
            guard isShowingProgress else { return }
            isShowingProgress = false
            lastRenderedProgress = -1
            lastRenderedPaused = false
            NSApp.dockTile.contentView = nil
            NSApp.dockTile.display()
            return
        }
        if isShowingProgress, paused == lastRenderedPaused, abs(clamped - lastRenderedProgress) < 0.01 { return }
        isShowingProgress = true
        lastRenderedProgress = clamped
        lastRenderedPaused = paused
        let view = (NSApp.dockTile.contentView as? DockProgressView)
            ?? DockProgressView(frame: NSRect(origin: .zero, size: NSApp.dockTile.size))
        view.progress = clamped
        view.isPaused = paused
        NSApp.dockTile.contentView = view
        NSApp.dockTile.display()
    }

    static func prepareNotifications() {
        guard canUseUserNotifications else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func notifyBatchFinished(title: String, body: String, notifyUser: Bool) {
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
        guard notifyUser, canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "batch-complete-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }
}

private final class DockProgressView: NSView {
    var progress: Double = 0 { didSet { needsDisplay = true } }
    var isPaused = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage.draw(in: bounds)
        let width = bounds.width * 0.78
        let height = max(10, bounds.height * 0.12)
        let rect = NSRect(x: (bounds.width - width) / 2, y: bounds.height * 0.11, width: width, height: height)
        let radius = height / 2
        let trackPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.black.withAlphaComponent(0.72).setFill()
        trackPath.fill()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()

        let inset = rect.insetBy(dx: 2, dy: 2)
        let fillWidth = max(inset.height, inset.width * CGFloat(min(1, max(0, progress))))
        let fillRect = NSRect(x: inset.minX, y: inset.minY, width: min(inset.width, fillWidth), height: inset.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: inset.height / 2, yRadius: inset.height / 2)
        (isPaused ? NSColor.systemOrange : NSColor.controlAccentColor).setFill()
        fillPath.fill()
    }
}

@main
struct CompressorApp: App {
    @State private var store = AppStore()
    @NSApplicationDelegateAdaptor(CompressorDelegate.self) private var delegate
    var body: some Scene {
        WindowGroup {
            WorkspaceView(store: store)
                .frame(minWidth: 1100, minHeight: 730)
                .environment(\.locale, store.appLanguage.locale)
                .task { await store.connect() }
                .onAppear { delegate.attach(store) }
        }
        .defaultSize(width: 1380, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加视频…") { store.importFiles() }.keyboardShortcut("o").disabled(!store.canStartWork)
            }
            CommandMenu("转码") {
                Button("预设库…") { store.showPresets = true }.disabled(store.isClosing)
                Divider()
                Button(store.isPaused ? "继续队列" : "开始队列") { store.start() }.keyboardShortcut("r").disabled(store.isPaused ? !store.canPause || store.isClosing : !store.canStartWork || store.readyCount == 0)
                Button(store.isPaused ? "继续当前操作" : "暂停当前操作") { store.togglePause() }.keyboardShortcut("p", modifiers: [.command, .shift]).disabled(store.isClosing || !store.canPause)
                Button("取消当前操作") { store.cancel() }.keyboardShortcut(".").disabled(store.isClosing || !store.isBusy && !store.isImporting && !store.isReadingComparison)
                Button(store.stopAfterCurrent ? "取消预定停止" : "当前项结束后停止", action: store.toggleStopAfterCurrent)
                    .disabled(store.isClosing || !store.isEncoding || store.isCancelling)
                Button("继续上轮剩余任务", action: store.continueRemaining)
                    .disabled(!store.canStartWork || store.remainingRunIDs.isEmpty)
                Button("导出设置…") { store.showExportSettings = true }.disabled(store.isClosing || store.isBusy)
                Divider()
                Button("转码所选项") { store.startSelected() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!store.canStartWork || store.selection == nil)
                Button("检查所选转码任务…", action: store.checkSelectedBeforeEncoding)
                    .disabled(!store.canStartWork || store.selectionIDs.isEmpty)
                Button("重新定位原文件…", action: store.relocateSelectedSource)
                    .disabled(!store.canStartWork || store.selectedJobs.count != 1)
                Button("分析所选画面") { store.analyze(estimate: false) }
                    .keyboardShortcut("a", modifiers: [.command, .shift]).disabled(!store.canStartWork || store.selectionIDs.isEmpty)
                Button("重试所选失败 / 取消项", action: store.retrySelection).disabled(store.isClosing || !store.canStartWork || store.retryableSelectionCount == 0)
                Button("重试全部失败项", action: store.retryFailed).disabled(store.isClosing || !store.canStartWork || store.failedCount == 0)
                Button("撤销设置修改") { store.undoSettings() }.keyboardShortcut("z", modifiers: [.command, .option]).disabled(store.isClosing || store.isBusy || !store.canUndoSettings)
                Button("复制为新任务") { store.duplicateSelection() }.keyboardShortcut("d").disabled(store.isClosing || store.isBusy || store.selection == nil)
                Button("清除已完成项") { store.clearCompleted() }.disabled(store.isClosing || store.isBusy)
                Divider()
                Button("从队列移除所选项（队列内 ⌘⌫）") { store.removeSelection() }.disabled(store.isClosing || store.isBusy || store.isImporting || store.selectionIDs.isEmpty)
                Button("撤销队列移除") { store.undoRemoval() }.disabled(store.isClosing || store.isBusy || store.isImporting || !store.canUndoRemoval)
            }
        }
        Settings {
            EngineSettingsView(store: store)
                .environment(\.locale, store.appLanguage.locale)
        }
    }
}

@MainActor
final class CompressorDelegate: NSObject, NSApplicationDelegate {
    weak var store: AppStore?
    private var pendingURLs: [URL] = []
    func attach(_ store: AppStore) {
        self.store = store
        if !pendingURLs.isEmpty {
            let urls = pendingURLs; pendingURLs = []
            store.openFromSystem(urls)
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        // Finder may send documents before SwiftUI creates the first workspace.
        if let store { store.openFromSystem(urls) }
        else { pendingURLs += urls }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        guard !store.isClosing else { return .terminateLater }
        store.isClosing = true
        store.cancelComparisonReads()
        store.cancelEngineDownload()
        store.cancel()
        Task {
            // Wait for the engine to resume/terminate and remove its partial file.
            while store.isBusy || store.isImporting || store.isReadingComparison || store.isDownloadingEngine { try? await Task.sleep(for: .milliseconds(100)) }
            SystemFeedback.updateDockProgress(active: false, progress: 0, paused: false)
            store.cleanupPreviews()
            let saved = await store.flushQueue()
            if !saved { store.isClosing = false }
            sender.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }
}

struct EngineSettingsView: View {
    @Bindable var store: AppStore
    @State private var copiedBrewCommand = false
    private var appVersionLabel: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }
    var body: some View {
        Form {
            Section("转码引擎") {
                LabeledContent("状态", value: store.engineMessage)
                if let tools = store.tools { Text(tools.ffmpeg.path).font(.caption).textSelection(.enabled) }
                if let tools = store.tools {
                    LabeledContent("HDR → SDR") {
                        Text(tools.filters.contains("zscale") && tools.filters.contains("tonemap") ? "支持" : "当前引擎不支持")
                    }
                }
                HStack {
                    Button("选择已有引擎…", action: store.chooseEngine)
                    Button("重新检测") { Task { await store.connect(force: true) } }
                }.disabled(store.isBusy || store.isImporting || store.isDownloadingEngine || store.isConnectingEngine)
                if store.tools == nil {
                    engineDownload
                } else {
                    Text("编码器与滤镜以当前引擎支持为准。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("分析") {
                Toggle("导入后自动采样分析", isOn: $store.autoAnalyze)
                Text("关闭可加快导入；也可选中多个文件后批量分析。").font(.caption).foregroundStyle(.secondary)
                Picker("推荐质量倾向", selection: $store.qualityRecommendationPreset) {
                    ForEach(QualityRecommendationPreset.allCases) { preset in
                        Text(LocalizedStringKey(preset.rawValue)).tag(preset)
                    }
                }.pickerStyle(.segmented)
                Text(LocalizedStringKey(store.qualityRecommendationPreset.description)).font(.caption).foregroundStyle(.secondary)
                let deviceProfile = AnalysisSamplingProfile.forDevice(duration: 60)
                LabeledContent("当前设备采样档位") {
                    Text("\(L10n.tr(deviceProfile.label))（最多 \(deviceProfile.windowCount) 窗口 · 每窗 \(deviceProfile.spatialFramesPerWindow) 帧）")
                }.font(.caption)
            }
            Section("外观与语言") {
                Picker("界面语言", selection: $store.appLanguage) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                Text("切换后界面立即生效；顶部菜单栏等系统项重启应用后更新。").font(.caption).foregroundStyle(.secondary)
            }
            Section("系统与后台处理") {
                Toggle("处理视频时防止系统空闲睡眠", isOn: $store.preventIdleSleep)
                Text("暂停或结束后恢复正常睡眠。屏幕仍可自动关闭。").font(.caption).foregroundStyle(.secondary)
                Toggle("后台转码完成时发送系统通知", isOn: $store.notifyOnCompletion)
                Text("应用位于后台时在 Dock 显示进度，本轮转码结束后推送汇总通知。").font(.caption).foregroundStyle(.secondary)
            }
            Section("文件") {
                ExportOptions(store: store).disabled(store.isBusy)
            }
            Section("关于与开源许可") {
                LabeledContent("版本", value: appVersionLabel)
                LabeledContent("运行环境", value: "Apple Silicon (arm64) · macOS 26+")
                LabeledContent("主程序协议", value: "MIT License")
                Text("EasyCompressor 不静态链接或打包 FFmpeg，而是以独立外部进程调用您本机或按需下载的 ffmpeg / ffprobe。FFmpeg 依据所选编译配置受 LGPL 2.1+ 或 GPL 2.0+/3.0 协议约束（启用 libx264 / libx265 等组件时为 GPL）。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    Link("FFmpeg 开源许可与法务说明", destination: ManagedEngineInstaller.ffmpegLegalURL)
                    Link("Martin Riedl 构建与源码说明", destination: ManagedEngineInstaller.providerURL)
                }.font(.caption)
            }
        }.formStyle(.grouped).frame(width: 600, height: 740).disabled(store.isClosing)
    }
    private var engineDownload: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.isDownloadingEngine {
                ProgressView(value: store.engineDownloadProgress?.fraction ?? 0)
                HStack {
                    Text(store.engineDownloadProgress?.message ?? "准备下载").font(.caption).monospacedDigit()
                    Spacer()
                    Button("取消下载", action: store.cancelEngineDownload)
                }
            } else {
                Button(store.engineDownloadError == nil ? "下载并安装 FFmpeg" : "重试下载", systemImage: "arrow.down.circle", action: store.downloadEngine)
                    .buttonStyle(.glassProminent)
                    .disabled(!ManagedEngineInstaller.isSupportedArchitecture || store.isConnectingEngine || store.isBusy || store.isImporting)
            }
            Text("FFmpeg \(ManagedEngineInstaller.version) · Apple Silicon (arm64) · 包含 ffprobe（网络波动时自动重试最多 \(ManagedEngineInstaller.maxDownloadAttempts) 次）")
                .font(.caption).foregroundStyle(.secondary)
            if !ManagedEngineInstaller.isSupportedArchitecture {
                Text("当前进程不是 Apple Silicon 原生架构，请关闭 Rosetta 后重试，或改用本机 FFmpeg。")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("下载到应用专用目录，无需管理员权限；下载完成后会校验 SHA-256 摘要与代码签名。")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text("备选：在终端执行")
                    .font(.caption).foregroundStyle(.secondary)
                Text(ManagedEngineInstaller.homebrewInstallCommand)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                Button(copiedBrewCommand ? "已复制" : "复制命令") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ManagedEngineInstaller.homebrewInstallCommand, forType: .string)
                    copiedBrewCommand = true
                }.controlSize(.small)
            }
            Link("下载来源：Martin Riedl（第三方构建）", destination: ManagedEngineInstaller.providerURL).font(.caption)
            if let error = store.engineDownloadError {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }.padding(.vertical, 6)
    }
}
