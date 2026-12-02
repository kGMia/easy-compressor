import SwiftUI
import Observation
import CompressorCore

@Observable @MainActor
final class EngineStore {
    var tools: EngineTools?
    var message = L10n.tr("正在检测转码引擎…")
    var isConnecting = false
    var isDownloading = false
    var downloadProgress: PreparationProgress?
    var downloadError: String?
    var filterCatalog = ""
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadControl: EncodingControl?

    func connect(force: Bool = false, isClosing: Bool, onBeforeReset: () -> Void, onAfterConnect: () -> Void) async {
        guard !isConnecting, !isDownloading, !isClosing else { return }
        guard force || tools == nil else { return }
        isConnecting = true
        defer { isConnecting = false }
        onBeforeReset()
        tools = nil
        do {
            let discovered = try await EngineTools.discover(directory: UserDefaults.standard.string(forKey: "engineFolder"))
            tools = discovered
            message = L10n.tr("FFmpeg 已就绪")
            filterCatalog = discovered.filters.sorted().joined(separator: "  ·  ")
        } catch {
            message = error.localizedDescription
        }
        onAfterConnect()
    }

    func download(canStart: Bool, isClosing: @escaping @MainActor () -> Bool,
                  onNotice: @escaping @MainActor (String) -> Void,
                  onActivated: @escaping @MainActor () -> Void,
                  onFinished: @escaping @MainActor () -> Void) {
        guard tools == nil, !isConnecting, !isDownloading, canStart else { return }
        let control = EncodingControl()
        downloadControl = control
        isDownloading = true
        downloadError = nil
        downloadProgress = .init(fraction: 0, message: L10n.tr("准备下载"))
        downloadTask = Task {
            var installed: URL?
            var activated = false
            defer {
                if !activated, let installed { try? FileManager.default.removeItem(at: installed) }
                isDownloading = false
                downloadControl = nil
                downloadTask = nil
                onFinished()
            }
            do {
                let root = URL.applicationSupportDirectory.appendingPathComponent("Compressor/Engines", isDirectory: true)
                let folder = try await ManagedEngineInstaller.install(in: root, control: control) { [weak engine = self] update in
                    Task { @MainActor [weak engine] in
                        guard let engine, engine.downloadControl === control else { return }
                        guard update.fraction >= (engine.downloadProgress?.fraction ?? 0) else { return }
                        engine.downloadProgress = update
                    }
                }
                installed = folder
                try Task.checkCancellation()
                downloadProgress = .init(fraction: 0.98, message: L10n.tr("检测编码器与滤镜"))
                let discovered = try await EngineTools.discover(directory: folder.path, control: control)
                try Task.checkCancellation()
                guard !isClosing(), discovered.ffmpeg.deletingLastPathComponent() == folder else { throw CancellationError() }
                UserDefaults.standard.set(folder.path, forKey: "engineFolder")
                tools = discovered
                activated = true
                filterCatalog = discovered.filters.sorted().joined(separator: "  ·  ")
                message = L10n.fmt("FFmpeg %@ 已就绪", ManagedEngineInstaller.version)
                downloadProgress = nil
                onActivated()
                onNotice(L10n.tr("转码引擎已安装，可以添加视频"))
            } catch {
                downloadProgress = nil
                if Task.isCancelled || error is CancellationError {
                    onNotice(L10n.tr("已取消引擎下载"))
                } else {
                    downloadError = L10n.fmt("%@\n可重试下载，或选择已有 FFmpeg 目录。", error.localizedDescription)
                }
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadControl?.cancel()
    }

    func chooseDirectory(canChoose: Bool, onChosen: @escaping @MainActor () -> Void) {
        guard canChoose, !isDownloading, !isConnecting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = L10n.tr("选择包含 ffmpeg 与 ffprobe 可执行文件的目录。")
        if panel.runModal() == .OK {
            UserDefaults.standard.set(panel.url?.path, forKey: "engineFolder")
            onChosen()
        }
    }
}
