import SwiftUI
import AVKit
import CompressorCore

struct GlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = 18
    var tint: Color? = nil
    var interactive = false
    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: radius))
                .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(tint ?? Color.secondary.opacity(0.3)))
        } else { content.glassEffect(.regular.tint(tint).interactive(interactive), in: .rect(cornerRadius: radius)) }
    }
}

struct WorkspaceCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(LocalizedStringKey(title), systemImage: icon).font(.headline)
            content
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.06)))
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    var accent = false
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(LocalizedStringKey(title)).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title3, design: .rounded, weight: .semibold)).monospacedDigit()
                .foregroundStyle(accent ? Color.accentColor : Color.primary).lineLimit(1).minimumScaleFactor(0.65)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(accent ? Color.accentColor.opacity(0.07) : Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
    }
}

// One session owns both the player and its pending seeks. Uses native KVO and
// periodic time observation instead of polling loops.
@MainActor @Observable
final class PreviewSession {
    private(set) var player = AVPlayer()
    var position = 0.0
    var duration = 0.0
    var ready = false
    var playing = false
    var waiting = false
    var seeking = false
    var scrubbing = false
    var failure: String?
    var notice: String?
    var speed = 1.0
    var volume = 1.0 { didSet { player.volume = Float(volume) } }
    var muted = false { didSet { player.isMuted = muted } }
    var suspended = false { didSet { if suspended { pause(); cancelSeek(); scrubbing = false } } }
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var seekID = UUID()
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var playerStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var loadTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var waitingTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var seekTimeoutTask: Task<Void, Never>?
    var canControl: Bool { ready && !suspended }

