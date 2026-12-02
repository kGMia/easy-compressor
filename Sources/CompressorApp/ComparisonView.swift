import SwiftUI
import AVKit
// Selection groups are immutable framework objects without full Sendable
// annotations; all retained groups and selection changes remain on MainActor.
@preconcurrency import AVFoundation
import CoreImage
import Synchronization
import CompressorCore

private struct FrameRequest: Hashable {
    var index: Int
    var time: Double
    var adjustment: Double
    var longEdge: Int
    var refresh: Int
}

private enum ComparisonDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case sideBySide = "并排"
    case split = "分隔"
    case source = "原片"
    case output = "输出"
    var id: Self { self }
}

private enum ComparisonAudioListener: String, CaseIterable, Identifiable {
    case source = "原片"
    case output = "输出"
    case muted = "静音"
    var id: Self { self }
}

struct ComparisonView: View {
    @Bindable var store: AppStore
    let request: ComparisonRequest
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var position = 0.0
    @State private var committedTime = 0.0
    @State private var adjustment = 0.0
    @State private var committedAdjustment = 0.0
    @State private var longEdge = 1280
    @State private var refresh = 0
    @State private var mode: ComparisonDisplayMode = .sideBySide
    @State private var splitRatio: CGFloat = 0.5
    @State private var zoom = 1.0
    @State private var focus = CGPoint(x: 0.5, y: 0.5)
    @State private var live = false
    @State private var scrubbing = false
    @State private var playback = ComparisonPlayback()
    private struct PlaybackKey: Hashable { let live: Bool; let index: Int; let adjustment: Double; let refresh: Int; let sideBySide: Bool }
    private var playbackKey: PlaybackKey { PlaybackKey(live: live, index: index, adjustment: committedAdjustment, refresh: refresh, sideBySide: mode == .sideBySide) }
    private var readKey: FrameRequest? { live ? nil : frameRequest }
    @State private var sourceImage: NSImage?
    @State private var outputImage: NSImage?
    @State private var error: String?
    @State private var loading = false
    @State private var cache: [(FrameRequest, Data, Data)] = []
    private var asset: ComparisonAsset { request.assets[index] }
    private var frameRequest: FrameRequest {
        FrameRequest(index: index, time: committedTime, adjustment: committedAdjustment, longEdge: longEdge, refresh: refresh)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey(request.title)).font(.title2.bold())
                    Text(asset.source.url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
            }
            HStack {
                if request.assets.count > 1 {
                    Picker("片段", selection: $index) {
                        ForEach(request.assets.indices, id: \.self) { Text("片段 \($0 + 1)").tag($0) }
                    }.frame(width: 170)
                }
                Picker("显示", selection: $mode) {
                    ForEach(ComparisonDisplayMode.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented).frame(width: 260)
                Picker("检查方式", selection: $live) { Text("静帧").tag(false); Text("同步播放").tag(true) }
                    .pickerStyle(.segmented).frame(width: 170)
                Spacer()
                Picker("预览精度", selection: $longEdge) {
                    Text("快速 · 1280").tag(1280); Text("细节 · 2560").tag(2560)
                }.frame(width: 190).disabled(live)
            }.padding(10).modifier(GlassSurface(radius: 14))
            zoomControls
            if let notes = asset.output.verificationNotes, !notes.isEmpty {
                DisclosureGroup("输出复核与字幕处理") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(notes, id: \.self) { Text($0).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 100)
                }.font(.caption)
            }
            ZStack {
                Color.black
                if live {
                    livePictures
                } else if loading {
                    VStack(spacing: 12) {
                        ProgressView(); Text("正在读取两侧画面…").foregroundStyle(.white)
                        Button("取消读取") { store.cancelComparisonReads() }
                    }
                } else if let error {
                    VStack(spacing: 14) {
                        ScrollView { Text(error).font(.callout).foregroundStyle(.white).textSelection(.enabled) }.frame(maxHeight: 160)
                        Button("重试") { reloadPreview() }
                    }.padding(30)
                } else if mode == .split {
                    splitStillPictures
                } else {
                    HStack(spacing: 2) {
                        if mode != .output { picture(sourceImage, title: "原片 · \(timeLabel(asset.sourceTime(outputTime: committedTime, adjustment: committedAdjustment)))") }
                        if mode != .source { picture(outputImage, title: "输出 · \(timeLabel(committedTime))") }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).clipShape(RoundedRectangle(cornerRadius: 14))
            HStack(spacing: 12) {
                if live {
                    Button { playback.toggle() } label: { Image(systemName: playback.playing || playback.seeking ? "pause.fill" : "play.fill") }
                        .disabled(!playback.ready).help("同步播放 / 暂停两侧")
                }
                Button { move(-1 / max(1, asset.output.fps)) } label: { Image(systemName: "backward.frame") }.help("向前一个输出帧间隔")
                Slider(value: Binding(get: { position }, set: {
                    position = $0
                    if !scrubbing { commitPosition() }
                }), in: 0...max(0.001, asset.lastTime), onEditingChanged: { editing in
                    scrubbing = editing
                    if editing { playback.pause(); playback.cancelSeek() }
                    else { commitPosition() }
                }).accessibilityLabel("对比位置；松手后读取画面")
                Button { move(1 / max(1, asset.output.fps)) } label: { Image(systemName: "forward.frame") }.help("向后一个输出帧间隔")
                Text("\(timeLabel(position)) / \(timeLabel(asset.output.duration))").font(.caption.monospacedDigit()).frame(width: 175)
            }.disabled(live && !playback.ready)
            if live { audioControls }
            HStack {
                Text("原片时间修正（秒）").font(.caption)
                TextField("0", value: $adjustment, format: .number).textFieldStyle(.roundedBorder).frame(width: 95)
                    .onSubmit { applyAdjustment() }
                Button("对齐") { applyAdjustment() }
                Button(live ? "重新加载" : "重新读取") { reloadPreview() }
                Spacer()
                Button("显示原片") { NSWorkspace.shared.activateFileViewerSelecting([asset.source.url]) }
                Button("显示输出") { NSWorkspace.shared.activateFileViewerSelecting([asset.output.url]) }
            }.controlSize(.small).padding(10).modifier(GlassSurface(radius: 14))
            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(22).frame(minWidth: 860, idealWidth: 1060, minHeight: 700, idealHeight: 820)
            .task(id: readKey) {
                guard !Task.isCancelled else { return }
                guard let key = readKey else { store.cancelComparisonReads(); return }
                playback.stop()
                await load(key)
            }
            .task(id: playbackKey) {
                guard !Task.isCancelled else { return }
                guard live else { playback.stop(); return }
                playback.stop(); playback.failure = nil; playback.notice = nil
                store.cancelComparisonReads()
                while store.isReadingComparison {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                playback.updateRenderState(mode: mode, splitRatio: splitRatio, zoom: zoom, focus: focus)
                playback.start(asset: asset, adjustment: committedAdjustment, start: committedTime)
            }
            .onChange(of: playback.position) { if live && !scrubbing { position = playback.position } }
            .onChange(of: mode) {
                if live && playback.ready { committedTime = position }
                playback.updateRenderState(mode: mode, splitRatio: splitRatio, zoom: zoom, focus: focus)
            }
            .onChange(of: splitRatio) { playback.updateRenderState(mode: mode, splitRatio: splitRatio, zoom: zoom, focus: focus) }
            .onChange(of: zoom) { playback.updateRenderState(mode: mode, splitRatio: splitRatio, zoom: zoom, focus: focus) }
            .onChange(of: focus) { playback.updateRenderState(mode: mode, splitRatio: splitRatio, zoom: zoom, focus: focus) }
            .onChange(of: live) {
                if !live {
                    playback.pause()
                    if playback.ready { position = playback.position }
                    committedTime = position
                    playback.stop()
                }
                else { store.cancelComparisonReads() }
                scrubbing = false
            }
            .onChange(of: index) {
                playback.stop(); position = 0; committedTime = 0; adjustment = 0; committedAdjustment = 0
                focus = CGPoint(x: 0.5, y: 0.5); splitRatio = 0.5; scrubbing = false
            }
            .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification)) { playback.failed($0) }
            .onDisappear { playback.stop(); store.cancelComparisonReads(); cache.removeAll() }
    }
    private var explanation: String {
        var text = live
            ? "单播放器同帧合成播放：原片与输出在同一时间轴上逐帧硬件合成并同步呈现，仅监听所选一侧的音轨，切换视图或监听不中断同步。不同帧率以较高帧率采样对齐；放大不代表原始像素。"
            : "静帧对比，松手后取帧；8-bit 预览长边最多 \(longEdge) 像素。拖动画面或导航框可同步查看同一区域，双击居中。放大不增加细节；所示时间为定位目标。"
        if mode == .split { text += " 分隔模式：左右分别为原片与输出，拖动中间分隔线可滑动对比，双击手柄复位至居中。" }
        text += " 原片保留原构图，裁剪或旋转后相同相对位置不一定是相同内容。"
        if asset.sourceStart == nil { text += " 此旧任务没有编码时的入点记录，请手动对齐。" }
        else { text += " 已按编码时的入点 \(timeLabel(asset.sourceStart!)) 对齐。" }
        if asset.settings?.videoFilter.isEmpty == false { text += " 自定义滤镜可能改变时间轴，自动对齐不保证成立。" }
        if asset.source.isHDR || asset.output.isHDR {
            text += live ? " 播放色彩由系统与显示设备处理，尚未完成 HDR 亮度与动态元数据验证。" : " HDR 以固定 Hable 映射为 SDR 预览，不用于判断 HDR 亮度或动态元数据保留。"
        }
        return text
    }
    private func timeLabel(_ value: Double) -> String { String(format: "%02d:%06.3f", Int(max(0, value)) / 60, max(0, value).truncatingRemainder(dividingBy: 60)) }
    private var zoomControls: some View {
        HStack(spacing: 12) {
            Label("放大", systemImage: "plus.magnifyingglass").font(.caption)
            Slider(value: $zoom, in: 1...8, step: 0.25).frame(maxWidth: 220).accessibilityLabel("对比放大倍数")
            Text(String(format: "%.2g×", zoom)).font(.caption.monospacedDigit()).frame(width: 45)
            Button("适应") { zoom = 1; focus = CGPoint(x: 0.5, y: 0.5) }
            Button("居中") { focus = CGPoint(x: 0.5, y: 0.5) }
            Menu("定位区域") {
                ForEach(0..<3) { row in
                    ForEach(0..<3) { column in
                        Button(["左上", "上方", "右上", "左侧", "中心", "右侧", "左下", "下方", "右下"][row * 3 + column]) {
                            if zoom == 1 { zoom = 2 }
                            focus = CGPoint(x: CGFloat(column) / 2, y: CGFloat(row) / 2)
                        }
                    }
                }
            }.fixedSize()
            Spacer()
            Text(mode == .split ? "拖动分隔线对比 · 放大后拖动画面 · 双击居中" : "拖动画面 · 导航定位 · 双击居中").font(.caption).foregroundStyle(.secondary)
        }.controlSize(.small)
    }
    private func picture(_ image: NSImage?, title: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.caption.monospacedDigit()).foregroundStyle(.white).padding(.top, 8)
            if let image {
                ComparisonViewport(aspect: max(0.01, image.size.width / max(1, image.size.height)), zoom: zoom, thumbnail: image, focus: $focus) {
                    Image(nsImage: image).resizable().scaledToFit()
                }
            } else { Spacer() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    @ViewBuilder
    private var splitStillPictures: some View {
        let aspect: CGFloat = {
            if let img = outputImage ?? sourceImage { return max(0.01, img.size.width / max(1, img.size.height)) }
            return CGFloat(max(1, asset.output.displayWidth)) / CGFloat(max(1, asset.output.displayHeight))
        }()
        SplitComparisonViewport(
            aspect: aspect,
            zoom: zoom,
            thumbnail: outputImage ?? sourceImage,
            leftTitle: "原片 · \(timeLabel(asset.sourceTime(outputTime: committedTime, adjustment: committedAdjustment)))",
            rightTitle: "输出 · \(timeLabel(committedTime))",
            focus: $focus,
            splitRatio: $splitRatio
        ) {
            if let sourceImage { Image(nsImage: sourceImage).resizable().scaledToFit() } else { Color.black }
        } right: {
            if let outputImage { Image(nsImage: outputImage).resizable().scaledToFit() } else { Color.black }
        }
    }
    private var livePictures: some View {
        ZStack {
            LiveComparisonCanvas(
                player: playback.player,
                pausedImage: playback.playing ? nil : playback.pausedImage,
                videoAspect: CGFloat(max(1, asset.output.displayWidth)) / CGFloat(max(1, asset.output.displayHeight)),
                mode: mode,
                zoom: zoom,
                focus: $focus,
                splitRatio: $splitRatio,
                onLayoutChange: { viewportSize, contentSplitRatio in
                    playback.updateViewport(viewportSize, contentSplitRatio: contentSplitRatio, mode: mode)
                }
            )
            if let failure = playback.failure {
                VStack(spacing: 12) {
                    Text("无法同步播放").font(.headline)
                    Text(failure).font(.caption).textSelection(.enabled)
                    HStack {
                        Button("重试") { reloadPreview() }
                        Button("静帧对比") { live = false }
                        Button("外部打开原片") { openExternal(asset.source.url) }
                        Button("外部打开输出") { openExternal(asset.output.url) }
                    }
                }.padding(20).frame(maxWidth: 600).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            } else if !playback.ready || playback.seeking {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(playback.seeking ? "正在对齐两侧画面…" : "正在加载两侧视频…")
                    if playback.seeking { Button("取消定位") { playback.cancelSeek() } }
                    else { Button("返回静帧") { live = false } }
                }.padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }
    private var audioControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("监听", selection: $playback.listener) {
                    ForEach(ComparisonAudioListener.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented).frame(width: 250)
                Label("音量", systemImage: "speaker.wave.2")
                Slider(value: $playback.volume, in: 0...1).frame(width: 110).accessibilityLabel("对比监听音量")
                Spacer()
                Text("仅影响预览，不修改导出").foregroundStyle(.secondary)
            }.font(.caption)
            HStack {
                audioTrackPicker(original: true)
                audioTrackPicker(original: false)
            }
            if playback.audioLoading { Text("正在读取可监听音轨…").font(.caption).foregroundStyle(.secondary) }
            if let message = playback.audioNotice { Text(message).font(.caption).foregroundStyle(.secondary) }
            if (playback.listener == .source && asset.source.audio.isEmpty) || (playback.listener == .output && asset.output.audio.isEmpty) {
                Text("所选一侧没有音轨。").font(.caption).foregroundStyle(.secondary)
            }
            if let notice = playback.notice { Text(notice).font(.caption).foregroundStyle(.orange) }
        }.padding(10).modifier(GlassSurface(radius: 14))
    }
    private func audioTrackPicker(original: Bool) -> some View {
        let choices = original ? playback.sourceAudio : playback.outputAudio
        return Picker(original ? "原片音轨" : "输出音轨", selection: Binding(get: {
            original ? playback.sourceAudioIndex : playback.outputAudioIndex
        }, set: { playback.selectAudio($0, original: original) })) {
            Text("自动选择").tag(-1)
            ForEach(choices.indices, id: \.self) { Text("\($0 + 1) · \(choices[$0])").tag($0) }
        }.disabled(!playback.ready || playback.audioLoading || choices.isEmpty).font(.caption)
    }
    private func openExternal(_ url: URL) {
        playback.pause(); playback.cancelSeek()
        if !NSWorkspace.shared.open(url) { playback.notice = "默认应用未能打开文件，可通过下方 Finder 入口选择其他播放器。" }
    }
    private func commitPosition() {
        committedTime = min(asset.lastTime, max(0, position))
        if live { playback.seek(to: committedTime); position = playback.position }
    }
    private func move(_ delta: Double) {
        position = min(asset.lastTime, max(0, position + delta)); commitPosition()
    }
    private func applyAdjustment() {
        guard adjustment.isFinite else { adjustment = committedAdjustment; return }
        if live { committedTime = position; playback.pause(); playback.cancelSeek() }
        adjustment = min(asset.source.duration, max(-asset.source.duration, adjustment)); committedAdjustment = adjustment
    }
    private func reloadPreview() {
        if live { committedTime = position; playback.stop() }
        cache.removeAll(); refresh += 1
    }
    @MainActor private func load(_ key: FrameRequest) async {
        guard !Task.isCancelled else { return }
        guard let tools = store.tools else { error = "请先在设置中选择 FFmpeg 引擎。"; return }
        let media = request.assets[key.index]
        let session = store.beginComparisonRead()
        loading = true; error = nil; sourceImage = nil; outputImage = nil
        // Short-lived frame reads have their own cancellation and cannot pause the encoding queue.
        let timeout = Task { try? await Task.sleep(for: .seconds(30)); if !Task.isCancelled { session.cancel() } }
        defer {
            timeout.cancel()
            if store.activeComparisonReadID == session.id { loading = false }
            store.finishComparisonRead(session.id)
        }
        do {
            let left: Data, right: Data
            if let cached = cache.first(where: { $0.0 == key }) { left = cached.1; right = cached.2 }
            else {
                async let leftRead = ComparisonFrames.read(media: media.source, time: media.sourceTime(outputTime: key.time, adjustment: key.adjustment), longEdge: key.longEdge, tools: tools, control: session.left)
                async let rightRead = ComparisonFrames.read(media: media.output, time: key.time, longEdge: key.longEdge, tools: tools, control: session.right)
                (left, right) = try await (leftRead, rightRead)
            }
            try Task.checkCancellation()
            guard store.activeComparisonReadID == session.id else { return }
            guard let original = NSImage(data: left), let output = NSImage(data: right) else { throw CompressorError.engine("无法显示解码后的预览图片。") }
            sourceImage = original; outputImage = output
            cache.removeAll { $0.0 == key }; cache.append((key, left, right))
            if cache.count > 3 { cache.removeFirst() }
        } catch {
            guard !Task.isCancelled, store.activeComparisonReadID == session.id else { return }
            self.error = error is CancellationError ? "读取已取消或超过 30 秒，可重试或选择其他位置。" : error.localizedDescription
        }
    }
}

