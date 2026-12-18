import SwiftUI
import CompressorCore

private enum InspectorTab: String, CaseIterable, Identifiable {
    case encoding = "编码"
    case color = "色彩"
    case rules = "规则"
    case audio = "音频"
    case editing = "剪辑"
    case filters = "滤镜"
    var id: Self { self }
    var icon: String {
        switch self {
        case .encoding: "film"
        case .color: "circle.lefthalf.filled"
        case .rules: "arrow.up.left.and.arrow.down.right"
        case .audio: "waveform"
        case .editing: "scissors"
        case .filters: "camera.filters"
        }
    }
}

struct SettingsInspector: View {
    @Bindable var store: AppStore
    let source: MediaInfo
    private var settings: TranscodeSettings { store.selected?.settings ?? TranscodeSettings() }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tab: InspectorTab = .encoding
    @State private var catalog = false
    @State private var filterSearch = ""
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(store.isMultipleSelection ? "同步设置 · \(store.selectedJobs.count) 项" : "转码设置").font(.headline)
                Spacer()
                Menu { ForEach(BatchApplyScope.allCases) { scope in
                    Button("套用\(L10n.tr(scope.rawValue))到其他待处理项") { store.applyToAll(scope) }
                } } label: { Image(systemName: "square.stack.3d.up") }.menuStyle(.borderlessButton).fixedSize().help("批量套用设置").disabled(store.isBusy)
            }.padding()
            if store.isMultipleSelection {
                Text("仅同步修改项 · 参考文件：\(source.url.lastPathComponent)。")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom, 10)
            }
            GlassEffectContainer(spacing: 6) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(InspectorTab.allCases) { section in
                        Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { tab = section } } label: {
                            Label(LocalizedStringKey(section.rawValue), systemImage: section.icon).font(.callout.weight(tab == section ? .semibold : .regular))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .contentShape(Rectangle())
                                .foregroundStyle(tab == section ? Color.accentColor : Color.secondary)
                                .modifier(GlassSurface(radius: 10, tint: tab == section ? Color.accentColor.opacity(0.15) : nil, interactive: true))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(tab == section ? [.isSelected] : [])
                    }
                }
            }.padding(.horizontal, 14).padding(.bottom, 12)
            Divider()
            Form {
                switch tab {
                case .encoding: encoding
                case .color: color
                case .rules: rules
                case .audio: audio
                case .editing: editing
                case .filters: filters
                }
            }.formStyle(.grouped).disabled(store.isBusy)
            if let issue = store.selectionIssues.first {
                Label("\(store.selectionIssues.count) 项需调整：\(issue.message)", systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.orange)
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.background)
            }
        }
        .sheet(isPresented: $catalog) {
            VStack(alignment: .leading, spacing: 16) {
                HStack { Text("可用 FFmpeg 滤镜").font(.title2); Spacer(); Button("完成") { catalog = false } }
                Text("使用名称及参数组合，例如 eq=contrast=1.05:saturation=1.1。滤镜以逗号连接，先执行内置调整，再执行高级滤镜。").foregroundStyle(.secondary)
                TextField("搜索滤镜名称", text: $filterSearch).textFieldStyle(.roundedBorder)
                List((store.tools?.filters ?? []).sorted().filter { filterSearch.isEmpty || $0.localizedCaseInsensitiveContains(filterSearch) }, id: \.self) { name in
                    Text(name).font(.body.monospaced()).textSelection(.enabled)
                }
            }.padding(24).frame(width: 640, height: 500)
        }
    }
    private var encoding: some View {
        Group {
            Section("视频") {
                BatchPicker(title: "格式", store: store, path: \.codec)
                BatchPicker(title: "编码器", store: store, path: \.encoder)
                BatchPicker(title: "容器", store: store, path: \.container)
                LabeledContent("实际编码器", value: settings.encoder == .hardware && ![VideoCodec.h264, .hevc].contains(settings.codec) ? L10n.tr("不支持此组合") : settings.encoderName)
                if settings.codec == .vp9 { Text("VP9 支持 MKV、SDR 8/10-bit。保留 HDR 请选 AV1 或 HEVC。").font(.caption).foregroundStyle(.secondary) }
                if let tools = store.tools, !tools.encoders.contains(settings.encoderName) {
                    Label("此引擎没有所选编码器", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                }
            }
            Section("质量与速度") {
                BatchPicker(title: "控制", store: store, path: \.qualityMode)
                if settings.usesBitrate {
                    BatchNumber(title: "视频 kb/s", store: store, path: \.videoKbps)
                    Text("目标平均码率；实际大小受内容和编码器控制影响。").font(.caption).foregroundStyle(.secondary)
                } else if settings.encoder == .hardware {
                    BatchSlider(store: store, path: \.vtQualityValue, range: 1...100, step: 1, title: "硬件质量").accessibilityLabel("VideoToolbox 质量")
                    HStack { Text("更小体积"); Spacer(); Text("更高质量") }.font(.caption2).foregroundStyle(.secondary)
                    Text("硬件质量越高，通常体积越大。不同系统的刻度可能不同，建议先试编码。").font(.caption).foregroundStyle(.secondary)
                } else {
                    let recommendation = Planner.recommend(source, settings: settings, analysis: store.selected?.analysis, preset: store.qualityRecommendationPreset)
                    BatchSlider(store: store, path: \.crf, range: 0...settings.codec.maximumCRF, step: 1, title: "CRF").accessibilityLabel("恒定质量 CRF")
                    HStack { Text("更高质量"); Spacer(); Text("更小体积") }.font(.caption2).foregroundStyle(.secondary)
                    Button(store.isMultipleSelection ? "按各文件分别推荐质量" : "采用建议质量 · \(Int(recommendation.crf))", action: store.recommendSelectedQuality)
                    DisclosureGroup("推荐依据") { Text(recommendation.explanation).font(.caption).foregroundStyle(.secondary) }
                        .font(.caption)
                }
                if settings.encoder == .software {
                    Picker("速度", selection: store.enumField(\.speed)) {
                        if store.isMixed(\.speed) { Text("多种值").tag(EncodingSpeed?.none) }
                        ForEach(EncodingSpeed.allCases, id: \.self) { Text(LocalizedStringKey($0.label)).tag(Optional($0)) }
                    }
                } else {
                    BatchPicker(title: "硬件策略", store: store, path: \.options.encoding.hardwareStrategy)
                    Text("质量、速度与节能策略均为离线编码；跟随系统保留引擎默认行为。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let tools = store.tools {
                        let required = HardwareEncodingStrategy.quality.requiredOptions
                        let available = tools.encoderOptions[settings.encoderName] ?? []
                        if required.isSubset(of: available) {
                            Text("引擎提供策略参数；具体效果取决于设备与系统。").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(tools.encoderOptionErrors[settings.encoderName] ?? "引擎策略参数不完整，可使用跟随系统。")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
            Section("分段质量") {
                if store.isMultipleSelection {
                    Text("分段质量按单文件时间轴设定，请单选文件后编辑。").font(.caption).foregroundStyle(.secondary)
                } else {
                    let segments = settings.options.qualitySegments ?? []
                    if segments.isEmpty {
                        Text("可为暗场、动作戏或片尾等时间段单独指定质量；未覆盖区间自动沿用全局质量。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        QualitySegmentTimelineView(
                            segments: segments,
                            sourceDuration: source.duration,
                            settings: settings,
                            playhead: store.playhead,
                            canSeek: !store.previewingOutput && !store.isBusy,
                            onSeek: store.seekSource(to:),
                            compact: true,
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
                        .padding(.vertical, 4)
                        ForEach(segments) { segment in
                            QualitySegmentRow(
                                segment: segment,
                                sourceDuration: source.duration,
                                settings: settings,
                                playhead: store.playhead,
                                canGrabPlayhead: !store.previewingOutput,
                                onUpdate: { updated in
                                    store.change { current in
                                        var list = current.options.qualitySegments ?? []
                                        if let idx = list.firstIndex(where: { $0.id == updated.id }) {
                                            list[idx] = updated
                                            current.options.qualitySegments = list
                                        }
                                    }
                                },
                                onDelete: {
                                    store.change { current in
                                        var list = current.options.qualitySegments ?? []
                                        list.removeAll { $0.id == segment.id }
                                        current.options.qualitySegments = list.isEmpty ? nil : list
                                    }
                                }
                            )
                        }
                    }
                    let trimEnd = settings.trimEnd == 0 ? source.duration : settings.trimEnd
                    let available = QualitySegment.availableRange(in: settings, sourceDuration: source.duration,
                                                                  playhead: store.previewingOutput ? settings.trimStart : store.playhead)
                    HStack {
                        Button("自动识别分段", systemImage: "sparkles", action: store.detectQualitySegments)
                            .disabled(!store.canStartWork || trimEnd - settings.trimStart < 12)
                        Button("添加分段", systemImage: "plus") {
                            guard let available else { return }
                            let seg = QualitySegment(
                                start: available.lowerBound, end: available.upperBound,
                                crf: settings.crf,
                                vtQuality: settings.vtQuality,
                                videoKbps: settings.videoKbps,
                                label: ""
                            )
                            store.change { current in
                                var list = current.options.qualitySegments ?? []
                                list.append(seg)
                                list.sort { $0.start < $1.start }
                                current.options.qualitySegments = list
                            }
                        }.disabled(available == nil)
                        if !segments.isEmpty {
                            Button("清除全部", role: .destructive) {
                                store.change { $0.options.qualitySegments = nil }
                            }
                        }
                    }.controlSize(.small)
                    Text("分段只改变视频质量，音轨和字幕统一封装。自动识别需要至少 12 秒的剪辑。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("高级编码") {
                BatchPicker(title: "内容调优", store: store, path: \.options.tune).disabled(settings.encoder == .hardware || [.av1, .vp9].contains(settings.codec))
                BatchNumber(title: "关键帧间隔 / 秒", store: store, path: \.options.keyframeSeconds)
                BatchNumber(title: "峰值码率 / kb/s", store: store, path: \.options.maxVideoKbps)
                BatchNumber(title: "码率缓冲 / 秒", store: store, path: \.options.encoding.bufferSeconds)
                    .disabled(settings.options.maxVideoKbps == 0 && !store.isMixed(\.options.maxVideoKbps))
                if settings.encoder == .software && [.h264, .hevc].contains(settings.codec) {
                    BatchNumber(title: "最多 B 帧", store: store, path: \.options.encoding.bFrames)
                    BatchNumber(title: "参考帧数", store: store, path: \.options.encoding.referenceFrames)
                    Text("B 帧：-1 自动，0 禁用，1–8 手动。参考帧：0 自动，1–6 手动。").font(.caption).foregroundStyle(.secondary)
                    if settings.codec == .hevc {
                        Text("正式转码自动分配 CPU 线程；试编码限制线程池，减少界面竞争。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if settings.encoder == .software && [.av1, .vp9].contains(settings.codec) {
                    BatchNumber(title: "数值速度覆盖", store: store, path: \.options.encoding.speedOverride)
                    Text("-1 跟随速度预设；\(settings.codec == .av1 ? "AV1 0–8" : "VP9 0–5")，越小通常越慢，0 可能耗时很长。").font(.caption).foregroundStyle(.secondary)
                }
                BatchToggle(title: "VideoToolbox 硬件解码（失败自动回退软件）", store: store, path: \.options.encoding.useHardwareDecoding)
                if let tools = store.tools, !tools.hwaccels.contains("videotoolbox") {
                    Text("当前引擎未检测到 VideoToolbox 硬件解码。").font(.caption).foregroundStyle(.orange)
                }
                Text("关键帧和峰值码率设为 0 时自动调整。缓冲秒数仅在限制峰值码率时生效。").font(.caption).foregroundStyle(.secondary)
                Button("重置高级编码") { store.change {
                    $0.options.encoding = EncodingControls(); $0.options.tune = .none
                    $0.options.keyframeSeconds = 0; $0.options.maxVideoKbps = 0
                } }
            }
            Section("封装与信息") {
                BatchToggle(title: "为在线播放优化 MP4", store: store, path: \.options.fastStart).disabled(settings.container != .mp4)
                BatchToggle(title: "保留文件元信息", store: store, path: \.options.copyMetadata)
                BatchToggle(title: "保留章节", store: store, path: \.options.copyChapters)
                BatchPicker(title: "字幕", store: store, path: \.options.subtitles)
                if settings.options.subtitles == .selected {
                    ForEach(0..<source.subtitleCount, id: \.self) { index in
                        Toggle(subtitleLabel(index), isOn: Binding(get: {
                            !store.isMixed(\.options.selectedSubtitleIndices) && (settings.options.selectedSubtitleIndices ?? []).contains(index)
                        }, set: { enabled in
                            store.change { value in
                                var indices = Set(value.options.selectedSubtitleIndices ?? [])
                                if enabled { indices.insert(index) } else { indices.remove(index) }
                                value.options.subtitles = .selected; value.options.selectedSubtitleIndices = indices.sorted()
                            }
                        }))
                    }
                    if store.isMixed(\.options.selectedSubtitleIndices) { Text("多种字幕选择").font(.caption).foregroundStyle(.secondary) }
                    Text("按编号批量应用；保存预设不携带编号，改为复制全部字幕。").font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("字幕语言与标题") {
                    ForEach(0..<source.subtitleCount, id: \.self) { index in
                        TrackMetadataEditor(store: store, audio: false, index: index)
                    }
                    Button("重置全部字幕标记") { store.change { $0.options.subtitleMetadata = nil } }
                    Text("仅修改保留的字幕；留空保持原值。轨道标记不保存到预设。").font(.caption).foregroundStyle(.secondary)
                }
                defaultTrackPicker(audio: false)
                BatchToggle(title: "保留字体附件（MKV）", store: store, path: \.options.copyFonts)
                if let attachments = source.attachments {
                    Text("源文件 \(attachments.count) 个附件，其中 \(attachments.filter(\.isFont).count) 个识别为字体。").font(.caption).foregroundStyle(.secondary)
                } else { Text("旧任务请重新读取媒体信息以获取附件列表。").font(.caption).foregroundStyle(.secondary) }
                Text("字幕和字体需要 MKV。SRT / ASS / SSA 自动跟随剪切；其他字幕请检查片段边界。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func defaultTrackPicker(audio: Bool) -> some View {
        let path: WritableKeyPath<TranscodeSettings, Int?> = audio ? \.options.defaultAudioIndex : \.options.defaultSubtitleIndex
        let count = audio ? source.audio.count : source.subtitleCount
        let value = store.field(path).wrappedValue ?? -2
        return Picker(audio ? "默认音轨" : "默认字幕", selection: Binding(get: {
            store.isMixed(path) ? -3 : value
        }, set: { selection in
            guard selection != -3 else { return }
            store.field(path).wrappedValue = selection == -2 ? nil : selection
        })) {
            if store.isMixed(path) { Text("多种值").tag(-3) }
            Text("自动（封装默认行为）").tag(-2)
            Text("均不设为默认").tag(-1)
            ForEach(0..<count, id: \.self) { Text("源\(audio ? "音轨" : "字幕") \($0 + 1)").tag($0) }
            if value >= count { Text("源轨 \(value + 1)（此素材不存在）").tag(value) }
        }
    }
    private func subtitleLabel(_ index: Int) -> String {
        guard let tracks = source.subtitles, tracks.indices.contains(index) else { return "字幕 \(index + 1)（重新读取可获取详细信息）" }
        let track = tracks[index]
        return "字幕 \(index + 1) · \(track.language) · \(track.codec)" + (track.title.map { " · " + $0 } ?? "")
    }

    private var color: some View {
        Group {
            Section("源文件色彩") {
                LabeledContent("动态范围", value: source.dynamicRangeLabel)
                LabeledContent("位深", value: "\(source.bitDepth)-bit")
                LabeledContent("色域", value: source.colorPrimaries)
                LabeledContent("传递函数", value: source.colorTransfer)
                if let cll = source.hdrMetadata?.maxCLL { LabeledContent("MaxCLL", value: "\(cll) nits") }
                if let fall = source.hdrMetadata?.maxFALL { LabeledContent("MaxFALL", value: "\(fall) nits") }
                if source.hdrMetadata?.masteringDisplay != nil { Label("已读取主显示器元数据", systemImage: "checkmark.seal").font(.caption).foregroundStyle(.secondary) }
            }
            Section("输出色彩") {
                BatchPicker(title: "位深", store: store, path: \.options.bitDepth)
                BatchPicker(title: "动态范围", store: store, path: \.options.hdrMode)
                if store.selectedJobs.contains(where: { $0.source.isHDR }) && settings.options.hdrMode == .preserve {
                    Button("使用 HEVC 软件 · 10-bit") {
                        store.change { $0.codec = .hevc; $0.encoder = .software; $0.options.bitDepth = .ten; $0.options.tune = .none }
                    }
                    Text("保留 HDR 需 AV1 或 HEVC 软件 10-bit 编码。").font(.caption).foregroundStyle(.secondary)
                }
                if store.selectedJobs.contains(where: { $0.source.isHDR }) && settings.options.hdrMode == .sdr {
                    BatchPicker(title: "色调映射", store: store, path: \.options.toneMap)
                    BatchNumber(title: "参考白亮度 / nits", store: store, path: \.options.sdrWhiteNits)
                    Text("转换为 BT.709 SDR，需要支持 zscale 和 tonemap 的引擎。").font(.caption).foregroundStyle(.secondary)
                    if store.tools?.filters.contains("zscale") == false { Label("当前引擎缺少 zscale", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                }
                if !source.isHDR { Text("10-bit 可减少处理中的色带，不会恢复已丢失的细节。").font(.caption).foregroundStyle(.secondary) }
            }
            if store.selectedJobs.contains(where: { $0.source.hdrMetadata?.hasDynamicMetadata == true }) {
                Section("动态 HDR") {
                    BatchToggle(title: "允许舍弃动态元数据", store: store, path: \.options.allowDynamicHDRLoss)
                    Text("不保留 Dolby Vision / HDR10+ 动态元数据。Dolby Vision 仅支持 Profile 8 的 HDR 基础层，其他 Profile 会阻止转码。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private var audio: some View {
        Group {
            Section("音轨") {
                BatchPicker(title: "选择", store: store, path: \.options.audioTracks)
                if settings.options.audioTracks == .selected {
                    ForEach(Array(source.audio.enumerated()), id: \.offset) { index, track in
                        Toggle("音轨 \(index + 1) · \(track.language) · \(track.codec.uppercased())", isOn: Binding(get: {
                            !store.isMixed(\.options.selectedAudioIndices) && (settings.options.selectedAudioIndices ?? []).contains(index)
                        }, set: { enabled in
                            store.change { value in
                                var indices = Set(value.options.selectedAudioIndices ?? [])
                                if enabled { indices.insert(index) } else { indices.remove(index) }
                                value.options.audioTracks = .selected
                                value.options.selectedAudioIndices = indices.sorted()
                            }
                        }))
                    }
                    if store.isMixed(\.options.selectedAudioIndices) { Text("所选文件的指定音轨不同").font(.caption).foregroundStyle(.secondary) }
                    Text("按源编号选择，批量使用相同编号。预设不保存素材专属编号。").font(.caption).foregroundStyle(.secondary)
                }
                defaultTrackPicker(audio: true)
                BatchPicker(title: "处理", store: store, path: \.audioMode)
                if settings.audioMode == .aac {
                    BatchNumber(title: "每轨码率 / kb/s", store: store, path: \.audioKbps)
                    BatchPicker(title: "声道", store: store, path: \.options.audioChannels)
                    Picker("采样率", selection: store.enumField(\.options.audioSampleRate)) {
                        if store.isMixed(\.options.audioSampleRate) { Text("多种值").tag(Int?.none) }
                        Text("保持原值").tag(Optional(0)); Text("44.1 kHz").tag(Optional(44100)); Text("48 kHz").tag(Optional(48000)); Text("96 kHz").tag(Optional(96000))
                    }
                    BatchSlider(store: store, path: \.options.audioGainDB, range: -30...20, step: 0.5, title: "增益", format: { String(format: "%+.1f dB", $0) }).accessibilityLabel("音频增益")
                }
                if settings.audioMode == .copy {
                    Text("音频按原始编码复制。调整声道、采样率、增益或滤镜时需要切换至 AAC。").font(.caption).foregroundStyle(.secondary)
                    Button("重置音频处理参数") {
                        store.change {
                            $0.options.audioChannels = .source; $0.options.audioSampleRate = 0; $0.options.audioGainDB = 0; $0.audioFilter = ""
                            $0.options.filters.highpassHz = 0; $0.options.filters.lowpassHz = 0
                        }
                    }
                }
            }
            Section("音轨语言与标题") {
                DisclosureGroup("编辑逐轨标记") {
                    ForEach(source.audio.indices, id: \.self) { index in
                        TrackMetadataEditor(store: store, audio: true, index: index)
                    }
                    Button("重置全部音轨标记") { store.change { $0.options.audioMetadata = nil } }
                    Text("仅修改保留的音轨；留空保持原值。轨道标记不保存到预设。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("源音轨") {
                ForEach(Array(source.audio.enumerated()), id: \.offset) { index, track in
                    LabeledContent("音轨 \(index + 1)") {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("\(track.codec.uppercased()) · \(track.channels) 声道")
                            Text("\(track.sampleRate) Hz · \(track.language)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if source.audio.isEmpty { Text("此文件没有音轨").foregroundStyle(.secondary) }
            }
        }
    }
    private var rules: some View {
        Group {
            Section("自适应尺寸") {
                BatchPicker(title: "规则", store: store, path: \.sizeRule)
                if settings.sizeRule == .ratio || settings.sizeRule == .conditional {
                    BatchSlider(store: store, path: \.scale, range: 0.05...1, step: 0.05, title: "宽高比例", format: { $0.formatted(.percent.precision(.fractionLength(0))) }).accessibilityLabel("宽高缩放比例")
                }
                if settings.sizeRule == .limit { BatchNumber(title: "长边上限", store: store, path: \.longEdge) }
                if settings.sizeRule == .conditional { BatchNumber(title: "长边超过", store: store, path: \.threshold) }
                BatchPicker(title: "降采样", store: store, path: \.scaling)
                Text("按显示比例缩小，保持画面比例（宽高各减半时约为四分之一像素数）。").font(.caption).foregroundStyle(.secondary)
            }
            Section("自适应帧率") {
                BatchPicker(title: "规则", store: store, path: \.fpsRule)
                if settings.fpsRule == .limit { BatchNumber(title: "最高 fps", store: store, path: \.maxFPS) }
                if settings.fpsRule == .ratio {
                    BatchSlider(store: store, path: \.fpsScale, range: 0.05...1, step: 0.05, title: "帧率比例", format: { $0.formatted(.percent.precision(.fractionLength(0))) }).accessibilityLabel("帧率比例")
                }
                Text("仅降低超出上限的帧率，不插帧。").font(.caption).foregroundStyle(.secondary)
            }
            Section(store.isMultipleSelection ? "参考文件的规则结果" : "此文件的规则结果") {
                if let plan = store.selected.flatMap({ store.resolvedPlan(for: $0) }) ?? (try? Planner.resolve(source, settings)) {
                    LabeledContent("尺寸", value: "\(plan.width) × \(plan.height)")
                    LabeledContent("帧率", value: "\(Display.fps(plan.fps)) fps")
                } else { Text("请检查设置中的无效值或不支持的源格式。").foregroundStyle(.orange) }
                Button("将尺寸规则套用到所有待处理项") { store.applyToAll(.geometry) }
                Button("将帧率规则套用到所有待处理项") { store.applyToAll(.frameRate) }
            }
        }
    }
    private var editing: some View {
        Group {
            Section("截取片段") {
                HStack {
                    Button("当前画面设为入点") { store.change { $0.trimStart = min(store.playhead, max(0, source.duration - 0.1)) } }
                    Button("设为出点") { if store.playhead > settings.trimStart { store.change { $0.trimEnd = min(store.playhead, source.duration) } } }
                }.controlSize(.small).disabled(store.previewingOutput || store.isMultipleSelection)
                BatchNumber(title: "入点 / 秒", store: store, path: \.trimStart)
                BatchNumber(title: "出点 / 秒", store: store, path: \.trimEnd)
                Text("出点 0 表示原片结尾。源时长 \(source.duration, specifier: "%.2f") 秒。视频重新编码可精确剪切；复制音轨按音频包边界处理。").font(.caption).foregroundStyle(.secondary)
                Button("恢复完整片段") { store.change { $0.trimStart = 0; $0.trimEnd = 0 } }
            }
            Section("裁剪画面 · 像素") {
                BatchNumber(title: "左", store: store, path: \.cropLeft)
                BatchNumber(title: "右", store: store, path: \.cropRight)
                BatchNumber(title: "上", store: store, path: \.cropTop)
                BatchNumber(title: "下", store: store, path: \.cropBottom)
                Text("边距使用偶数像素。先裁剪，再旋转和缩放。").font(.caption).foregroundStyle(.secondary)
                BatchPicker(title: "旋转", store: store, path: \.rotation)
                Button("重置画面编辑") { store.change { $0.cropLeft = 0; $0.cropRight = 0; $0.cropTop = 0; $0.cropBottom = 0; $0.rotation = .none } }
            }
        }
    }
    private var filters: some View {
        Group {
            Section("常用滤镜") {
                BatchToggle(title: "轻度降噪", store: store, path: \.denoise)
                BatchToggle(title: "对标记为隔行的帧去隔行", store: store, path: \.deinterlace)
                BatchToggle(title: "水平镜像", store: store, path: \.options.filters.mirrorHorizontal)
                BatchToggle(title: "垂直镜像", store: store, path: \.options.filters.mirrorVertical)
                BatchSlider(store: store, path: \.options.filters.sharpen, range: 0...1.5, step: 0.1, title: "锐化（0 关闭）", format: { String(format: "%.1f", $0) })
                BatchToggle(title: "轻度去色带", store: store, path: \.options.filters.deband)
                BatchToggle(title: "灰度画面", store: store, path: \.options.filters.grayscale)
                Text("锐化、去色带和灰度仅支持 SDR。效果请查看试编码，播放器不实时预览滤镜。").font(.caption).foregroundStyle(.secondary)
            }
            Section("常用音频滤镜") {
                BatchNumber(title: "高通截止 / Hz", store: store, path: \.options.filters.highpassHz)
                BatchNumber(title: "低通截止 / Hz", store: store, path: \.options.filters.lowpassHz)
                Text("0 关闭。高通削减低频，低通削减高频；需要 AAC。").font(.caption).foregroundStyle(.secondary)
                if settings.audioMode != .aac {
                    Button("切换为 AAC 以应用音频滤镜") { store.change { $0.audioMode = .aac } }
                }
                Button("重置常用滤镜") { store.change {
                    $0.options.filters = FilterControls(); $0.denoise = false; $0.deinterlace = false
                } }
            }
            Section("高级视频滤镜") {
                BatchText(title: "例如 eq=contrast=1.05", store: store, path: \.videoFilter).lineLimit(3...7).font(.body.monospaced())
                Text("在内置滤镜后执行，用逗号连接。尺寸和帧率以成片为准。").font(.caption).foregroundStyle(.secondary)
            }
            Section("高级音频滤镜") {
                BatchText(title: "例如 loudnorm=I=-16:TP=-1.5", store: store, path: \.audioFilter).lineLimit(3...5).font(.body.monospaced())
                Text("需要选择 AAC 音频模式；复制音轨无法应用滤镜。").font(.caption).foregroundStyle(.secondary)
            }
            Button("查看当前引擎支持的滤镜") { catalog = true }
        }
    }
}


private struct TrackMetadataEditor: View {
    @Bindable var store: AppStore
    let audio: Bool
    let index: Int
    @State private var editToken = UUID()
    private enum Field: Hashable { case language, title }
    @FocusState private var focused: Field?
    private var values: [TrackMetadataEdit] {
        store.selectedJobs.map { job in
            (audio ? job.settings.options.audioMetadata : job.settings.options.subtitleMetadata)?[index] ?? TrackMetadataEdit()
        }
    }
    private func mixed<Value: Equatable>(_ path: KeyPath<TrackMetadataEdit, Value>) -> Bool {
        guard let first = values.first else { return false }
        return values.contains { $0[keyPath: path] != first[keyPath: path] }
    }
    private func field(_ path: WritableKeyPath<TrackMetadataEdit, String>) -> Binding<String> {
        Binding(get: { mixed(path) ? "" : (values.first ?? TrackMetadataEdit())[keyPath: path] },
                set: { value in update { $0[keyPath: path] = value } })
    }
    private func update(_ transform: (inout TrackMetadataEdit) -> Void) {
        store.edit(ids: store.selectionIDs, token: editToken) { settings, _ in
            var edits = (audio ? settings.options.audioMetadata : settings.options.subtitleMetadata) ?? [:]
            var edit = edits[index] ?? TrackMetadataEdit()
            transform(&edit)
            if edit.isEmpty { edits.removeValue(forKey: index) } else { edits[index] = edit }
            if audio { settings.options.audioMetadata = edits.isEmpty ? nil : edits }
            else { settings.options.subtitleMetadata = edits.isEmpty ? nil : edits }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(audio ? "音轨" : "字幕") \(index + 1)").font(.subheadline.weight(.medium))
            TextField("语言", text: field(\.language), prompt: Text(mixed(\.language) ? "多种值" : "zho / eng / jpn；空白不覆盖"))
                .focused($focused, equals: .language).onSubmit { focused = nil }
            TextField("标题", text: field(\.title), prompt: Text(mixed(\.title) ? "多种值" : "空白不覆盖"))
                .focused($focused, equals: .title).onSubmit { focused = nil }
                .disabled(!mixed(\.clearTitle) && values.first?.clearTitle == true)
            Toggle("清除标题" + (mixed(\.clearTitle) ? "（多种值）" : ""), isOn: Binding(get: {
                !mixed(\.clearTitle) && values.first?.clearTitle == true
            }, set: { value in editToken = UUID(); update { $0.clearTitle = value } }))
        }.padding(.vertical, 6)
            .onChange(of: focused) { if focused != nil { editToken = UUID() } }
            .onChange(of: store.selectionIDs) { focused = nil; editToken = UUID() }
    }
}

struct QualitySegmentTimelineView: View {
    let segments: [QualitySegment]
    let sourceDuration: Double
    let settings: TranscodeSettings
    let playhead: Double
    let canSeek: Bool
    let onSeek: (Double) -> Void
    var compact: Bool = false
    let onCommit: (QualitySegment) -> Void

    @State private var draggingID: UUID?
    @State private var draggingStartEdge: Bool = false
    @State private var draftSegment: QualitySegment?

    private var trimStart: Double { max(0, min(settings.trimStart, sourceDuration)) }
    private var trimEnd: Double {
        let end = settings.trimEnd == 0 ? sourceDuration : settings.trimEnd
        return max(trimStart + 0.1, min(end, sourceDuration))
    }
    private var totalSpan: Double { max(0.1, trimEnd - trimStart) }
    private var displayedSegments: [QualitySegment] {
        segments.map { seg in
            if let draft = draftSegment, draft.id == seg.id { return draft }
            return seg
        }.filter { $0.end > trimStart && $0.start < trimEnd }.sorted { $0.start < $1.start }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let barHeight: CGFloat = compact ? 30 : 38
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                        )
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture().onEnded { value in
                                guard canSeek else { return }
                                let ratio = min(1, max(0, value.location.x / width))
                                onSeek(trimStart + Double(ratio) * totalSpan)
                            }
                        )

                    ForEach(displayedSegments) { seg in
                        let clampedStart = max(trimStart, min(trimEnd, seg.start))
                        let clampedEnd = max(clampedStart, min(trimEnd, seg.end))
                        let x = CGFloat((clampedStart - trimStart) / totalSpan) * width
                        let segWidth = max(14, CGFloat((clampedEnd - clampedStart) / totalSpan) * width)
                        let tint = segmentTint(for: seg)
                        let isDragging = draggingID == seg.id

                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(tint.opacity(isDragging ? 0.45 : 0.30))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(tint, lineWidth: isDragging ? 2 : 1)
                                )
                            if segWidth >= (compact ? 42 : 56) {
                                Text(compact ? shortQualityLabel(for: seg) : fullLabel(for: seg))
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 8)
                            }

                            HStack(spacing: 0) {
                                handleView(tint: tint, active: isDragging && draggingStartEdge)
                                    .opacity(seg.start >= trimStart ? 1 : 0)
                                    .allowsHitTesting(seg.start >= trimStart)
                                    .gesture(edgeDragGesture(for: seg, isStartEdge: true, width: width))
                                Spacer(minLength: 0)
                                handleView(tint: tint, active: isDragging && !draggingStartEdge)
                                    .opacity(seg.end <= trimEnd ? 1 : 0)
                                    .allowsHitTesting(seg.end <= trimEnd)
                                    .gesture(edgeDragGesture(for: seg, isStartEdge: false, width: width))
                            }
                        }
                        .frame(width: segWidth, height: barHeight - 4)
                        .offset(x: min(max(0, x), max(0, width - segWidth)))
                        .help("\(fullLabel(for: seg)) · \(Display.seconds(seg.start))–\(Display.seconds(seg.end))")
                        .onTapGesture {
                            guard canSeek else { return }
                            onSeek(clampedStart)
                        }
                    }

                    if canSeek && playhead >= trimStart && playhead <= trimEnd {
                        let px = CGFloat((playhead - trimStart) / totalSpan) * width
                        Rectangle()
                            .fill(Color.primary)
                            .frame(width: 2, height: barHeight + 4)
                            .offset(x: min(max(0, px - 1), max(0, width - 2)))
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: barHeight)
            }
            .frame(height: compact ? 30 : 38)

            HStack(spacing: 8) {
                if let draft = draftSegment {
                    Text("\(fullLabel(for: draft)) · \(Display.seconds(draft.start))–\(Display.seconds(draft.end))")
                        .font(.caption2).foregroundStyle(.primary).monospacedDigit()
                } else {
                    Text(Display.seconds(trimStart))
                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    if !compact && canSeek {
                        Label("点击定位画面 · 拖动边界微调", systemImage: "arrow.left.and.right")
                            .font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                    }
                    Text(Display.seconds(trimEnd))
                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .allowsHitTesting(canSeek)
        .onChange(of: canSeek) { draggingID = nil; draftSegment = nil }
        .onChange(of: segments) { draggingID = nil; draftSegment = nil }
    }

    private func handleView(tint: Color, active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(active ? Color.white : tint)
            .frame(width: compact ? 6 : 7, height: compact ? 18 : 22)
            .contentShape(Rectangle().inset(by: -5))
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() }
                else { NSCursor.pop() }
            }
    }

    private func edgeDragGesture(for segment: QualitySegment, isStartEdge: Bool, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let sorted = segments.sorted { $0.start < $1.start }
                guard canSeek, let idx = sorted.firstIndex(where: { $0.id == segment.id }) else { return }
                // Use the original boundary and total translation, independent of the moving handle.
                var updated = sorted[idx]
                let delta = Double(value.translation.width / width) * totalSpan
                let lower = isStartEdge
                    ? max(trimStart, idx > 0 ? sorted[idx - 1].end : trimStart)
                    : max(trimStart, updated.start + QualitySegment.minimumDuration)
                let upper = isStartEdge
                    ? min(trimEnd, updated.end - QualitySegment.minimumDuration)
                    : min(trimEnd, idx + 1 < sorted.count ? sorted[idx + 1].start : trimEnd)
                guard lower <= upper else { return }
                let original = isStartEdge ? updated.start : updated.end
                let target = min(upper, max(lower, original + delta))
                if isStartEdge { updated.start = target } else { updated.end = target }
                draggingID = segment.id
                draggingStartEdge = isStartEdge
                draftSegment = updated
            }
            .onEnded { _ in
                if canSeek, let final = draftSegment, final.id == segment.id {
                    onCommit(final)
                    onSeek(isStartEdge ? final.start : final.end)
                }
                draggingID = nil
                draftSegment = nil
            }
    }

    private func segmentTint(for seg: QualitySegment) -> Color {
        if settings.usesBitrate {
            return seg.videoKbps > settings.videoKbps ? .blue : (seg.videoKbps < settings.videoKbps ? .orange : .teal)
        } else if settings.encoder == .hardware {
            return seg.vtQuality > settings.vtQuality ? .blue : (seg.vtQuality < settings.vtQuality ? .orange : .teal)
        } else {
            return seg.crf < settings.crf ? .blue : (seg.crf > settings.crf ? .orange : .teal)
        }
    }

    private func shortQualityLabel(for seg: QualitySegment) -> String {
        if settings.usesBitrate { return "\(seg.videoKbps)k" }
        if settings.encoder == .hardware { return "Q\(seg.vtQuality)" }
        return "CRF \(Int(seg.crf))"
    }

    private func fullLabel(for seg: QualitySegment) -> String {
        let q = shortQualityLabel(for: seg)
        return seg.label.isEmpty ? q : "\(seg.label) · \(q)"
    }
}

private struct QualitySegmentRow: View {
    let segment: QualitySegment
    let sourceDuration: Double
    let settings: TranscodeSettings
    let playhead: Double
    let canGrabPlayhead: Bool
    let onUpdate: (QualitySegment) -> Void
    let onDelete: () -> Void

    @State private var draft: QualitySegment
    init(segment: QualitySegment, sourceDuration: Double, settings: TranscodeSettings,
         playhead: Double, canGrabPlayhead: Bool,
         onUpdate: @escaping (QualitySegment) -> Void, onDelete: @escaping () -> Void) {
        self.segment = segment
        self.sourceDuration = sourceDuration
        self.settings = settings
        self.playhead = playhead
        self.canGrabPlayhead = canGrabPlayhead
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        _draft = State(initialValue: segment)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("备注（如暗场）", text: $draft.label)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commit() }
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }.buttonStyle(.borderless).help("删除此分段")
            }
            HStack(spacing: 6) {
                Text("起").font(.caption).foregroundStyle(.secondary)
                TextField("0", value: $draft.start, format: .number.precision(.fractionLength(0...2)))
                    .textFieldStyle(.roundedBorder).frame(width: 64)
                    .onSubmit { commit() }
                Text("止").font(.caption).foregroundStyle(.secondary)
                TextField("10", value: $draft.end, format: .number.precision(.fractionLength(0...2)))
                    .textFieldStyle(.roundedBorder).frame(width: 64)
                    .onSubmit { commit() }
                Text("秒").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if canGrabPlayhead {
                    Button("起=当前") {
                        draft.start = (min(max(0, playhead), max(0, sourceDuration - 0.5)) * 100).rounded() / 100
                        if draft.end <= draft.start + 0.5 { draft.end = min(sourceDuration, draft.start + 1) }
                        commit()
                    }.controlSize(.mini)
                    Button("止=当前") {
                        let next = (min(sourceDuration, max(draft.start + 0.5, playhead)) * 100).rounded() / 100
                        draft.end = next
                        commit()
                    }.controlSize(.mini)
                }
            }
            HStack(spacing: 8) {
                if settings.usesBitrate {
                    Text("码率 kb/s").font(.caption).foregroundStyle(.secondary)
                    TextField("2500", value: $draft.videoKbps, format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 84)
                        .onSubmit { commit() }
                } else if settings.encoder == .hardware {
                    Text("硬件质量").font(.caption).foregroundStyle(.secondary)
                    TextField("65", value: $draft.vtQuality, format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 64)
                        .onSubmit { commit() }
                } else {
                    Text("CRF").font(.caption).foregroundStyle(.secondary)
                    TextField("30", value: $draft.crf, format: .number.precision(.fractionLength(0...1)))
                        .textFieldStyle(.roundedBorder).frame(width: 64)
                        .onSubmit { commit() }
                }
                Spacer()
                if draft != segment {
                    Button("应用") { commit() }.controlSize(.mini)
                }
            }
        }
        .padding(.vertical, 6)
        .onChange(of: segment) { draft = segment }
    }

    private func commit() {
        var next = draft
        next.start = min(max(0, next.start), max(0, sourceDuration))
        next.end = min(max(0, next.end), sourceDuration)
        next.crf = min(settings.codec.maximumCRF, max(0, next.crf))
        next.vtQuality = min(100, max(1, next.vtQuality))
        next.videoKbps = min(200000, max(100, next.videoKbps))
        draft = next
        onUpdate(next)
    }
}