    func start(url: URL, fallbackDuration: Double) {
        stop()
        // A player that entered .failed cannot be recovered merely by replacing
        // its item. Reload gets a fresh player while preserving listening options.
        player = AVPlayer()
        player.volume = Float(volume); player.isMuted = muted
        let token = generation
        duration = fallbackDuration.isFinite ? max(0, fallbackDuration) : 0
        position = 0; failure = nil; notice = nil
        guard FileManager.default.fileExists(atPath: url.path) else {
            failure = "文件不在原位置，请检查外置磁盘或文件路径。"; return
        }
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.syncPlayerState(token: token) }
        }
        playerStatusObservation = player.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.syncPlayerState(token: token) }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.syncPlayerState(token: token) }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.ready, !self.scrubbing, !self.seeking else { return }
                let seconds = time.seconds
                if seconds.isFinite { self.position = min(max(0, seconds), self.duration) }
            }
        }
        loadTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, self.generation == token, !self.ready, self.failure == nil else { return }
            self.failure = "加载超过 20 秒，请检查文件是否可读，或尝试使用外部播放器。"
            self.stop()
        }
    }

    private func syncPlayerState(token: UUID) {
        guard generation == token, let item = player.currentItem else { return }
        if item.status == .failed || player.status == .failed {
            failure = item.error?.localizedDescription ?? player.error?.localizedDescription ?? "系统播放器无法读取此文件。"
            stop()
            return
        }
        let isReady = item.status == .readyToPlay
        if isReady && !ready {
            ready = true
            loadTimeoutTask?.cancel(); loadTimeoutTask = nil
            let actualDuration = item.duration.seconds
            if actualDuration.isFinite, actualDuration > 0 { duration = actualDuration }
        }
        guard ready else { return }
        if suspended { pause(); return }
        playing = player.timeControlStatus == .playing
        waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if waiting {
            if waitingTimeoutTask == nil {
                waitingTimeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled, let self, self.generation == token, self.waiting else { return }
                    self.pause()
                    self.notice = "播放等待较久，已暂停。可重新播放、重新加载或使用外部播放器。"
                }
            }
        } else {
            waitingTimeoutTask?.cancel(); waitingTimeoutTask = nil
        }
    }

    func pause() {
        player.pause(); playing = false; waiting = false
        waitingTimeoutTask?.cancel(); waitingTimeoutTask = nil
    }

    func togglePlayback() {
        guard canControl, !seeking else { return }
        if player.timeControlStatus != .paused { pause(); return }
        notice = nil
        if position >= max(0, duration - 0.05) { seek(to: 0, resume: true) }
        else { player.playImmediately(atRate: Float(speed)) }
    }

    func setSpeed(_ value: Double) {
        speed = value
        if canControl, player.timeControlStatus != .paused { player.playImmediately(atRate: Float(speed)) }
    }

    func beginScrubbing() {
        pause(); cancelSeek(); scrubbing = true
    }

    func seek(to target: Double, resume: Bool = false) {
        guard canControl, target.isFinite else { return }
        pause(); cancelSeek(); scrubbing = false; notice = nil
        position = min(max(0, target), duration)
        seeking = true
        let token = generation, request = seekID
        seekTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.generation == token, self.seekID == request, self.seeking else { return }
            self.cancelSeek()
            self.notice = "定位等待较久，已取消。可换一个位置或重新加载。"
        }
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.seekID == request else { return }
                self.seeking = false
                self.seekTimeoutTask?.cancel(); self.seekTimeoutTask = nil
                if finished {
                    let seconds = self.player.currentTime().seconds
                    if seconds.isFinite { self.position = min(max(0, seconds), self.duration) }
                    if resume && self.canControl { self.player.playImmediately(atRate: Float(self.speed)) }
                } else { self.notice = "本次定位未完成，可重新选择位置。" }
            }
        }
    }

    func cancelSeek() {
        // Invalidate callbacks before cancellation, including those already queued.
        seekID = UUID(); seeking = false
        seekTimeoutTask?.cancel(); seekTimeoutTask = nil
        player.currentItem?.cancelPendingSeeks()
    }

    func stop() {
        generation = UUID()
        loadTimeoutTask?.cancel(); loadTimeoutTask = nil
        waitingTimeoutTask?.cancel(); waitingTimeoutTask = nil
        seekTimeoutTask?.cancel(); seekTimeoutTask = nil
        itemStatusObservation?.invalidate(); itemStatusObservation = nil
        playerStatusObservation?.invalidate(); playerStatusObservation = nil
        timeControlObservation?.invalidate(); timeControlObservation = nil
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        pause(); cancelSeek(); scrubbing = false; ready = false
        player.replaceCurrentItem(with: nil)
    }

    func reportFailure(_ message: String) {
        failure = message
        stop()
    }
}

// Use AVKit directly: archived launches have crashed while initializing the
// system SwiftUI VideoPlayer overlay's superclass metadata.
private struct NativePreviewPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView(frame: .zero)
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}