private final class CachedPixelBuffer: @unchecked Sendable {
    private let readOnlyStorage: AnyObject?
    private let legacyBuffer: CVPixelBuffer?

    @available(macOS 27.0, *)
    init(_ buffer: CVReadOnlyPixelBuffer) {
        self.readOnlyStorage = ReadOnlyBox(buffer)
        self.legacyBuffer = nil
    }

    init(legacy buffer: CVPixelBuffer) {
        self.readOnlyStorage = nil
        self.legacyBuffer = buffer
    }

    func withUnsafePixelBuffer(_ body: (CVPixelBuffer) -> Void) {
        if #available(macOS 27.0, *), let box = readOnlyStorage as? ReadOnlyBox {
            box.buffer.withUnsafeBuffer { body($0) }
            return
        }
        if let legacyBuffer {
            body(legacyBuffer)
        }
    }

    @available(macOS 27.0, *)
    private final class ReadOnlyBox: @unchecked Sendable {
        let buffer: CVReadOnlyPixelBuffer
        init(_ buffer: CVReadOnlyPixelBuffer) { self.buffer = buffer }
    }
}

private final class SyncRenderBox: Sendable {
    struct State: Sendable {
        var mode: ComparisonDisplayMode = .sideBySide
        var splitRatio: CGFloat = 0.5
        var zoom: Double = 1.0
        var focus: CGPoint = CGPoint(x: 0.5, y: 0.5)
        var lastLeft: CachedPixelBuffer?
        var lastRight: CachedPixelBuffer?
    }
    let state = Mutex(State())
}

