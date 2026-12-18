import Foundation
import Synchronization

public struct ProcessOutput: Sendable { public var stdout: Data; public var stderr: String }

private final class ProcessExitBox: Sendable {
    private struct State {
        var exited = false
        var waiter: CheckedContinuation<Void, Never>?
        var killTask: Task<Void, Never>?
    }
    private let state = Mutex(State())
    var hasExited: Bool { state.withLock { $0.exited } }
    func markExited() {
        let (waiter, killTask) = state.withLock { s -> (CheckedContinuation<Void, Never>?, Task<Void, Never>?) in
            s.exited = true
            let w = s.waiter; s.waiter = nil
            let k = s.killTask; s.killTask = nil
            return (w, k)
        }
        killTask?.cancel()
        waiter?.resume()
    }
    func waitUntilExited() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyExited = state.withLock { s -> Bool in
                if s.exited { return true }
                s.waiter = continuation
                return false
            }
            if alreadyExited { continuation.resume() }
        }
    }
    func scheduleKillEscalation(pid: Int32) {
        let task = Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, !self.hasExited else { return }
            kill(pid, SIGCONT)
            kill(pid, SIGKILL)
        }
        let previous = state.withLock { s -> Task<Void, Never>? in
            if s.exited { return task }
            let old = s.killTask
            s.killTask = task
            return old
        }
        previous?.cancel()
    }
    func cancelKillEscalation() {
        let task = state.withLock { s -> Task<Void, Never>? in
            let old = s.killTask; s.killTask = nil; return old
        }
        task?.cancel()
    }
}

/// Uses files for both output streams so verbose encoders cannot deadlock on full pipes.
public enum ProcessRunner {
    public static func run(_ executable: URL, _ arguments: [String],
                           control: EncodingControl = EncodingControl(),
                           captureStdout: Bool = true,
                           statistics: (@Sendable (Double, Double, Double) -> Void)? = nil,
                           progress: (@Sendable (Double) -> Void)? = nil) async throws -> ProcessOutput {
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .userInitiated) {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-process-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let stdoutURL = directory.appendingPathComponent("stdout")
                let stderrURL = directory.appendingPathComponent("stderr")
                FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
                FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
                let out = try FileHandle(forWritingTo: stdoutURL), err = try FileHandle(forWritingTo: stderrURL)
                let reader = try FileHandle(forReadingFrom: stdoutURL)
                defer { try? out.close(); try? err.close(); try? reader.close() }
                let p = Process(); p.executableURL = executable; p.arguments = arguments
                p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
                let exitBox = ProcessExitBox()
                p.terminationHandler = { _ in exitBox.markExited() }
                try control.launch(p)
                defer { control.detach(terminating: p.isRunning) }
                let pid = p.processIdentifier
                let cancelObserver = control.observeCancel { exitBox.scheduleKillEscalation(pid: pid) }
                defer {
                    control.removeCancelObserver(cancelObserver)
                    exitBox.cancelKillEscalation()
                }
                var parser = ProgressParser()
                if progress != nil || statistics != nil {
                    while !exitBox.hasExited {
                        if let data = try reader.readToEnd(), !data.isEmpty {
                            parser.consume(data) { time, frames in
                                progress?(time); statistics?(time, frames, control.activeSeconds)
                            }
                        }
                        if exitBox.hasExited { break }
                        try await Task.sleep(for: .milliseconds(150))
                    }
                    if let data = try reader.readToEnd(), !data.isEmpty {
                        parser.consume(data) { time, frames in
                            progress?(time); statistics?(time, frames, control.activeSeconds)
                        }
                    }
                } else {
                    await exitBox.waitUntilExited()
                }
                if control.isCancelled { throw CancellationError() }
                // Long encoder logs must not be loaded in full just to display their tail.
                let errorReader = try FileHandle(forReadingFrom: stderrURL)
                defer { try? errorReader.close() }
                let errorBytes = try errorReader.seekToEnd()
                try errorReader.seek(toOffset: errorBytes > 65536 ? errorBytes - 65536 : 0)
                let errors = String(decoding: try errorReader.readToEnd() ?? Data(), as: UTF8.self)
                guard p.terminationStatus == 0 else { throw CompressorError.engine(String(errors.suffix(10000))) }
                let captured = captureStdout ? (try Data(contentsOf: stdoutURL, options: .mappedIfSafe)) : Data()
                return ProcessOutput(stdout: captured, stderr: errors)
            }.value
        } onCancel: { control.cancel() }
    }
}

public struct EngineTools: Sendable {
    public var ffmpeg: URL
    public var ffprobe: URL
    public var encoders: Set<String>
    public var filters: Set<String>
    public var hwaccels: Set<String> = []
    public var encoderOptions: [String: Set<String>] = [:]
    public var encoderOptionErrors: [String: String] = [:]