struct EditorPlayer: View {
    let media: MediaInfo
    let tools: EngineTools?
    let trimStart: Double
    let trimEnd: Double
    var suspended = false
    @Binding var playhead: Double
    let timelineSeek: AppStore.TimelineSeek?
    @State private var pendingSeek: AppStore.TimelineSeek?
    @State private var session = PreviewSession()
    @State private var reload = 0
    @State private var forceNative = false
    @State private var openError: String?
    @State private var usingEngineFallback = false
    @State private var fallbackReason: String?
    @State private var engineImage: NSImage?
    @State private var engineLoading = false
    @State private var engineError: String?
    @State private var enginePosition = 0.0
    @State private var engineCommittedTime = 0.0
    @State private var engineScrubbing = false
    @State private var engineControl: EncodingControl?
    @State private var engineCache: [(Double, NSImage)] = []
    @State private var engineRefresh = 0
    private var url: URL { media.url }
    private var duration: Double { media.duration.isFinite ? max(0, media.duration) : 0 }
    private var lastFrameTime: Double { max(0, duration - 1 / max(1, media.fps)) }
    private var compatibility: PreviewCompatibility { PreviewCompatibility.diagnose(media) }
    private struct LoadKey: Hashable { let url: URL; let reload: Int; let forceNative: Bool; let hasTools: Bool }
    private struct FrameKey: Hashable { let url: URL; let time: Double; let refresh: Int; let active: Bool }
    private var engineFrameKey: FrameKey? {
        guard usingEngineFallback, !suspended else { return nil }
        return FrameKey(url: url, time: engineCommittedTime, refresh: engineRefresh, active: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if usingEngineFallback {
                    enginePreviewCanvas
                } else {
                    NativePreviewPlayer(player: session.player).disabled(suspended || !session.ready)
                    if let failure = session.failure {
                        VStack(spacing: 10) {
                            Label("无法在应用内预览", systemImage: "video.slash").font(.headline)
                            Text(compatibility.reason.map { "\($0)（\(failure)）" } ?? failure)
                                .font(.caption).textSelection(.enabled).lineLimit(4)
                            Text(tools == nil ? "配置 FFmpeg 引擎后可启用兼容静帧预览；此格式仍可转码。" : "此格式仍可转码，也可查看静帧对比。")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                if tools != nil { Button("改用引擎静帧预览") { activateEngineFallback(reason: compatibility.reason ?? failure) } }
                                Button("重新加载") { forceNative = true; reload += 1 }
                                externalButtons
                            }
                        }.padding(20).frame(maxWidth: 540).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    } else if !session.ready {
                        VStack(spacing: 10) { ProgressView(); Text("正在加载预览…").font(.caption) }
                            .padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
            }.frame(minHeight: 240, idealHeight: 320, maxHeight: 400).background(.black)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            VStack(spacing: 10) {
                if usingEngineFallback {
                    engineTransport
                    engineFooter
                } else {
                    transport
                    HStack(spacing: 12) {
                        Button { session.muted.toggle() } label: { Image(systemName: session.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") }
                            .buttonStyle(.plain).accessibilityLabel(session.muted ? "取消预览静音" : "预览静音")
                        Slider(value: $session.volume, in: 0...1).frame(width: 90).accessibilityLabel("预览音量")
                        Picker("倍速", selection: Binding(get: { session.speed }, set: { session.setSpeed($0) })) {
                            Text("0.5×").tag(0.5); Text("1×").tag(1.0); Text("1.5×").tag(1.5); Text("2×").tag(2.0)
                        }.frame(width: 115)
                        Spacer()
                        previewOptionsMenu
                    }.controlSize(.small)
                    if session.seeking || session.waiting {
                        HStack {
                            ProgressView().controlSize(.mini)
                            Text(session.seeking ? "正在定位画面…" : "正在等待播放…")
                            Spacer()
                            Button("取消") { session.cancelSeek(); session.pause() }
                        }.font(.caption)
                    }
                }
                if let message = openError ?? (usingEngineFallback ? nil : session.notice) {
                    Text(message).font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Label("保留片段", systemImage: "scissors").foregroundStyle(.secondary)
                    Text("\(Display.seconds(trimStart)) — \(Display.seconds(trimEnd > 0 ? trimEnd : duration))").monospacedDigit()
                    Spacer()
                    Text(usingEngineFallback ? "兼容静帧预览 · 松手取帧，可正常设入出点" : "音量与倍速仅影响预览").foregroundStyle(.secondary)
                }.font(.caption2)
            }.padding(14).modifier(GlassSurface(radius: 14)).padding(8)
        }.clipShape(RoundedRectangle(cornerRadius: 18))
            .task(id: LoadKey(url: url, reload: reload, forceNative: forceNative, hasTools: tools != nil)) {
                guard !Task.isCancelled else { return }
                openError = nil; playhead = 0; session.suspended = suspended
                engineCache.removeAll(); engineImage = nil; engineError = nil
                enginePosition = 0; engineCommittedTime = 0; engineScrubbing = false
                cancelEngineFrame()
                if !forceNative && compatibility.prefersEngineFallback && tools != nil {
                    session.stop()
                    usingEngineFallback = true
                    fallbackReason = compatibility.reason
                    engineRefresh += 1
                } else {
                    usingEngineFallback = false
                    fallbackReason = nil
                    session.start(url: url, fallbackDuration: duration)
                }
            }
            .task(id: engineFrameKey) {
                guard let key = engineFrameKey, !Task.isCancelled else { return }
                await loadEngineFrame(time: key.time)
            }
            .onChange(of: session.failure) {
                guard !usingEngineFallback, let failure = session.failure, tools != nil else { return }
                // Non-Profile-8 Dolby Vision cannot be reliably frame-decoded either; keep explicit error.
                if media.hdrMetadata?.hasDolbyVision == true && media.hdrMetadata?.dolbyVisionProfile != 8 { return }
                activateEngineFallback(reason: compatibility.reason ?? failure)
            }
            .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification)) { notification in
                guard let item = notification.object as? AVPlayerItem, item === session.player.currentItem else { return }
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                session.reportFailure(error?.localizedDescription ?? "播放中断，系统播放器无法继续读取此文件。")
            }
            .onChange(of: timelineSeek) {
                guard let timelineSeek, timelineSeek.url == url, !suspended else { return }
                pendingSeek = timelineSeek
                applyTimelineSeek()
            }
            .onChange(of: session.ready) { applyTimelineSeek() }
            .onChange(of: usingEngineFallback) { applyTimelineSeek() }
            .onChange(of: session.position) { if !usingEngineFallback { playhead = session.position } }
            .onChange(of: enginePosition) { if usingEngineFallback { playhead = enginePosition } }
            .onChange(of: suspended) {
                session.suspended = suspended
                if suspended { cancelEngineFrame() }
            }
            .onChange(of: url) { forceNative = false; pendingSeek = nil }
            .onDisappear { session.stop(); cancelEngineFrame(); engineCache.removeAll() }
    }