// Single AVPlayer + single AVPlayerLayer backed by a dual-track AVMutableComposition and
// a custom CoreImage AVVideoCompositing compositor that renders side-by-side / split / single
// directly into one synchronized frame buffer, avoiding macOS multi-AVPlayerLayer black frames.
@MainActor @Observable
private final class ComparisonPlayback {
    private(set) var player = AVPlayer()
    var ready = false
    var playing = false
    var seeking = false
    var position = 0.0
    var minimum = 0.0
    var maximum = 0.0
    var failure: String?
    var notice: String?
    var pausedImage: NSImage?
    var listener: ComparisonAudioListener = .output { didSet { updateAudio() } }
    var volume = 1.0 { didSet { updateAudio() } }
    var sourceAudio: [String] = []
    var outputAudio: [String] = []
    var sourceAudioIndex = -1
    var outputAudioIndex = -1
    var audioLoading = false
    var audioNotice: String?
    private(set) var composedCanvasSize: CGSize = .zero
    @ObservationIgnored private var singleCanvasSize: CGSize = .zero
    @ObservationIgnored private var activeFPS: Int = 30
    @ObservationIgnored private var lastViewportSize: CGSize = .zero
    @ObservationIgnored private let renderBox = SyncRenderBox()
    @ObservationIgnored private let pausedCIContext = CIContext(options: [.cacheIntermediates: false])
    @ObservationIgnored private var activeInstruction: SyncComparisonInstruction?
    @ObservationIgnored private var sourceAudioTrackIDs: [CMPersistentTrackID] = []
    @ObservationIgnored private var outputAudioTrackIDs: [CMPersistentTrackID] = []
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var loadTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var seekTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: Any?
    @ObservationIgnored private var sessionID = UUID()
    @ObservationIgnored private var seekID = UUID()

    private func targetCanvasSize(for mode: ComparisonDisplayMode, viewportSize: CGSize) -> CGSize {
        guard singleCanvasSize.width >= 4, singleCanvasSize.height >= 4 else { return singleCanvasSize }
        guard mode == .sideBySide else { return singleCanvasSize }
        let aspect = (viewportSize.width > 20 && viewportSize.height > 20) ? (viewportSize.width / viewportSize.height) : 2.2
        let maxLongEdge: CGFloat = 2200
        let width: CGFloat = aspect >= 1 ? maxLongEdge : maxLongEdge * aspect
        let height: CGFloat = aspect >= 1 ? maxLongEdge / aspect : maxLongEdge
        return CGSize(width: max(4, floor(width / 2) * 2), height: max(4, floor(height / 2) * 2))
    }

    func updateViewport(_ viewportSize: CGSize, contentSplitRatio: CGFloat, mode: ComparisonDisplayMode) {
        lastViewportSize = viewportSize
        renderBox.state.withLock { state in
            state.mode = mode
            state.splitRatio = contentSplitRatio
        }
        if ready && !playing && !seeking { refreshPausedImage() }
    }

    func updateRenderState(mode: ComparisonDisplayMode, splitRatio: CGFloat, zoom: Double, focus: CGPoint) {
        renderBox.state.withLock { state in
            state.mode = mode
            if mode != .split { state.splitRatio = splitRatio }
            state.zoom = zoom
            state.focus = focus
        }
        if ready && !playing && !seeking { refreshPausedImage() }
    }

    private func refreshPausedImage() {
        guard let instruction = activeInstruction else { return }
        pausedImage = SyncComparisonCompositor.makePausedNSImage(instruction: instruction, ciContext: pausedCIContext)
    }