    static func parseEncoderOptions(_ help: String) -> Set<String> {
        Set(help.split(separator: "\n").compactMap { line in
            let words = line.split(whereSeparator: { $0.isWhitespace })
            guard words.count >= 2, words[0].hasPrefix("-"), words[1].hasPrefix("<") else { return nil }
            return String(words[0].dropFirst())
        })
    }
    static func parseHwaccels(_ output: String) -> Set<String> {
        Set(output.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains(":") else { return nil }
            return trimmed.lowercased()
        })
    }
    public static func discover(directory: String? = nil, control: EncodingControl? = nil) async throws -> EngineTools {
        let managedDirectory = ManagedEngineInstaller.latestInstalledDirectory()?.path
        let paths = [directory, Bundle.main.resourceURL?.appendingPathComponent("Engine").path,
                     managedDirectory, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].compactMap { $0 }
        guard let folder = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0 + "/ffmpeg") && FileManager.default.isExecutableFile(atPath: $0 + "/ffprobe") }) else {
            throw CompressorError.engine("未找到 FFmpeg 与 ffprobe，请在设置中下载或选择已有引擎。")
        }
        let ffmpeg = URL(fileURLWithPath: folder + "/ffmpeg"), ffprobe = URL(fileURLWithPath: folder + "/ffprobe")
        let outputs: (ProcessOutput, ProcessOutput, ProcessOutput?)
        if let control {
            // A shared cancellation controller owns one process at a time.
            let enc = try await ProcessRunner.run(ffmpeg, ["-hide_banner", "-encoders"], control: control)
            let fil = try await ProcessRunner.run(ffmpeg, ["-hide_banner", "-filters"], control: control)
            let hw = try? await ProcessRunner.run(ffmpeg, ["-hide_banner", "-hwaccels"], control: control)
            outputs = (enc, fil, hw)
        } else {
            async let enc = ProcessRunner.run(ffmpeg, ["-hide_banner", "-encoders"])
            async let fil = ProcessRunner.run(ffmpeg, ["-hide_banner", "-filters"])
            async let hw = try? ProcessRunner.run(ffmpeg, ["-hide_banner", "-hwaccels"])
            outputs = try await (enc, fil, hw)
        }
        func names(_ data: Data) -> Set<String> {
            Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
                let words = line.split(whereSeparator: { $0.isWhitespace }); return words.count > 1 ? String(words[1]) : nil
            })
        }
        let hwaccels = outputs.2.map { parseHwaccels(String(decoding: $0.stdout, as: UTF8.self)) } ?? []
        var tools = EngineTools(ffmpeg: ffmpeg, ffprobe: ffprobe, encoders: names(outputs.0.stdout), filters: names(outputs.1.stdout), hwaccels: hwaccels)
        // Help queries inspect wrapper options, not the device's runtime VT session.
        // Keep sequential when sharing the installer cancellation controller.
        for encoder in ["h264_videotoolbox", "hevc_videotoolbox"] where tools.encoders.contains(encoder) {
            try Task.checkCancellation()
            do {
                let help = try await ProcessRunner.run(ffmpeg, ["-hide_banner", "-h", "encoder=\(encoder)"], control: control ?? EncodingControl())
                let options = parseEncoderOptions(String(decoding: help.stdout, as: UTF8.self) + "\n" + help.stderr)
                tools.encoderOptions[encoder] = options
                if options.isEmpty { tools.encoderOptionErrors[encoder] = "引擎未返回可识别的参数列表。" }
            } catch is CancellationError { throw CancellationError() }
            catch { tools.encoderOptionErrors[encoder] = "无法读取引擎参数，请重新检测。" }
        }
        try Task.checkCancellation()
        return tools
    }
    public func validate(_ settings: TranscodeSettings) throws {
        guard encoders.contains(settings.encoderName) else { throw CompressorError.invalid("当前 FFmpeg 不包含 \(settings.encoderName) 编码器。") }
        if settings.audioMode == .aac && !encoders.contains("aac") { throw CompressorError.invalid("当前 FFmpeg 不包含 AAC 编码器。") }
        if settings.options.encoding.useHardwareDecoding && !hwaccels.contains("videotoolbox") {
            throw CompressorError.invalid("当前引擎未检测到 VideoToolbox 硬件解码能力，请关闭硬件解码或更换引擎。")
        }
        if settings.encoder == .hardware {
            // -q:v is a generic FFmpeg option. Encoder help only lists private options.
            // The running FFmpeg binary determines qscale support, including under Rosetta.
            let strategy = settings.options.encoding.hardwareStrategy
            let missing = strategy.requiredOptions.subtracting(encoderOptions[settings.encoderName] ?? [])
            if !missing.isEmpty {
                throw CompressorError.invalid("当前引擎未确认支持\(strategy.rawValue)所需参数：\(missing.sorted().joined(separator: "、"))。请重新检测／更换引擎，或选择跟随系统。")
            }
        }
    }
    public func validate(source: MediaInfo, settings: TranscodeSettings) throws {
        try validate(settings)
        _ = try Planner.resolve(source, settings)
        var required = settings.options.filters.requiredFilters
        if settings.denoise { required.insert("hqdn3d") }
        if settings.deinterlace { required.insert("bwdif") }
        let missingFilters = required.subtracting(filters).sorted()
        guard missingFilters.isEmpty else {
            throw CompressorError.invalid("当前引擎缺少滤镜 \(missingFilters.joined(separator: "、"))，请关闭相应选项或切换引擎。")
        }
        if source.isHDR && settings.options.hdrMode == .sdr {
            let missing = ["zscale", "tonemap", "sidedata"].filter { !filters.contains($0) }
            guard missing.isEmpty else { throw CompressorError.invalid("HDR → SDR 需要 \(missing.joined(separator: "、"))。当前 FFmpeg 未编译这些滤镜，请在设置中切换到包含 libzimg 的完整引擎。") }
        }
    }
}