    private func applyTimelineSeek() {
        guard let request = pendingSeek, request.url == url, !suspended else { return }
        let target = min(lastFrameTime, max(0, request.time))
        if usingEngineFallback {
            enginePosition = target
            engineCommittedTime = target
        } else {
            guard session.canControl else { return }
            session.seek(to: target)
        }
        pendingSeek = nil
    }

    private var previewOptionsMenu: some View {
        Menu {
            if usingEngineFallback {
                Button("尝试系统播放器") { forceNative = true; reload += 1 }
                Button("重新读取当前帧") { engineCache.removeAll(); engineRefresh += 1 }
            } else {
                Button("重新加载预览") { reload += 1 }
                if tools != nil {
                    Button("切换为引擎静帧预览") { activateEngineFallback(reason: "已手动切换为引擎静帧预览") }
                }
            }
            Divider()
            Button("使用默认应用打开") { openExternally() }
            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("预览选项")
    }

    private var enginePreviewCanvas: some View {
        ZStack {
            if let image = engineImage {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if engineLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在通过引擎解码预览帧…").font(.caption)
                }.padding(18).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if let engineError {
                VStack(spacing: 10) {
                    Label("未能读取预览帧", systemImage: "exclamationmark.triangle").font(.headline)
                    Text(engineError).font(.caption).textSelection(.enabled).lineLimit(4)
                    HStack {
                        Button("重试") { engineRefresh += 1 }
                        externalButtons
                    }
                }.padding(20).frame(maxWidth: 520).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private var engineTransport: some View {
        HStack(spacing: 12) {
            Button { stepEngine(by: -5) } label: { Image(systemName: "gobackward.5") }
                .accessibilityLabel("后退 5 秒")
            Button { stepEngine(by: -1 / max(1, media.fps)) } label: { Image(systemName: "backward.frame") }
                .accessibilityLabel("上一帧")
            Button { stepEngine(by: 1 / max(1, media.fps)) } label: { Image(systemName: "forward.frame") }
                .accessibilityLabel("下一帧")
            Button { stepEngine(by: 5) } label: { Image(systemName: "goforward.5") }
                .accessibilityLabel("前进 5 秒")
            Text(Display.seconds(enginePosition)).monospacedDigit().font(.caption)
            Slider(value: Binding(get: { min(max(0, enginePosition), max(0.1, duration)) }, set: {
                enginePosition = $0
                if !engineScrubbing { engineCommittedTime = min(lastFrameTime, max(0, $0)) }
            }), in: 0...max(0.1, duration), onEditingChanged: { editing in
                engineScrubbing = editing
                if !editing { engineCommittedTime = min(lastFrameTime, max(0, enginePosition)) }
            }).accessibilityLabel("引擎静帧预览位置；松手后取帧")
            Text(Display.seconds(duration)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
        }.buttonStyle(.plain).disabled(suspended)
    }

    private var engineFooter: some View {
        HStack(spacing: 10) {
            Label(fallbackReason.map { "\($0) · 已启用引擎静帧预览" } ?? "引擎静帧预览（兼容模式）", systemImage: "photo.on.rectangle.angled")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button("外部打开") { openExternally() }
            previewOptionsMenu
        }.controlSize(.small)
    }

    private func activateEngineFallback(reason: String?) {
        session.stop()
        usingEngineFallback = true
        fallbackReason = reason
        enginePosition = min(lastFrameTime, max(0, session.position))
        engineCommittedTime = enginePosition
        playhead = enginePosition
        engineRefresh += 1
    }

    private func stepEngine(by delta: Double) {
        let next = min(lastFrameTime, max(0, enginePosition + delta))
        enginePosition = next
        engineCommittedTime = next
    }

    private func cancelEngineFrame() {
        engineControl?.cancel()
        engineControl = nil
    }

    @MainActor private func loadEngineFrame(time: Double) async {
        guard let tools, !Task.isCancelled else { return }
        let bucket = (time * 100).rounded() / 100
        if let cached = engineCache.first(where: { abs($0.0 - bucket) < 0.005 }) {
            engineImage = cached.1; engineError = nil; engineLoading = false
            return
        }
        cancelEngineFrame()
        let control = EncodingControl()
        engineControl = control
        engineLoading = true; engineError = nil
        let timeout = Task { try? await Task.sleep(for: .seconds(20)); if !Task.isCancelled { control.cancel() } }
        defer {
            timeout.cancel()
            if engineControl === control { engineLoading = false; engineControl = nil }
        }
        do {
            let data = try await ComparisonFrames.read(media: media, time: time, longEdge: 960, tools: tools, control: control)
            try Task.checkCancellation()
            guard engineControl === control else { return }
            guard let image = NSImage(data: data) else { throw CompressorError.engine("无法显示解码后的预览帧。") }
            engineImage = image
            engineCache.removeAll { abs($0.0 - bucket) < 0.005 }
            engineCache.append((bucket, image))
            if engineCache.count > 5 { engineCache.removeFirst() }
        } catch {
            guard !Task.isCancelled, engineControl === control else { return }
            engineError = error is CancellationError ? "取帧已取消或超过 20 秒，可拖动换一个位置重试。" : error.localizedDescription
        }
    }

    private var transport: some View {
        HStack(spacing: 12) {
            Button { session.seek(to: session.position - 5) } label: { Image(systemName: "gobackward.5") }
                .accessibilityLabel("后退 5 秒")
            Button { session.togglePlayback() } label: {
                Image(systemName: session.playing || session.waiting ? "pause.fill" : "play.fill").frame(width: 16)
            }.accessibilityLabel(session.playing || session.waiting ? "暂停预览" : "播放预览")
                .disabled(session.seeking)
            Button { session.seek(to: session.position + 5) } label: { Image(systemName: "goforward.5") }
                .accessibilityLabel("前进 5 秒")
            Text(Display.seconds(session.position)).monospacedDigit().font(.caption)
            Slider(value: Binding(get: { min(max(0, session.position), max(0.1, session.duration)) }, set: {
                session.position = $0
                // Keyboard/accessibility changes have no drag transaction.
                if !session.scrubbing { session.seek(to: $0) }
            }), in: 0...max(0.1, session.duration), onEditingChanged: { editing in
                if editing { session.beginScrubbing() }
                else { session.seek(to: session.position) }
            }).accessibilityLabel("预览播放位置")
            Text(Display.seconds(session.duration)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
        }.buttonStyle(.plain).disabled(!session.canControl)
    }

    private var externalButtons: some View {
        Group {
            Button("外部打开") { openExternally() }
            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }

    private func openExternally() {
        session.pause()
        openError = NSWorkspace.shared.open(url) ? nil : "默认应用未能打开文件，请在 Finder 中选择其他播放器。"
    }
}

struct JobFailureView: View {
    @Bindable var store: AppStore
    let job: Job
    private var kind: FailureKind { FailureKind.classify(job.error ?? "") }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("此项处理失败", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
                Spacer()
                Button("重试此项", systemImage: "arrow.clockwise") { store.retry(ids: [job.id]) }
                    .buttonStyle(.glass).disabled(!store.canStartWork || job.status != .failed)
            }
            Text("检查方向：\(L10n.tr(kind.rawValue)) · \(L10n.tr(kind.guidance))").font(.callout).foregroundStyle(.secondary)
            HStack {
                if kind == .source || kind == .verification || kind == .access {
                    Button("重新读取此项信息") { store.refreshMetadata(id: job.id) }
                        .disabled(store.tools == nil)
                    Button("重新定位原文件…") { store.relocateSource(id: job.id) }
                        .disabled(!store.canStartWork)
                }
                if kind == .storage || kind == .access {
                    Button("更换导出文件夹…", action: store.chooseOutput)
                }
                if kind == .configuration || kind == .verification || kind == .other {
                    Button("检查此项设置") { store.selection = job.id; store.showInspector = true }
                }
                if kind == .configuration || kind == .access { Button("选择引擎…", action: store.chooseEngine) }
            }.controlSize(.small).disabled(store.isBusy || store.isImporting || store.isClosing || store.comparisonRequest != nil)
            DisclosureGroup("详细错误") {
                ScrollView { Text(job.error ?? "没有详细日志").font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 150)
                Button("复制错误信息") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(job.error ?? "", forType: .string) }
                    .controlSize(.small)
            }.font(.caption)
        }.padding(16).background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.orange.opacity(0.2)))
    }
}


struct AnalysisSummary: View {
    let analysis: ContentAnalysis
    private var conclusion: String {
        switch (analysis.suggestsHalfSize, analysis.suggestedFPS != nil) {
        case (true, true): "可试验半尺寸与较低帧率"
        case (true, false): "可试验半尺寸，保留帧率"
        case (false, true): "可试验较低帧率，保留尺寸"
        case (false, false): "建议保留尺寸和帧率"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(LocalizedStringKey(conclusion), systemImage: "viewfinder").font(.subheadline.weight(.medium))
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("近似重复帧").font(.caption).foregroundStyle(.secondary)
                    Text(analysis.duplicateFraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    ProgressView(value: min(1, max(0, analysis.duplicateFraction))).accessibilityLabel("近似重复帧占比")
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 5) {
                    Text("空间残差").font(.caption).foregroundStyle(.secondary)
                    Text(String(format: "%.2f / 255", analysis.spatialResidual)).monospacedDigit()
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 5) {
                    Text("采样帧数").font(.caption).foregroundStyle(.secondary)
                    Text("\(analysis.sampledFrames)").monospacedDigit()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("采样建议仅供参考，请对比后采用。").font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("采样依据与限制") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(analysis.findings, id: \.self) { Text($0).frame(maxWidth: .infinity, alignment: .leading) }
                    }.font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(.top, 6)
                }.frame(maxHeight: 220)
            }.font(.caption)
        }
    }
}