    func start(asset: ComparisonAsset, adjustment: Double, start: Double) {
        stop(); failure = nil; notice = nil
        for (label, media) in [("原片", asset.source), ("输出", asset.output)] {
            let compat = PreviewCompatibility.diagnose(media)
            if compat.prefersEngineFallback, let reason = compat.reason {
                failure = "\(label)：\(reason)。请切换至「静帧」模式进行高兼容画面对比。"
                return
            }
        }
        let token = sessionID
        let baseOffset = (asset.sourceStart ?? 0) + adjustment
        minimum = max(0, -baseOffset)
        maximum = min(asset.lastTime, max(0, asset.source.duration - 1 / max(1, asset.source.fps)) - baseOffset)
        guard maximum > minimum else { failure = "此时间修正下没有共同播放区间，请调整原片时间修正。"; return }
        position = min(maximum, max(minimum, start))
        audioLoading = true
        loadTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, self.sessionID == token, !self.ready, self.failure == nil else { return }
            self.failure = "同步播放加载超过 20 秒。可重试、外部打开，或切回静帧对比。"
            self.stop()
        }
        buildTask = Task { @MainActor [weak self] in
            await self?.buildCompositionAndAttach(asset: asset, baseOffset: baseOffset, token: token)
        }
    }

    private func buildCompositionAndAttach(asset: ComparisonAsset, baseOffset: Double, token: UUID) async {
        do {
            let sourceAsset = AVURLAsset(url: asset.source.url)
            let outputAsset = AVURLAsset(url: asset.output.url)
            async let srcVideosLoad = sourceAsset.loadTracks(withMediaType: .video)
            async let outVideosLoad = outputAsset.loadTracks(withMediaType: .video)
            async let srcAudiosLoad = sourceAsset.loadTracks(withMediaType: .audio)
            async let outAudiosLoad = outputAsset.loadTracks(withMediaType: .audio)
            let (srcVideos, outVideos, srcAudios, outAudios) = try await (srcVideosLoad, outVideosLoad, srcAudiosLoad, outAudiosLoad)
            try Task.checkCancellation()
            guard sessionID == token else { return }
            guard let srcVideo = srcVideos.first, let outVideo = outVideos.first else {
                failure = "无法读取两侧视频轨道，请切换静帧对比。"
                stop()
                return
            }
            async let srcRangeLoad = srcVideo.load(.timeRange)
            async let outRangeLoad = outVideo.load(.timeRange)
            async let srcTransformLoad = srcVideo.load(.preferredTransform)
            async let outTransformLoad = outVideo.load(.preferredTransform)
            let (srcRange, outRange, srcTransform, outTransform) = try await (srcRangeLoad, outRangeLoad, srcTransformLoad, outTransformLoad)
            try Task.checkCancellation()
            guard sessionID == token else { return }

            let srcTrackStart = srcRange.start.seconds.isFinite ? srcRange.start.seconds : 0
            let outTrackStart = outRange.start.seconds.isFinite ? outRange.start.seconds : 0
            let trackDelta = srcTrackStart - outTrackStart
            var effectiveOffset = baseOffset
            if trackDelta.isFinite && abs(trackDelta) <= 1.0 && abs(trackDelta) > 0.001 {
                effectiveOffset += trackDelta
            }
            let minPos = max(0, -effectiveOffset)
            let srcEnd = srcRange.end.seconds.isFinite ? srcRange.end.seconds : asset.source.duration
            let outEnd = outRange.end.seconds.isFinite ? outRange.end.seconds : asset.output.duration
            let srcStartSec = max(srcTrackStart, minPos + effectiveOffset)
            let outStartSec = max(outTrackStart, minPos)
            let commonDuration = min(max(0, srcEnd - srcStartSec), max(0, outEnd - outStartSec), max(0, asset.lastTime - minPos))
            guard commonDuration > 0.01 else {
                failure = "此时间修正下没有共同播放区间，请调整原片时间修正。"
                stop()
                return
            }
            minimum = minPos
            maximum = minPos + commonDuration
            position = min(maximum, max(minimum, position))
            let timescale: CMTimeScale = 600
            let commonCMDuration = CMTime(seconds: commonDuration, preferredTimescale: timescale)
            let srcStartCM = CMTime(seconds: srcStartSec, preferredTimescale: timescale)
            let outStartCM = CMTime(seconds: outStartSec, preferredTimescale: timescale)

            let composition = AVMutableComposition()
            guard let leftTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 1),
                  let rightTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 2) else {
                failure = "无法创建合成视频轨道。"
                stop()
                return
            }
            try leftTrack.insertTimeRange(CMTimeRange(start: srcStartCM, duration: commonCMDuration), of: srcVideo, at: .zero)
            try rightTrack.insertTimeRange(CMTimeRange(start: outStartCM, duration: commonCMDuration), of: outVideo, at: .zero)

            var srcAudioIDs: [CMPersistentTrackID] = []
            var srcAudioNames: [String] = []
            var nextAudioID: CMPersistentTrackID = 10
            for (idx, track) in srcAudios.enumerated() {
                guard let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: nextAudioID) else { continue }
                let audioRange = (try? await track.load(.timeRange)) ?? CMTimeRange(start: .zero, duration: commonCMDuration)
                let avail = max(0, audioRange.end.seconds - srcStartSec)
                if avail > 0.02 {
                    let dur = CMTime(seconds: min(commonDuration, avail), preferredTimescale: timescale)
                    try? compAudio.insertTimeRange(CMTimeRange(start: srcStartCM, duration: dur), of: track, at: .zero)
                    srcAudioIDs.append(compAudio.trackID)
                    srcAudioNames.append(await Self.audioDisplayName(for: track, index: idx))
                    nextAudioID += 1
                }
            }
            var outAudioIDs: [CMPersistentTrackID] = []
            var outAudioNames: [String] = []
            for (idx, track) in outAudios.enumerated() {
                guard let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: nextAudioID) else { continue }
                let audioRange = (try? await track.load(.timeRange)) ?? CMTimeRange(start: .zero, duration: commonCMDuration)
                let avail = max(0, audioRange.end.seconds - outStartSec)
                if avail > 0.02 {
                    let dur = CMTime(seconds: min(commonDuration, avail), preferredTimescale: timescale)
                    try? compAudio.insertTimeRange(CMTimeRange(start: outStartCM, duration: dur), of: track, at: .zero)
                    outAudioIDs.append(compAudio.trackID)
                    outAudioNames.append(await Self.audioDisplayName(for: track, index: idx))
                    nextAudioID += 1
                }
            }
            try Task.checkCancellation()
            guard sessionID == token else { return }

            let outW = max(2, asset.output.displayWidth)
            let outH = max(2, asset.output.displayHeight)
            let scale = min(1.0, 1920.0 / Double(max(outW, outH)))
            let singleW = max(4, Int(Double(outW) * scale) / 2 * 2)
            let singleH = max(4, Int(Double(outH) * scale) / 2 * 2)
            singleCanvasSize = CGSize(width: singleW, height: singleH)
            let currentMode = renderBox.state.withLock { state -> ComparisonDisplayMode in
                state.lastLeft = nil
                state.lastRight = nil
                return state.mode
            }
            let canvasSize = targetCanvasSize(for: currentMode, viewportSize: lastViewportSize)
            composedCanvasSize = canvasSize

            let fps = max(24, min(120, Int(round(max(asset.source.fps, asset.output.fps)))))
            activeFPS = fps
            let instruction = SyncComparisonInstruction(
                timeRange: CMTimeRange(start: .zero, duration: commonCMDuration),
                leftTrackID: leftTrack.trackID,
                rightTrackID: rightTrack.trackID,
                leftOrientation: SyncComparisonCompositor.orientation(from: srcTransform),
                rightOrientation: SyncComparisonCompositor.orientation(from: outTransform),
                leftDisplayAspect: CGFloat(max(1, asset.source.displayWidth)) / CGFloat(max(1, asset.source.displayHeight)),
                rightDisplayAspect: CGFloat(outW) / CGFloat(outH),
                canvasSize: canvasSize,
                renderBox: renderBox
            )
            activeInstruction = instruction
            var configuration = AVVideoComposition.Configuration()
            configuration.renderSize = canvasSize
            configuration.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            configuration.customVideoCompositorClass = SyncComparisonCompositor.self
            configuration.instructions = [instruction]
            let videoComposition = AVVideoComposition(configuration: configuration)

            let item = AVPlayerItem(asset: composition)
            item.videoComposition = videoComposition
            item.preferredForwardBufferDuration = 3.0

            sourceAudioTrackIDs = srcAudioIDs
            outputAudioTrackIDs = outAudioIDs
            sourceAudio = srcAudioNames
            outputAudio = outAudioNames
            sourceAudioIndex = -1
            outputAudioIndex = -1
            audioLoading = false

            player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = true
            updateAudio()
            observations.append(player.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncPlayerState(token: token) }
            })
            observations.append(player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncPlayerState(token: token) }
            })
            observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.syncPlayerState(token: token) }
            })
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] time in
                Task { @MainActor [weak self] in self?.handlePeriodicTick(compTime: time.seconds, token: token) }
            }
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == token else { return }
                    self.position = self.maximum
                    self.pause()
                }
            }
        } catch is CancellationError {
        } catch {
            guard sessionID == token else { return }
            failure = "无法构建同步合成画面：\(error.localizedDescription)"
            stop()
        }
    }

    private static func audioDisplayName(for track: AVAssetTrack, index: Int) async -> String {
        let extendedTag = try? await track.load(.extendedLanguageTag)
        let languageCode = try? await track.load(.languageCode)
        if let code = extendedTag ?? languageCode, !code.isEmpty {
            let localized = Locale.current.localizedString(forIdentifier: code)
            return localized ?? code
        }
        return "音轨 \(index + 1)"
    }

    private func syncPlayerState(token: UUID) {
        guard sessionID == token else { return }
        if player.status == .failed || player.currentItem?.status == .failed {
            failure = player.currentItem?.error?.localizedDescription ?? player.error?.localizedDescription ?? "系统播放器无法读取此格式。"
            stop()
            return
        }
        if !ready, player.currentItem?.status == .readyToPlay {
            ready = true
            loadTimeoutTask?.cancel(); loadTimeoutTask = nil
            seek(to: position)
            return
        }
        if ready && !seeking {
            let nowPlaying = player.timeControlStatus == .playing
            playing = nowPlaying
            if nowPlaying { pausedImage = nil }
        }
    }

    private func handlePeriodicTick(compTime: Double, token: UUID) {
        guard sessionID == token, playing, !seeking, compTime.isFinite else { return }
        let current = minimum + compTime
        position = min(maximum, max(minimum, current))
        if position >= maximum { pause() }
    }

    func toggle() {
        guard ready else { return }
        if playing || seeking { pause(); cancelSeek() }
        else { seek(to: position >= maximum - 0.05 ? minimum : position, resume: true) }
    }
    func pause() {
        if playing {
            let compTime = player.currentTime().seconds
            if compTime.isFinite { position = min(maximum, max(minimum, minimum + compTime)) }
        }
        player.pause()
        playing = false
        refreshPausedImage()
    }
    func seek(to target: Double, resume: Bool = false) {
        guard ready, target.isFinite else { return }
        pause(); cancelSeek(); notice = nil
        pausedImage = nil
        renderBox.state.withLock { state in
            state.lastLeft = nil
            state.lastRight = nil
        }
        position = min(maximum, max(minimum, target))
        let compTarget = max(0, position - minimum)
        seeking = true
        let token = sessionID, request = seekID
        seekTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.sessionID == token, self.seekID == request, self.seeking else { return }
            self.cancelSeek()
            self.notice = "定位超过 15 秒，已取消。可换一个位置后重试。"
        }
        let finishSeek: @MainActor (ComparisonPlayback) -> Void = { playback in
            Task { @MainActor [weak playback] in
                guard let playback, playback.sessionID == token, playback.seekID == request else { return }
                // Wait briefly for both tracks (especially long-GOP compressed output) to deliver a frame.
                let deadline = ContinuousClock.now + .seconds(2.5)
                while ContinuousClock.now < deadline {
                    let bothReady = playback.renderBox.state.withLock { $0.lastLeft != nil && $0.lastRight != nil }
                    if bothReady { break }
                    try? await Task.sleep(for: .milliseconds(40))
                    guard playback.sessionID == token, playback.seekID == request else { return }
                }
                playback.seeking = false
                playback.seekTimeoutTask?.cancel(); playback.seekTimeoutTask = nil
                if resume {
                    playback.pausedImage = nil
                    playback.player.play()
                    playback.playing = true
                } else {
                    playback.refreshPausedImage()
                }
            }
        }
        player.seek(to: CMTime(seconds: compTarget, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == token, self.seekID == request else { return }
                guard finished else {
                    self.seeking = false
                    self.seekTimeoutTask?.cancel(); self.seekTimeoutTask = nil
                    self.notice = "定位未完成，请重新选择位置。"
                    return
                }
                guard self.player.status == .readyToPlay, self.player.rate == 0 else {
                    finishSeek(self)
                    return
                }
                self.player.preroll(atRate: 1.0) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionID == token, self.seekID == request else { return }
                        finishSeek(self)
                    }
                }
            }
        }
    }
    func cancelSeek() {
        if seeking { notice = "定位已取消。" }
        seekID = UUID(); seeking = false
        seekTimeoutTask?.cancel(); seekTimeoutTask = nil
        player.cancelPendingPrerolls()
        player.currentItem?.cancelPendingSeeks()
    }
    func stop() {
        sessionID = UUID()
        buildTask?.cancel(); buildTask = nil
        loadTimeoutTask?.cancel(); loadTimeoutTask = nil
        seekTimeoutTask?.cancel(); seekTimeoutTask = nil
        for observation in observations { observation.invalidate() }
        observations.removeAll()
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        pause(); cancelSeek(); ready = false
        pausedImage = nil
        activeInstruction = nil
        renderBox.state.withLock { state in
            state.lastLeft = nil
            state.lastRight = nil
        }
        audioLoading = false
        sourceAudioTrackIDs = []; outputAudioTrackIDs = []
        sourceAudio = []; outputAudio = []; sourceAudioIndex = -1; outputAudioIndex = -1; audioNotice = nil
        composedCanvasSize = .zero
        player.replaceCurrentItem(with: nil)
    }
    func failed(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem, item === player.currentItem else { return }
        failure = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription ?? "系统播放器无法继续读取此文件。"
        stop()
    }
    func selectAudio(_ index: Int, original: Bool) {
        let count = original ? sourceAudioTrackIDs.count : outputAudioTrackIDs.count
        guard ready, index == -1 || (0..<count).contains(index) else { return }
        if original { sourceAudioIndex = index } else { outputAudioIndex = index }
        updateAudio()
    }
    private func updateAudio() {
        player.isMuted = listener == .muted
        let activeID: CMPersistentTrackID? = {
            switch listener {
            case .muted: return nil
            case .source:
                guard !sourceAudioTrackIDs.isEmpty else { return nil }
                let idx = sourceAudioIndex >= 0 && sourceAudioIndex < sourceAudioTrackIDs.count ? sourceAudioIndex : 0
                return sourceAudioTrackIDs[idx]
            case .output:
                guard !outputAudioTrackIDs.isEmpty else { return nil }
                let idx = outputAudioIndex >= 0 && outputAudioIndex < outputAudioTrackIDs.count ? outputAudioIndex : 0
                return outputAudioTrackIDs[idx]
            }
        }()
        let allIDs = sourceAudioTrackIDs + outputAudioTrackIDs
        guard !allIDs.isEmpty else { return }
        let mix = AVMutableAudioMix()
        mix.inputParameters = allIDs.map { id in
            let params = AVMutableAudioMixInputParameters()
            params.trackID = id
            params.setVolume(id == activeID ? Float(volume) : 0, at: .zero)
            return params
        }
        player.currentItem?.audioMix = mix
    }
}