public enum Probe {
    public static func inspect(_ url: URL, tools: EngineTools, control: EncodingControl = EncodingControl(), includeFrameMetadata: Bool = true,
                               reuseRecent: Bool = false) async throws -> MediaInfo {
        try await control.waitUntilResumed()
        let key = ProbeCache.Key(source: url.standardizedFileURL, probe: tools.ffprobe.standardizedFileURL, frameMetadata: includeFrameMetadata)
        let before = MediaFileStamp.read(url), toolStamp = MediaFileStamp.read(tools.ffprobe)
        if reuseRecent, let before, let toolStamp,
           var cached = await ProbeCache.shared.value(for: key, source: before, tool: toolStamp) {
            try await control.waitUntilResumed()
            if before == MediaFileStamp.read(url), toolStamp == MediaFileStamp.read(tools.ffprobe) {
                cached.url = url
                return cached
            }
        }
        // A forced refresh invalidates the entry even if the probe subsequently fails.
        await ProbeCache.shared.remove(key)
        let output = try await ProcessRunner.run(tools.ffprobe, ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path], control: control)
        var info = try decode(output.stdout, url: url)
        if includeFrameMetadata && (info.isHDR || info.bitDepth > 8 || info.hdrMetadata?.hasDynamicMetadata == true) {
            try await control.waitUntilResumed()
            let frames = try await ProcessRunner.run(tools.ffprobe, ["-v", "error", "-select_streams", "V:0", "-read_intervals", "%+#8",
                "-show_frames", "-show_entries", "frame=pts_time:frame_side_data", "-of", "json", url.path], control: control)
            let document = try JSONDecoder().decode(ProbeFrames.self, from: frames.stdout)
            info.hdrMetadata = metadata(document.frames.flatMap { $0.side_data_list ?? [] }, merging: info.hdrMetadata)
        }
        try await control.waitUntilResumed()
        if let before, before != MediaFileStamp.read(url) {
            throw CompressorError.invalid("读取期间源文件已变化，请等待文件写入完成后重新导入或刷新。")
        }
        if let before, let toolStamp, toolStamp == MediaFileStamp.read(tools.ffprobe) {
            await ProbeCache.shared.insert(info, for: key, source: before, tool: toolStamp)
        }
        return info
    }
    public static func decode(_ data: Data, url: URL) throws -> MediaInfo {
        let root = try JSONDecoder().decode(ProbeDocument.self, from: data)
        guard let video = root.streams.first(where: { $0.codec_type == "video" && $0.disposition?["attached_pic"] != 1 }),
              let width = video.width, let height = video.height else { throw CompressorError.invalid("文件中未找到可转码的视频流。") }
        let rotation = Int(video.side_data_list?.compactMap(\.rotation).first ?? Double(video.tags?["rotate"] ?? "0") ?? 0)
        let fps = rational(video.avg_frame_rate) > 0 ? rational(video.avg_frame_rate) : rational(video.r_frame_rate)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        var info = MediaInfo(url: url, width: width, height: height, fps: fps,
                         duration: Double(root.format?.duration ?? video.duration ?? "0") ?? 0,
                         bytes: (attrs?[.size] as? NSNumber)?.int64Value ?? Int64(root.format?.size ?? "0") ?? 0,
                         videoCodec: video.codec_name ?? "unknown",
                         audio: root.streams.filter { $0.codec_type == "audio" }.map {
                             AudioInfo(codec: $0.codec_name ?? "unknown", channels: $0.channels ?? 0,
                                       sampleRate: Int($0.sample_rate ?? "0") ?? 0, bitRate: Double($0.bit_rate ?? "0") ?? 0,
                                       language: $0.tags?["language"] ?? "und", title: $0.tags?["title"], channelLayout: $0.channel_layout, isDefault: $0.disposition?["default"] == 1)
                         }, nominalFPS: rational(video.r_frame_rate), pixelFormat: video.pix_fmt ?? "unknown",
                         videoBitRate: Double(video.bit_rate ?? "0") ?? 0, colorTransfer: video.color_transfer ?? "unknown",
                         colorPrimaries: video.color_primaries ?? "unknown", colorSpace: video.color_space ?? "unknown",
                         rotation: rotation, sar: rational(video.sample_aspect_ratio) > 0 ? rational(video.sample_aspect_ratio) : 1,
                         subtitleCount: root.streams.filter { $0.codec_type == "subtitle" }.count)
        info.attachments = root.streams.filter { $0.codec_type == "attachment" }.map {
            AttachmentInfo(filename: $0.tags?["filename"], mimeType: $0.tags?["mimetype"], codec: $0.codec_name ?? "unknown")
        }
        info.formatName = root.format?.format_name; info.videoProfile = video.profile
        info.videoLevel = video.level; info.fieldOrder = video.field_order
        info.videoDuration = video.duration.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        info.videoFrameCount = video.nb_frames.flatMap(Int.init)
        info.subtitles = root.streams.filter { $0.codec_type == "subtitle" }.map {
            var track = SubtitleInfo(codec: $0.codec_name ?? "unknown", language: $0.tags?["language"] ?? "und", title: $0.tags?["title"],
                         isDefault: $0.disposition?["default"] == 1, isForced: $0.disposition?["forced"] == 1)
            track.dispositions = $0.disposition?.filter { $0.value == 1 }.map(\.key).sorted()
            return track
        }
        info.hdrMetadata = metadata(video.side_data_list ?? [], merging: nil)
        info.colorRange = video.color_range
        info.subtitleCodecs = root.streams.filter { $0.codec_type == "subtitle" }.compactMap(\.codec_name)
        return info
    }
    private static func metadata(_ sides: [ProbeSide], merging existing: HDRMetadata?) -> HDRMetadata {
        var hdr = existing ?? HDRMetadata()
        for side in sides {
            let type = side.side_data_type ?? ""
            if type.contains("Mastering display") {
                let coords = [side.green_x, side.green_y, side.blue_x, side.blue_y, side.red_x, side.red_y, side.white_point_x, side.white_point_y]
                if coords.allSatisfy({ $0 != nil }), let maxL = side.max_luminance, let minL = side.min_luminance {
                    let c = coords.map { Int((rational($0) * 50000).rounded()) }
                    let hi = Int((rational(maxL) * 10000).rounded()), lo = Int((rational(minL) * 10000).rounded())
                    if c.allSatisfy({ (0...50000).contains($0) }), hi > 0, lo >= 0, hi >= lo {
                        hdr.masteringDisplay = "G(\(c[0]),\(c[1]))B(\(c[2]),\(c[3]))R(\(c[4]),\(c[5]))WP(\(c[6]),\(c[7]))L(\(hi),\(lo))"
                    }
                }
            }
            if type.contains("Content light") { hdr.maxCLL = side.max_content; hdr.maxFALL = side.max_average }
            if type.localizedCaseInsensitiveContains("DOVI") || type.contains("Dolby Vision") { hdr.hasDolbyVision = true; if let p = side.dv_profile { hdr.dolbyVisionProfile = p } }
            if type.contains("2094-40") || type.contains("HDR10+") { hdr.hasHDR10Plus = true }
        }
        return hdr
    }
    static func rational(_ value: String?) -> Double {
        guard let value else { return 0 }
        let bits = value.split(whereSeparator: { $0 == "/" || $0 == ":" }).compactMap { Double($0) }
        guard let n = bits.first, n.isFinite else { return 0 }
        return bits.count == 2 ? (bits[1] > 0 ? n / bits[1] : 0) : n
    }
}

private struct ProbeDocument: Decodable { var streams: [ProbeStream]; var format: ProbeFormat? }
private struct ProbeFormat: Decodable { var duration: String?; var size: String?; var format_name: String? }
private struct ProbeFrames: Decodable { var frames: [ProbeFrame] }
private struct ProbeFrame: Decodable { var side_data_list: [ProbeSide]? }
private struct ProbeSide: Decodable {
    var rotation: Double?; var side_data_type: String?; var dv_profile: Int?
    var red_x: String?; var red_y: String?; var green_x: String?; var green_y: String?
    var blue_x: String?; var blue_y: String?; var white_point_x: String?; var white_point_y: String?
    var min_luminance: String?; var max_luminance: String?; var max_content: Int?; var max_average: Int?
}
private struct ProbeStream: Decodable {
    var profile: String?; var level: Int?; var field_order: String?; var channel_layout: String?
    var codec_type: String?; var codec_name: String?; var width: Int?; var height: Int?
    var pix_fmt: String?; var avg_frame_rate: String?; var r_frame_rate: String?; var duration: String?; var nb_frames: String?
    var bit_rate: String?; var sample_rate: String?; var channels: Int?; var tags: [String: String]?
    var side_data_list: [ProbeSide]?; var sample_aspect_ratio: String?; var disposition: [String: Int]?
    var color_transfer: String?; var color_primaries: String?; var color_space: String?; var color_range: String?
}

public enum Transcoder {
    static func shouldRetrySoftwareDecode(_ message: String) -> Bool {
        let log = message.lowercased()
        let fatal = ["no space left", "permission denied", "read-only file system", "disk quota exceeded",
                     "qscale not available", "error opening encoder", "error writing trailer", "error writing header"]
        guard !fatal.contains(where: { log.contains($0) }) else { return false }
        let failures = ["no device available for decoder", "device setup failed for decoder",
                        "failed setup for format videotoolbox", "hardware accelerator failed to decode",
                        "failed to initialise videotoolbox decoder", "failed to initialize videotoolbox decoder",
                        "vtdecompressionsessioncreate failed", "vtdecompressionsessiondecodeframe failed",
                        "failed to create decompression session", "videotoolbox hwaccel initialisation returned error"]
        return failures.contains(where: { log.contains($0) })
    }