private final class SyncComparisonInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let leftTrackID: CMPersistentTrackID
    let rightTrackID: CMPersistentTrackID
    let leftOrientation: CGImagePropertyOrientation
    let rightOrientation: CGImagePropertyOrientation
    let leftDisplayAspect: CGFloat
    let rightDisplayAspect: CGFloat
    let canvasSize: CGSize
    let renderBox: SyncRenderBox

    init(timeRange: CMTimeRange, leftTrackID: CMPersistentTrackID, rightTrackID: CMPersistentTrackID,
         leftOrientation: CGImagePropertyOrientation, rightOrientation: CGImagePropertyOrientation,
         leftDisplayAspect: CGFloat, rightDisplayAspect: CGFloat, canvasSize: CGSize, renderBox: SyncRenderBox) {
        self.timeRange = timeRange
        self.leftTrackID = leftTrackID
        self.rightTrackID = rightTrackID
        self.requiredSourceTrackIDs = [NSNumber(value: leftTrackID), NSNumber(value: rightTrackID)]
        self.leftOrientation = leftOrientation
        self.rightOrientation = rightOrientation
        self.leftDisplayAspect = leftDisplayAspect
        self.rightDisplayAspect = rightDisplayAspect
        self.canvasSize = canvasSize
        self.renderBox = renderBox
    }
}