    public static func encode(source: MediaInfo, settings: TranscodeSettings, output: URL, tools: EngineTools,
                              control: EncodingControl = EncodingControl(),
                              statistics: (@Sendable (EncodingProgress) -> Void)? = nil,
                              progress: (@Sendable (Double) -> Void)? = nil) async throws -> MediaInfo {
        try tools.validate(source: source, settings: settings)
        guard FileManager.default.isReadableFile(atPath: source.url.path) else { throw CompressorError.invalid("源文件不可读取，请检查文件位置和访问权限。") }
        guard FileManager.default.isWritableFile(atPath: output.deletingLastPathComponent().path) else {
            throw CompressorError.invalid("导出目录不可写，请重新选择导出文件夹。")
        }
        let sourceStamp = MediaFileStamp.read(source.url)
        guard !FileManager.default.fileExists(atPath: output.path) else { throw CompressorError.invalid("输出文件已存在，请更换文件名。") }
        let partial = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial.\(settings.container.ext)")
        defer { try? FileManager.default.removeItem(at: partial) }
        let plan = try Planner.resolve(source, settings)
        let subtitleFolder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-subtitles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: subtitleFolder) }
        var prepared = PreparedSubtitles()
        if plan.start > 0 || plan.duration < source.duration {
            statistics?(EncodingProgress(fraction: 0, elapsed: 0, preparation: "准备字幕时间轴 · 可暂停或取消"))
            let raw = try await SubtitleTimeline.extract(source: source, settings: settings, end: plan.start + plan.duration,
                                                        folder: subtitleFolder, tools: tools, control: control)
            prepared = try await SubtitleTimeline.prepare(raw: raw, start: plan.start, duration: plan.duration,
                                                         folder: subtitleFolder.appendingPathComponent("trimmed"), tools: tools, control: control)
        }
        let preferHardwareDecoding = settings.options.encoding.useHardwareDecoding && tools.hwaccels.contains("videotoolbox")
        var usedSoftwareDecodeFallback = false
        let chunks = QualitySegment.resolveChunks(segments: settings.options.qualitySegments ?? [], planStart: plan.start, planDuration: plan.duration, baseSettings: settings)
        var priorElapsed = 0.0
        let encodedSegmentCount = chunks.count
        if chunks.count > 1 {
            let segmentsFolder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-segments-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: segmentsFolder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: segmentsFolder) }
            let totalDuration = max(0.001, chunks.reduce(0) { $0 + $1.duration })
            var completedDuration = 0.0
            var encodedFiles: [(url: URL, duration: Double)] = []
            for (index, chunk) in chunks.enumerated() {
                try await control.waitUntilResumed()
                let segURL = segmentsFolder.appendingPathComponent(String(format: "segment-%03d.%@", index, settings.container.ext))
                let baseCompleted = completedDuration
                let qualityTag = chunk.settings.usesBitrate ? "\(chunk.settings.videoKbps) kb/s" : (chunk.settings.encoder == .hardware ? "硬件质量 \(chunk.settings.vtQuality)" : "CRF \(Int(chunk.settings.crf))")
                func runSegment(hardware: Bool, elapsedBefore: Double) async throws {
                    let args = try Planner.segmentVideoArguments(source: source, settings: chunk.settings, start: chunk.start,
                                                                 duration: chunk.duration, output: segURL, useHardwareDecoding: hardware)
                    let tracker = EncodingProgressTracker(duration: chunk.duration)
                    _ = try await ProcessRunner.run(tools.ffmpeg, args, control: control, captureStdout: false, statistics: { time, frames, elapsed in
                        let stats = tracker.updateSegment(time: time, frames: frames, elapsed: elapsed,
                                                          completed: baseCompleted, total: totalDuration, priorElapsed: elapsedBefore)
                        statistics?(stats)
                        progress?(stats.fraction)
                    })
                }
                let hardware = preferHardwareDecoding && !usedSoftwareDecodeFallback
                let fraction = baseCompleted / totalDuration * 0.94
                statistics?(EncodingProgress(fraction: fraction, elapsed: priorElapsed,
                                             preparation: "分段 \(index + 1)/\(chunks.count)（\(qualityTag)）· 编码视频"))
                do {
                    try await runSegment(hardware: hardware, elapsedBefore: priorElapsed)
                } catch CompressorError.engine(let message) where hardware && !control.isCancelled && shouldRetrySoftwareDecode(message) {
                    try? FileManager.default.removeItem(at: segURL)
                    usedSoftwareDecodeFallback = true
                    priorElapsed += control.activeSeconds
                    statistics?(EncodingProgress(fraction: fraction, elapsed: priorElapsed,
                                                 preparation: "分段 \(index + 1)/\(chunks.count) · 硬件解码回退软件重试…"))
                    try await runSegment(hardware: false, elapsedBefore: priorElapsed)
                }
                priorElapsed += control.activeSeconds
                let probedSegment = try await Probe.inspect(segURL, tools: tools, control: control, includeFrameMetadata: false)
                let actualSegDuration = probedSegment.videoDuration ?? probedSegment.duration
                guard actualSegDuration.isFinite, actualSegDuration > 0 else {
                    throw CompressorError.engine(L10n.tr("分段视频时长无效，无法拼接。"))
                }
                encodedFiles.append((url: segURL, duration: actualSegDuration))
                completedDuration += chunk.duration
            }
            try await control.waitUntilResumed()
            let muxMessage = L10n.fmt("拼接 %lld 段视频并封装音轨与字幕…", chunks.count)
            let encodedElapsed = priorElapsed
            statistics?(EncodingProgress(fraction: 0.94, elapsed: encodedElapsed, preparation: muxMessage))
            let concatURL = segmentsFolder.appendingPathComponent("concat.txt")
            try Data(Planner.concatManifest(segments: encodedFiles).utf8).write(to: concatURL)
            let muxArgs = try Planner.concatMuxArguments(concatList: concatURL, source: source, settings: settings, output: partial, preparedSubtitles: prepared)
            _ = try await ProcessRunner.run(tools.ffmpeg, muxArgs, control: control, captureStdout: false, statistics: { time, _, elapsed in
                let muxFraction = 0.94 + min(1, max(0, time / totalDuration)) * 0.055
                statistics?(EncodingProgress(fraction: muxFraction, elapsed: encodedElapsed + elapsed, preparation: muxMessage))
                progress?(muxFraction)
            })
        } else {
            let effectiveSettings = chunks.first?.settings ?? settings
            let args = try Planner.arguments(source: source, settings: effectiveSettings, output: partial, preparedSubtitles: prepared, useHardwareDecoding: preferHardwareDecoding)
            try await control.waitUntilResumed()
            statistics?(EncodingProgress(fraction: 0, elapsed: 0, preparation: "启动编码器 · FPS / ETA 待计算"))
            let tracker = EncodingProgressTracker(duration: plan.duration)
            do {
                _ = try await ProcessRunner.run(tools.ffmpeg, args, control: control, captureStdout: false, statistics: { time, frames, elapsed in
                    statistics?(tracker.update(time: time, frames: frames, elapsed: elapsed))
                }) { time in progress?(min(0.995, max(0, time / plan.duration))) }
            } catch CompressorError.engine(let message) where preferHardwareDecoding && !control.isCancelled && shouldRetrySoftwareDecode(message) {
                try? FileManager.default.removeItem(at: partial)
                usedSoftwareDecodeFallback = true
                statistics?(EncodingProgress(fraction: 0, elapsed: control.activeSeconds, preparation: "硬件解码失败，自动回退软件解码重试…"))
                let fallbackArgs = try Planner.arguments(source: source, settings: effectiveSettings, output: partial, preparedSubtitles: prepared, useHardwareDecoding: false)
                priorElapsed = control.activeSeconds
                let failedElapsed = priorElapsed
                let fallbackTracker = EncodingProgressTracker(duration: plan.duration)
                _ = try await ProcessRunner.run(tools.ffmpeg, fallbackArgs, control: control, captureStdout: false, statistics: { time, frames, elapsed in
                    var stats = fallbackTracker.update(time: time, frames: frames, elapsed: elapsed)
                    stats.elapsed += failedElapsed
                    statistics?(stats)
                }) { time in progress?(min(0.995, max(0, time / plan.duration))) }
            }
        }
        statistics?(EncodingProgress(fraction: 0.995, elapsed: priorElapsed + control.activeSeconds, verifying: true))
        try await control.waitUntilResumed()
        var result = try await Probe.inspect(partial, tools: tools, control: control)
        guard result.bytes > 0, result.duration > 0 else { throw CompressorError.engine("输出校验失败。") }
        if !plan.customGeometry {
            guard result.displayWidth == plan.width, result.displayHeight == plan.height, abs(result.sar - 1) < 0.0001 else {
                throw CompressorError.engine("输出尺寸或像素宽高比与计划不符，未提交输出文件。")
            }
        }
        guard result.bitDepth == plan.bitDepth else { throw CompressorError.engine("输出位深与计划不符，未提交输出文件。") }
        if source.isHDR && settings.options.hdrMode == .preserve {
            guard result.colorTransfer == source.colorTransfer, result.colorPrimaries == source.colorPrimaries else {
                throw CompressorError.engine("HDR 色彩标记未正确写入，未提交输出文件。")
            }
            if let mastering = source.hdrMetadata?.masteringDisplay {
                guard let actual = result.hdrMetadata?.masteringDisplay, HDRMetadata.equivalentDisplay(mastering, actual) else {
                    throw CompressorError.engine("HDR 主显示器元数据未保留，未提交输出文件。")
                }
            }
            if let cll = source.hdrMetadata?.maxCLL, result.hdrMetadata?.maxCLL != cll {
                throw CompressorError.engine("HDR 内容峰值亮度元数据未保留，未提交输出文件。")
            }
            if let fall = source.hdrMetadata?.maxFALL, result.hdrMetadata?.maxFALL != fall {
                throw CompressorError.engine("HDR 帧平均峰值亮度元数据未保留，未提交输出文件。")
            }
        }
        if source.isHDR && settings.options.hdrMode == .sdr && result.isHDR { throw CompressorError.engine("SDR 输出仍带 HDR 标记，未提交输出文件。") }
        var packetSummary: VideoPacketSummary?
        if encodedSegmentCount > 1 {
            let packetProbe = try await ProcessRunner.run(tools.ffprobe, [
                "-v", "error", "-select_streams", "V:0",
                "-show_packets", "-show_entries", "packet=pts_time,dts_time,duration_time",
                "-of", "compact", partial.path
            ], control: control)
            packetSummary = try await OutputVerification.summarizeVideoPackets(packetProbe.stdout, control: control)
        }
        var verificationNotes = try OutputVerification.videoIntegrity(
            source: source, plan: plan, output: result, packetSummary: packetSummary, segmented: encodedSegmentCount > 1
        )
        verificationNotes += try OutputVerification.tracks(source: source, settings: settings, output: result, prepared: prepared)
        if encodedSegmentCount > 1 {
            verificationNotes.append(L10n.fmt("已拼接 %lld 段视频，所选音轨和字幕统一封装。", encodedSegmentCount))
        }
        if usedSoftwareDecodeFallback {
            result.usedSoftwareDecodeFallback = true
            verificationNotes.append(L10n.tr("硬件解码未能处理此素材，已自动回退软件解码完成转码。"))
        }
        result.verificationNotes = verificationNotes
        try await control.waitUntilResumed()
        if let sourceStamp, sourceStamp != MediaFileStamp.read(source.url) {
            throw CompressorError.engine("编码期间源文件已变化或被移走，未提交输出；请重新读取媒体信息后重试。")
        }
        let committed = try commitPartial(partial, to: output, source: source.url, container: settings.container)
        if committed.renamed {
            var notes = result.verificationNotes ?? []
            notes.append("编码期间原目标文件名被占用，已自动改存为 \(committed.url.lastPathComponent) 以保留成片。")
            result.verificationNotes = notes
        }
        result.url = committed.url; progress?(1)
        return result
    }

    /// Avoids losing a completed encode if the target filename becomes occupied while encoding.
    static func commitPartial(_ partial: URL, to requested: URL, source: URL, container: Container) throws -> (url: URL, renamed: Bool) {
        let fm = FileManager.default
        let folder = requested.deletingLastPathComponent()
        let sourceStandard = source.resolvingSymlinksInPath().standardizedFileURL
        var target = requested
        for attempt in 0..<8 {
            do {
                try fm.moveItem(at: partial, to: target)
                return (target, attempt > 0)
            } catch let error as NSError where (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST)) {
                target = ExportNaming.availableURL(source: requested, folder: folder, container: container, compressedSuffix: false)
                if target.resolvingSymlinksInPath().standardizedFileURL == sourceStandard {
                    target = ExportNaming.availableURL(source: target, folder: folder, container: container, compressedSuffix: false)
                }
            }
        }
        throw CompressorError.engine("目标文件名持续被占用，无法提交输出文件，请更换导出目录后重试。")
    }

    public static func estimate(source: MediaInfo, settings: TranscodeSettings, tools: EngineTools,
                                sampling: EstimateSampling = .quick, control: EncodingControl = EncodingControl(),
                                previewDirectory: URL? = nil,
                                progress: (@Sendable (PreparationProgress) -> Void)? = nil) async throws -> SizeEstimate {
        try tools.validate(source: source, settings: settings)
        let sourceStamp = MediaFileStamp.read(source.url)
        let plan = try Planner.resolve(source, settings)
        let folder = (previewDirectory ?? FileManager.default.temporaryDirectory).appendingPathComponent("compressor-samples-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var retained = false
        defer { if !retained { try? FileManager.default.removeItem(at: folder) } }
        let windows = sampling.trialWindows(plan: plan, settings: settings)
        guard let lastSampleEnd = windows.map({ $0.start + $0.duration }).max() else {
            throw CompressorError.invalid(L10n.tr("剪辑范围过短，无法试编码。"))
        }
        let count = windows.count
        let sampleSeconds = windows.reduce(0.0) { $0 + $1.duration }
        var rates: [Double] = []
        var previews: [ComparisonAsset] = []
        var previewBytes: Int64 = 0
        // Reuse one subtitle demux pass across all trial windows.
        progress?(.init(fraction: 0, message: "准备字幕时间轴 · 可暂停或取消"))
        let rawSubtitles = try await SubtitleTimeline.extract(source: source, settings: settings, end: lastSampleEnd,
                                                              folder: folder.appendingPathComponent("subtitles"), tools: tools, control: control)
        var preferHWDecode = settings.options.encoding.useHardwareDecoding && tools.hwaccels.contains("videotoolbox")
        for (i, window) in windows.enumerated() {
            try await control.waitUntilResumed()
            let base = Double(i) / Double(count)
            progress?(.init(fraction: base, message: "片段 \(i + 1)/\(count) · 准备编码"))
            let start = window.start, length = window.duration
            let output = folder.appendingPathComponent("sample-\(i).\(settings.container.ext)")
            let prepared = try await SubtitleTimeline.prepare(raw: rawSubtitles, start: start, duration: length,
                                                              folder: folder.appendingPathComponent("subtitles/window-\(i)"), tools: tools, control: control)
            let args = try Planner.arguments(source: source, settings: window.settings, output: output, sampleStart: start, sampleDuration: length,
                                            preparedSubtitles: prepared, useHardwareDecoding: preferHWDecode)
            let tracker = EncodingProgressTracker(duration: length)
            do {
                _ = try await ProcessRunner.run(tools.ffmpeg, args, control: control, captureStdout: false, statistics: { time, frames, elapsed in
                    let stats = tracker.update(time: time, frames: frames, elapsed: elapsed)
                    let speed = stats.fps.map { String(format: " · %.1f fps", $0) } ?? " · 启动编码器 / 解码定位"
                    progress?(.init(fraction: base + stats.fraction * 0.9 / Double(count), message: "片段 \(i + 1)/\(count)\(speed)"))
                })
            } catch CompressorError.engine(let message) where preferHWDecode && !control.isCancelled && shouldRetrySoftwareDecode(message) {
                preferHWDecode = false
                try? FileManager.default.removeItem(at: output)
                progress?(.init(fraction: base, message: "片段 \(i + 1)/\(count) · 硬件解码回退软件重试"))
                let fallbackArgs = try Planner.arguments(source: source, settings: window.settings, output: output, sampleStart: start, sampleDuration: length,
                                                        preparedSubtitles: prepared, useHardwareDecoding: false)
                let fallbackTracker = EncodingProgressTracker(duration: length)
                _ = try await ProcessRunner.run(tools.ffmpeg, fallbackArgs, control: control, captureStdout: false, statistics: { time, frames, elapsed in
                    let stats = fallbackTracker.update(time: time, frames: frames, elapsed: elapsed)
                    let speed = stats.fps.map { String(format: " · %.1f fps", $0) } ?? " · 启动编码器 / 解码定位"
                    progress?(.init(fraction: base + stats.fraction * 0.9 / Double(count), message: "片段 \(i + 1)/\(count)\(speed)"))
                })
            }
            progress?(.init(fraction: base + 0.9 / Double(count), message: "片段 \(i + 1)/\(count) · 读取大小"))
            // Size estimation needs duration/bytes, not another HDR frame decode per sample.
            var sample = try await Probe.inspect(output, tools: tools, control: control, includeFrameMetadata: false)
            sample.verificationNotes = try OutputVerification.tracks(source: source, settings: window.settings, output: sample, prepared: prepared)
            guard sample.duration > 0 else { throw CompressorError.engine("试编码片段没有有效时长。") }
            rates.append(Double(sample.bytes) / sample.duration)
            previewBytes += sample.bytes
            previews.append(ComparisonAsset(source: source, output: sample, sourceStart: start, settings: window.settings))
        }
        // Retained previews need only media; do not retain extracted subtitle scratch files.
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("subtitles"))
        try await control.waitUntilResumed()
        if let sourceStamp, sourceStamp != MediaFileStamp.read(source.url) {
            throw CompressorError.engine("试编码期间源文件已变化，已丢弃本次估算；请重新读取媒体信息后重试。")
        }
        let mean = rates.reduce(0, +) / Double(rates.count)
        let low = sampling == .quick ? 0.55 : 0.8
        let high = sampling == .quick ? 1.65 : 1.25
        let lower = min(rates.min() ?? mean, mean * low) * plan.duration
        let upper = max(rates.max() ?? mean, mean * high) * plan.duration
        guard lower.isFinite, upper.isFinite, lower >= 0, upper < Double(Int64.max) else {
            throw CompressorError.engine(L10n.tr("无法估算输出大小，请检查源文件时长和码率。"))
        }
        progress?(.init(fraction: 1, message: "估算完成"))
        // Keep at most one caller-owned sample set; oversized sets remain estimates only.
        retained = previewDirectory != nil && previewBytes <= 256 * 1024 * 1024
        let caveat = settings.options.qualitySegments?.isEmpty == false
            ? L10n.tr("按采样位置的分段质量外推，未采样区间可能影响结果。")
            : (count == 1 ? L10n.tr("单片段误差较大。") : L10n.tr("场景差异、关键帧和容器开销仍会影响结果。"))
        return SizeEstimate(lower: Int64(lower), upper: Int64(upper), sampleSeconds: sampleSeconds,
                            method: L10n.fmt("%@ · %lld 段共 %.1f 秒。%@", L10n.tr(sampling.rawValue), count, sampleSeconds, caveat),
                            previews: retained ? previews : [])
    }
}