private final class SyncComparisonCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? SyncComparisonInstruction else {
            request.finish(with: CompressorError.engine("无法读取同步合成指令。"))
            return
        }
        let fullRect = CGRect(origin: .zero, size: instruction.canvasSize)
        if #available(macOS 27.0, *) {
            guard let mutableOutput = try? request.renderContext.makeMutablePixelBuffer() else {
                request.finish(with: CompressorError.engine("无法分配同步合成帧缓冲区。"))
                return
            }
            let currentLeft = request.sourceReadOnlyPixelBuffer(byTrackID: instruction.leftTrackID)
            let currentRight = request.sourceReadOnlyPixelBuffer(byTrackID: instruction.rightTrackID)
            let snapshot = instruction.renderBox.state.withLock { state -> SyncRenderBox.State in
                if let currentLeft { state.lastLeft = CachedPixelBuffer(currentLeft) }
                if let currentRight { state.lastRight = CachedPixelBuffer(currentRight) }
                return state
            }
            mutableOutput.withUnsafeBuffer { outPixelBuffer in
                Self.render(state: snapshot, instruction: instruction) { composed in
                    ciContext.render(composed, to: outPixelBuffer, bounds: fullRect, colorSpace: Self.colorSpace)
                }
            }
            request.finish(withComposedPixelBuffer: CVReadOnlyPixelBuffer(mutableOutput))
        } else {
            guard let outputBuffer = request.renderContext.newPixelBuffer() else {
                request.finish(with: CompressorError.engine("无法分配同步合成帧缓冲区。"))
                return
            }
            let currentLeft = request.sourceFrame(byTrackID: instruction.leftTrackID)
            let currentRight = request.sourceFrame(byTrackID: instruction.rightTrackID)
            let snapshot = instruction.renderBox.state.withLock { state -> SyncRenderBox.State in
                if let currentLeft { state.lastLeft = CachedPixelBuffer(legacy: currentLeft) }
                if let currentRight { state.lastRight = CachedPixelBuffer(legacy: currentRight) }
                return state
            }
            Self.render(state: snapshot, instruction: instruction) { composed in
                ciContext.render(composed, to: outputBuffer, bounds: fullRect, colorSpace: Self.colorSpace)
            }
            request.finish(withComposedVideoFrame: outputBuffer)
        }
    }

    static func makePausedNSImage(instruction: SyncComparisonInstruction, ciContext: CIContext) -> NSImage? {
        let snapshot = instruction.renderBox.state.withLock { $0 }
        guard snapshot.lastLeft != nil || snapshot.lastRight != nil else { return nil }
        let fullRect = CGRect(origin: .zero, size: instruction.canvasSize)
        var cgImage: CGImage?
        render(state: snapshot, instruction: instruction) { composed in
            cgImage = ciContext.createCGImage(composed, from: fullRect, format: .BGRA8, colorSpace: colorSpace)
        }
        guard let cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: instruction.canvasSize)
    }

    private static func render(state: SyncRenderBox.State, instruction: SyncComparisonInstruction, draw: (CIImage) -> Void) {
        let canvasW = instruction.canvasSize.width
        let canvasH = instruction.canvasSize.height
        let fullRect = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        func execute(_ leftBuf: CVPixelBuffer?, _ rightBuf: CVPixelBuffer?) {
            var composed = CIImage(color: .black).cropped(to: fullRect)
            switch state.mode {
            case .sideBySide:
                let halfW = floor(canvasW / 2)
                let leftRect = CGRect(x: 0, y: 0, width: max(1, halfW - 1), height: canvasH)
                let rightRect = CGRect(x: halfW + 1, y: 0, width: max(1, canvasW - halfW - 1), height: canvasH)
                if let rightBuf {
                    let img = fit(CIImage(cvPixelBuffer: rightBuf), orientation: instruction.rightOrientation,
                                  displayAspect: instruction.rightDisplayAspect, zoom: state.zoom, focus: state.focus, into: rightRect)
                    composed = img.composited(over: composed)
                }
                if let leftBuf {
                    let img = fit(CIImage(cvPixelBuffer: leftBuf), orientation: instruction.leftOrientation,
                                  displayAspect: instruction.leftDisplayAspect, zoom: state.zoom, focus: state.focus, into: leftRect)
                    composed = img.composited(over: composed)
                }
            case .split:
                let ratio = min(1, max(0, state.splitRatio))
                let dividerX = canvasW * ratio
                if let rightBuf {
                    let img = fit(CIImage(cvPixelBuffer: rightBuf), orientation: instruction.rightOrientation,
                                  displayAspect: instruction.rightDisplayAspect, zoom: 1.0, focus: CGPoint(x: 0.5, y: 0.5), into: fullRect)
                    composed = img.composited(over: composed)
                }
                if let leftBuf, dividerX > 0 {
                    let img = fit(CIImage(cvPixelBuffer: leftBuf), orientation: instruction.leftOrientation,
                                  displayAspect: instruction.leftDisplayAspect, zoom: 1.0, focus: CGPoint(x: 0.5, y: 0.5), into: fullRect)
                        .cropped(to: CGRect(x: 0, y: 0, width: dividerX, height: canvasH))
                    composed = img.composited(over: composed)
                }
            case .source:
                if let leftBuf {
                    let img = fit(CIImage(cvPixelBuffer: leftBuf), orientation: instruction.leftOrientation,
                                  displayAspect: instruction.leftDisplayAspect, zoom: 1.0, focus: CGPoint(x: 0.5, y: 0.5), into: fullRect)
                    composed = img.composited(over: composed)
                }
            case .output:
                if let rightBuf {
                    let img = fit(CIImage(cvPixelBuffer: rightBuf), orientation: instruction.rightOrientation,
                                  displayAspect: instruction.rightDisplayAspect, zoom: 1.0, focus: CGPoint(x: 0.5, y: 0.5), into: fullRect)
                    composed = img.composited(over: composed)
                }
            }
            draw(composed)
        }
        if let leftBox = state.lastLeft, let rightBox = state.lastRight {
            leftBox.withUnsafePixelBuffer { leftBuf in
                rightBox.withUnsafePixelBuffer { rightBuf in execute(leftBuf, rightBuf) }
            }
        } else if let leftBox = state.lastLeft {
            leftBox.withUnsafePixelBuffer { leftBuf in execute(leftBuf, nil) }
        } else if let rightBox = state.lastRight {
            rightBox.withUnsafePixelBuffer { rightBuf in execute(nil, rightBuf) }
        } else {
            execute(nil, nil)
        }
    }

    private static func fit(_ image: CIImage, orientation: CGImagePropertyOrientation, displayAspect: CGFloat,
                            zoom: Double, focus: CGPoint, into rect: CGRect) -> CIImage {
        let oriented = orientation == .up ? image : image.oriented(orientation)
        let extent = oriented.extent
        guard extent.width > 0, extent.height > 0 else { return CIImage.empty() }
        let targetAspect = displayAspect > 0 ? displayAspect : (extent.width / extent.height)
        let fittedW = min(rect.width, rect.height * targetAspect)
        let fittedH = min(rect.height, rect.width / targetAspect)
        let clampedZoom = max(1.0, zoom)
        let enlargedW = fittedW * clampedZoom
        let enlargedH = fittedH * clampedZoom
        let fractionW = min(1, rect.width / max(1, enlargedW))
        let fractionH = min(1, rect.height / max(1, enlargedH))
        let centerX = min(1 - fractionW / 2, max(fractionW / 2, focus.x))
        let centerY = min(1 - fractionH / 2, max(fractionH / 2, focus.y))
        let scaleX = enlargedW / extent.width
        let scaleY = enlargedH / extent.height
        let originX = rect.midX - centerX * enlargedW
        let originY = rect.midY - (1 - centerY) * enlargedH
        return oriented
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: originX, y: originY))
            .cropped(to: rect)
    }

    static func orientation(from transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let a = round(transform.a), b = round(transform.b), c = round(transform.c), d = round(transform.d)
        if a == 0 && b == 1 && c == -1 && d == 0 { return .right }
        if a == 0 && b == -1 && c == 1 && d == 0 { return .left }
        if a == -1 && b == 0 && c == 0 && d == -1 { return .down }
        return .up
    }
}

private struct SingleComparisonVideo: NSViewRepresentable {
    let player: AVPlayer
    final class Surface: NSView {
        let video = AVPlayerLayer()
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect); wantsLayer = true
            clipsToBounds = true
            video.videoGravity = .resizeAspect
            layer?.addSublayer(video)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            video.frame = bounds
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.video.player = player
        return view
    }
    func updateNSView(_ view: Surface, context: Context) {
        if view.video.player !== player { view.video.player = player }
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.video.player = nil }
}

private struct LiveComparisonCanvas: View {
    let player: AVPlayer
    let pausedImage: NSImage?
    let videoAspect: CGFloat
    let mode: ComparisonDisplayMode
    let zoom: Double
    @Binding var focus: CGPoint
    @Binding var splitRatio: CGFloat
    var onLayoutChange: (CGSize, CGFloat) -> Void
    @State private var dragOrigin: CGPoint?
    @State private var hoveringDivider = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let viewportForFit = mode == .sideBySide
                ? CGSize(width: max(1, size.width / 2), height: max(1, size.height))
                : size
            let fitted = CGSize(
                width: min(viewportForFit.width, viewportForFit.height * videoAspect),
                height: min(viewportForFit.height, viewportForFit.width / videoAspect)
            )
            let enlarged = CGSize(width: max(1, fitted.width * zoom), height: max(1, fitted.height * zoom))
            let fraction = CGSize(
                width: min(1, viewportForFit.width / enlarged.width),
                height: min(1, viewportForFit.height / enlarged.height)
            )
            let center = bounded(focus, fraction: fraction)
            let ratio = min(1, max(0, splitRatio))
            let dividerX = size.width * ratio
            let imageLeft = size.width / 2 - center.x * enlarged.width
            let contentSplitRatio = min(1, max(0, (dividerX - imageLeft) / max(1, enlarged.width)))
            ZStack {
                Color.black
                if mode == .sideBySide {
                    ZStack {
                        SingleComparisonVideo(player: player)
                        if let pausedImage {
                            Image(nsImage: pausedImage).resizable().scaledToFit()
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
                } else {
                    ZStack {
                        SingleComparisonVideo(player: player)
                        if let pausedImage {
                            Image(nsImage: pausedImage).resizable().scaledToFit()
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(zoom)
                    .offset(x: (0.5 - center.x) * enlarged.width, y: (0.5 - center.y) * enlarged.height)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                guard zoom > 1 else { return }
                if dragOrigin == nil { dragOrigin = center }
                let origin = dragOrigin ?? center
                focus = bounded(CGPoint(x: origin.x - value.translation.width / enlarged.width,
                                        y: origin.y - value.translation.height / enlarged.height), fraction: fraction)
            }.onEnded { _ in dragOrigin = nil })
            .onTapGesture(count: 2) { focus = CGPoint(x: 0.5, y: 0.5) }
            .overlay(alignment: .topLeading) {
                if mode == .sideBySide || mode == .source || (mode == .split && dividerX > 56) {
                    Text("原片").font(.caption).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if mode == .sideBySide || mode == .output || (mode == .split && size.width - dividerX > 56) {
                    Text("输出").font(.caption).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if mode == .split {
                    ZStack {
                        Rectangle()
                            .fill(.white.opacity(0.92))
                            .frame(width: 2, height: size.height)
                            .shadow(color: .black.opacity(0.7), radius: 2)
                        Circle()
                            .fill(.ultraThinMaterial)
                            .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5))
                            .overlay {
                                Image(systemName: "chevron.left.chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.6), radius: 1)
                            }
                            .frame(width: 32, height: 32)
                            .shadow(color: .black.opacity(0.45), radius: 4)
                    }
                    .frame(width: 34, height: size.height)
                    .contentShape(Rectangle())
                    .position(x: dividerX, y: size.height / 2)
                    .onHover { hovering in
                        if hovering != hoveringDivider {
                            hoveringDivider = hovering
                            if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("liveSplitCanvas")).onChanged { value in
                        splitRatio = min(1, max(0, value.location.x / max(1, size.width)))
                    })
                    .onTapGesture(count: 2) { splitRatio = 0.5 }
                    .accessibilityLabel("左右对比分隔线，拖动调整比例，双击居中")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if zoom > 1 {
                    let width = min(120, 90 * videoAspect)
                    let navSize = CGSize(width: width, height: width / videoAspect)
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(.black.opacity(0.8))
                        Rectangle().strokeBorder(.white.opacity(0.5))
                        Rectangle().fill(Color.accentColor.opacity(0.2)).border(Color.white, width: 1.5)
                            .frame(width: navSize.width * fraction.width, height: navSize.height * fraction.height)
                            .offset(x: (center.x - fraction.width / 2) * navSize.width, y: (center.y - fraction.height / 2) * navSize.height)
                    }
                    .frame(width: navSize.width, height: navSize.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        focus = bounded(CGPoint(x: value.location.x / navSize.width, y: value.location.y / navSize.height), fraction: fraction)
                    })
                    .padding(10)
                    .accessibilityLabel("区域导航，点击或拖动选择观察位置")
                }
            }
            .coordinateSpace(name: "liveSplitCanvas")
            .onAppear { onLayoutChange(size, contentSplitRatio) }
            .onChange(of: size) { onLayoutChange(size, contentSplitRatio) }
            .onChange(of: contentSplitRatio) { onLayoutChange(size, contentSplitRatio) }
            .onChange(of: mode) { onLayoutChange(size, contentSplitRatio) }
            .onChange(of: zoom) { dragOrigin = nil }
            .onDisappear {
                if hoveringDivider {
                    hoveringDivider = false
                    NSCursor.pop()
                }
            }
        }
    }

    private func bounded(_ point: CGPoint, fraction: CGSize) -> CGPoint {
        CGPoint(x: min(1 - fraction.width / 2, max(fraction.width / 2, point.x)),
                y: min(1 - fraction.height / 2, max(fraction.height / 2, point.y)))
    }
}

private struct ComparisonViewport<Content: View>: View {
    let aspect: CGFloat
    let zoom: Double
    let thumbnail: NSImage?
    @Binding var focus: CGPoint
    @ViewBuilder var content: Content
    @State private var dragOrigin: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let fitted = CGSize(width: min(size.width, size.height * aspect), height: min(size.height, size.width / aspect))
            let enlarged = CGSize(width: max(1, fitted.width * zoom), height: max(1, fitted.height * zoom))
            let fraction = CGSize(width: min(1, size.width / enlarged.width), height: min(1, size.height / enlarged.height))
            let center = bounded(focus, fraction: fraction)
            ZStack {
                Color.black
                content.frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(zoom)
                    .offset(x: (0.5 - center.x) * enlarged.width, y: (0.5 - center.y) * enlarged.height)
                    .allowsHitTesting(false)
            }.frame(width: size.width, height: size.height).clipped()
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                    guard zoom > 1 else { return }
                    if dragOrigin == nil { dragOrigin = center }
                    let origin = dragOrigin ?? center
                    focus = bounded(CGPoint(x: origin.x - value.translation.width / enlarged.width,
                                            y: origin.y - value.translation.height / enlarged.height), fraction: fraction)
                }.onEnded { _ in dragOrigin = nil })
                .onTapGesture(count: 2) { focus = CGPoint(x: 0.5, y: 0.5) }
                .overlay(alignment: .bottomTrailing) {
                    if zoom > 1 {
                        navigator(center: center, fraction: fraction)
                            .padding(10)
                    }
                }
                .onChange(of: zoom) { dragOrigin = nil }
                .accessibilityLabel("放大画面，可拖动查看；双击居中")
        }
    }
    private func bounded(_ point: CGPoint, fraction: CGSize) -> CGPoint {
        CGPoint(x: min(1 - fraction.width / 2, max(fraction.width / 2, point.x)),
                y: min(1 - fraction.height / 2, max(fraction.height / 2, point.y)))
    }
    private func navigator(center: CGPoint, fraction: CGSize) -> some View {
        let width = min(120, 90 * aspect)
        let size = CGSize(width: width, height: width / aspect)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(.black.opacity(0.8))
            if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFit().opacity(0.7) }
            Rectangle().strokeBorder(.white.opacity(0.5))
            Rectangle().fill(Color.accentColor.opacity(0.2)).border(Color.white, width: 1.5)
                .frame(width: size.width * fraction.width, height: size.height * fraction.height)
                .offset(x: (center.x - fraction.width / 2) * size.width, y: (center.y - fraction.height / 2) * size.height)
        }.frame(width: size.width, height: size.height).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                focus = bounded(CGPoint(x: value.location.x / size.width, y: value.location.y / size.height), fraction: fraction)
            })
            .accessibilityLabel("区域导航，点击或拖动选择观察位置")
            .help("点击或拖动导航框，定位画面区域")
    }
}

private struct SplitComparisonViewport<Left: View, Right: View>: View {
    let aspect: CGFloat
    let zoom: Double
    let thumbnail: NSImage?
    let leftTitle: String
    let rightTitle: String
    @Binding var focus: CGPoint
    @Binding var splitRatio: CGFloat
    @ViewBuilder var left: Left
    @ViewBuilder var right: Right
    @State private var dragOrigin: CGPoint?
    @State private var hoveringDivider = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let fitted = CGSize(width: min(size.width, size.height * aspect), height: min(size.height, size.width / aspect))
            let enlarged = CGSize(width: max(1, fitted.width * zoom), height: max(1, fitted.height * zoom))
            let fraction = CGSize(width: min(1, size.width / enlarged.width), height: min(1, size.height / enlarged.height))
            let center = bounded(focus, fraction: fraction)
            let ratio = min(1, max(0, splitRatio))
            let dividerX = size.width * ratio
            ZStack(alignment: .leading) {
                Color.black
                right.frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(zoom)
                    .offset(x: (0.5 - center.x) * enlarged.width, y: (0.5 - center.y) * enlarged.height)
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
                left.frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(zoom)
                    .offset(x: (0.5 - center.x) * enlarged.width, y: (0.5 - center.y) * enlarged.height)
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
                    .frame(width: max(0, dividerX), height: size.height, alignment: .leading)
                    .clipped()
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                guard zoom > 1 else { return }
                if dragOrigin == nil { dragOrigin = center }
                let origin = dragOrigin ?? center
                focus = bounded(CGPoint(x: origin.x - value.translation.width / enlarged.width,
                                        y: origin.y - value.translation.height / enlarged.height), fraction: fraction)
            }.onEnded { _ in dragOrigin = nil })
            .onTapGesture(count: 2) { focus = CGPoint(x: 0.5, y: 0.5) }
            .overlay(alignment: .topLeading) {
                if dividerX > 56 {
                    Text(leftTitle).font(.caption.monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if size.width - dividerX > 56 {
                    Text(rightTitle).font(.caption.monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                ZStack {
                    Rectangle()
                        .fill(.white.opacity(0.92))
                        .frame(width: 2, height: size.height)
                        .shadow(color: .black.opacity(0.7), radius: 2)
                    Circle()
                        .fill(.ultraThinMaterial)
                        .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5))
                        .overlay {
                            Image(systemName: "chevron.left.chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.6), radius: 1)
                        }
                        .frame(width: 32, height: 32)
                        .shadow(color: .black.opacity(0.45), radius: 4)
                }
                .frame(width: 34, height: size.height)
                .contentShape(Rectangle())
                .position(x: dividerX, y: size.height / 2)
                .onHover { hovering in
                    if hovering != hoveringDivider {
                        hoveringDivider = hovering
                        if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                }
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("splitViewport")).onChanged { value in
                    splitRatio = min(1, max(0, value.location.x / max(1, size.width)))
                })
                .onTapGesture(count: 2) { splitRatio = 0.5 }
                .accessibilityLabel("左右对比分隔线，拖动调整比例，双击居中")
            }
            .overlay(alignment: .bottomTrailing) {
                if zoom > 1 {
                    navigator(center: center, fraction: fraction)
                        .padding(10)
                }
            }
            .coordinateSpace(name: "splitViewport")
            .onChange(of: zoom) { dragOrigin = nil }
            .onDisappear {
                if hoveringDivider {
                    hoveringDivider = false
                    NSCursor.pop()
                }
            }
            .accessibilityLabel("分隔对比画面，拖动分隔线滑动对比，放大后可拖动查看")
        }
    }
    private func bounded(_ point: CGPoint, fraction: CGSize) -> CGPoint {
        CGPoint(x: min(1 - fraction.width / 2, max(fraction.width / 2, point.x)),
                y: min(1 - fraction.height / 2, max(fraction.height / 2, point.y)))
    }
    private func navigator(center: CGPoint, fraction: CGSize) -> some View {
        let width = min(120, 90 * aspect)
        let size = CGSize(width: width, height: width / aspect)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(.black.opacity(0.8))
            if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFit().opacity(0.7) }
            Rectangle().strokeBorder(.white.opacity(0.5))
            Rectangle().fill(Color.accentColor.opacity(0.2)).border(Color.white, width: 1.5)
                .frame(width: size.width * fraction.width, height: size.height * fraction.height)
                .offset(x: (center.x - fraction.width / 2) * size.width, y: (center.y - fraction.height / 2) * size.height)
        }.frame(width: size.width, height: size.height).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                focus = bounded(CGPoint(x: value.location.x / size.width, y: value.location.y / size.height), fraction: fraction)
            })
            .accessibilityLabel("区域导航，点击或拖动选择观察位置")
            .help("点击或拖动导航框，定位画面区域")
    }
}
