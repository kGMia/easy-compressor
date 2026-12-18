import Foundation

public struct BenchmarkCase: Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var settings: TranscodeSettings

    public init(id: String, label: String, settings: TranscodeSettings) {
        self.id = id
        self.label = label
        self.settings = settings
    }

    /// Standard comparison matrix for Apple Silicon (e.g. M5 Pro): compares software vs hardware decode,
    /// VideoToolbox strategies, and software encoders using the same FFmpeg binary.
    public static func m5ProMatrix(
        base: TranscodeSettings = TranscodeSettings(),
        vtQuality: Int = 65,
        hevcCRF: Double = 24,
        h264CRF: Double = 21
    ) -> [BenchmarkCase] {
        func make(
            _ id: String, _ label: String,
            codec: VideoCodec, encoder: EncoderMode,
            hwDecode: Bool, strategy: HardwareEncodingStrategy = .automatic,
            crf: Double? = nil, vtQ: Int? = nil
        ) -> BenchmarkCase {
            var s = base
            s.codec = codec
            s.encoder = encoder
            s.qualityMode = .constant
            s.preset = "medium"
            s.options.tune = .none
            s.options.encoding.speedOverride = -1
            s.options.encoding.bFrames = -1
            s.options.encoding.referenceFrames = 0
            s.options.encoding.useHardwareDecoding = hwDecode
            s.options.encoding.hardwareStrategy = strategy
            s.options.qualitySegments = nil
            if let crf { s.crf = crf }
            if let vtQ { s.vtQuality = vtQ }
            let quality = vtQ.map { "Q \($0)" } ?? "CRF \(Display.fps(s.crf))"
            return BenchmarkCase(id: id, label: "\(label) · \(quality)", settings: s)
        }
        return [
            make("hevc-vt-auto-swdec", "HEVC VideoToolbox (跟随系统) · 软解", codec: .hevc, encoder: .hardware, hwDecode: false, strategy: .automatic, vtQ: vtQuality),
            make("hevc-vt-auto-hwdec", "HEVC VideoToolbox (跟随系统) · 硬解", codec: .hevc, encoder: .hardware, hwDecode: true, strategy: .automatic, vtQ: vtQuality),
            make("hevc-vt-quality-hwdec", "HEVC VideoToolbox (画质优先) · 硬解", codec: .hevc, encoder: .hardware, hwDecode: true, strategy: .quality, vtQ: vtQuality),
            make("hevc-vt-speed-hwdec", "HEVC VideoToolbox (速度优先) · 硬解", codec: .hevc, encoder: .hardware, hwDecode: true, strategy: .speed, vtQ: vtQuality),
            make("hevc-vt-efficiency-hwdec", "HEVC VideoToolbox (节能优先) · 硬解", codec: .hevc, encoder: .hardware, hwDecode: true, strategy: .efficient, vtQ: vtQuality),
            make("hevc-sw-medium", "HEVC 软件 (libx265 medium)", codec: .hevc, encoder: .software, hwDecode: false, crf: hevcCRF),
            make("h264-vt-auto-hwdec", "H.264 VideoToolbox (跟随系统) · 硬解", codec: .h264, encoder: .hardware, hwDecode: true, strategy: .automatic, vtQ: vtQuality),
            make("h264-sw-medium", "H.264 软件 (libx264 medium)", codec: .h264, encoder: .software, hwDecode: false, crf: h264CRF)
        ]
    }
}

public struct BenchmarkResult: Sendable, Equatable {
    public var caseID: String
    public var label: String
    public var elapsedSeconds: Double
    public var realtimeMultiplier: Double
    public var outputBytes: Int64
    public var sizeRatio: Double
    public var videoBitRateKbps: Double
    public var fellBackToSoftwareDecode: Bool
    public var ssimAll: Double?
    public var psnrAverage: Double?
    public var error: String?

    public init(
        caseID: String, label: String, elapsedSeconds: Double, realtimeMultiplier: Double,
        outputBytes: Int64, sizeRatio: Double, videoBitRateKbps: Double,
        fellBackToSoftwareDecode: Bool, ssimAll: Double? = nil, psnrAverage: Double? = nil,
        error: String? = nil
    ) {
        self.caseID = caseID
        self.label = label
        self.elapsedSeconds = elapsedSeconds
        self.realtimeMultiplier = realtimeMultiplier
        self.outputBytes = outputBytes
        self.sizeRatio = sizeRatio
        self.videoBitRateKbps = videoBitRateKbps
        self.fellBackToSoftwareDecode = fellBackToSoftwareDecode
        self.ssimAll = ssimAll
        self.psnrAverage = psnrAverage
        self.error = error
    }
}

public struct BenchmarkReport: Sendable, Equatable {
    public var sourceName: String
    public var sourceSummary: String
    public var ffmpegPath: String
    public var ffmpegVersion: String?
    public var results: [BenchmarkResult]

    public init(sourceName: String, sourceSummary: String, ffmpegPath: String, ffmpegVersion: String? = nil, results: [BenchmarkResult]) {
        self.sourceName = sourceName
        self.sourceSummary = sourceSummary
        self.ffmpegPath = ffmpegPath
        self.ffmpegVersion = ffmpegVersion
        self.results = results
    }

    public func markdownSummary() -> String {
        var lines = [
            "### 编码对照基准：\(sourceName)",
            "- 素材：\(sourceSummary)",
            "- 引擎：`\(ffmpegPath)` · \(ffmpegVersion ?? "版本未知")",
            "",
            "| 方案 | 耗时 | 速度 | 体积（占原片） | 视频码率 | SSIM | PSNR | 备注 |",
            "|---|---|---|---|---|---|---|---|"
        ]
        for r in results {
            if let error = r.error {
                let brief = error.replacingOccurrences(of: "\n", with: " ").prefix(80)
                lines.append("| \(r.label) | — | — | — | — | — | — | 失败：\(brief) |")
                continue
            }
            let elapsed = String(format: "%.2fs", r.elapsedSeconds)
            let speed = String(format: "%.2fx", r.realtimeMultiplier)
            let size = "\(Display.bytes(r.outputBytes)) (\(String(format: "%.1f%%", r.sizeRatio * 100)))"
            let kbps = r.videoBitRateKbps > 0 ? String(format: "%.0f kb/s", r.videoBitRateKbps) : "—"
            let ssim = r.ssimAll.map { String(format: "%.4f", $0) } ?? "—"
            let psnr = r.psnrAverage.map { String(format: "%.2f dB", $0) } ?? "—"
            let note = r.fellBackToSoftwareDecode ? "硬件解码回退软件" : "正常"
            lines.append("| \(r.label) | \(elapsed) | \(speed) | \(size) | \(kbps) | \(ssim) | \(psnr) | \(note) |")
        }
        return lines.joined(separator: "\n")
    }
}

public enum EncodingBenchmark {
    public static func parseSSIM(_ stderr: String) -> Double? {
        for line in stderr.split(whereSeparator: \.isNewline).reversed() {
            guard line.contains("SSIM"), let range = line.range(of: "All:") else { continue }
            let tail = line[range.upperBound...]
            let token = tail.prefix(while: { $0.isNumber || $0 == "." })
            if let value = Double(token), value.isFinite { return value }
        }
        return nil
    }

    public static func parsePSNR(_ stderr: String) -> Double? {
        for line in stderr.split(whereSeparator: \.isNewline).reversed() {
            guard line.contains("PSNR"), let range = line.range(of: "average:") else { continue }
            let tail = line[range.upperBound...]
            let token = tail.prefix(while: { $0.isNumber || $0 == "." })
            if let value = Double(token), value.isFinite { return value }
        }
        return nil
    }

    public static func measureQuality(
        reference: URL, encoded: URL, start: Double = 0, duration: Double? = nil,
        tools: EngineTools, control: EncodingControl = EncodingControl()
    ) async -> (ssim: Double?, psnr: Double?) {
        await measureQuality(reference: reference, encoded: encoded, start: start, duration: duration,
                             referenceFilters: [], tools: tools, control: control)
    }

    private static func measureQuality(
        reference: URL, encoded: URL, start: Double, duration: Double?, referenceFilters: [String],
        tools: EngineTools, control: EncodingControl
    ) async -> (ssim: Double?, psnr: Double?) {
        let hasSSIM = tools.filters.contains("ssim")
        let hasPSNR = tools.filters.contains("psnr")
        guard hasSSIM || hasPSNR else { return (nil, nil) }
        var ssimValue: Double?
        var psnrValue: Double?
        func metricArgs(filter: String) -> [String] {
            var args = ["-hide_banner", "-nostdin", "-v", "info"]
            if start > 0 { args += ["-ss", Planner.decimal(start)] }
            if let duration, duration > 0 { args += ["-t", Planner.decimal(duration)] }
            let normalize = "settb=AVTB,setpts=PTS-STARTPTS"
            let referenceChain = (referenceFilters + [normalize]).joined(separator: ",")
            let graph = "[0:V:0]\(referenceChain)[ref];[1:V:0]\(normalize)[enc];[enc][ref]\(filter)=shortest=1:repeatlast=0[metric]"
            args += ["-i", reference.path, "-i", encoded.path, "-filter_complex", graph,
                     "-map", "[metric]", "-f", "null", "-"]
            return args
        }
        if hasSSIM, let out = try? await ProcessRunner.run(tools.ffmpeg, metricArgs(filter: "ssim"), control: control, captureStdout: false) {
            ssimValue = parseSSIM(out.stderr)
        }
        if hasPSNR, !Task.isCancelled, !control.isCancelled,
           let out = try? await ProcessRunner.run(tools.ffmpeg, metricArgs(filter: "psnr"), control: control, captureStdout: false) {
            psnrValue = parsePSNR(out.stderr)
        }
        return (ssimValue, psnrValue)
    }

    public static func run(
        source: MediaInfo,
        cases: [BenchmarkCase],
        tools: EngineTools,
        measureQuality: Bool = true,
        control: EncodingControl = EncodingControl()
    ) async throws -> BenchmarkReport {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var results: [BenchmarkResult] = []
        results.reserveCapacity(cases.count)
        try await control.waitUntilResumed()
        let engineStamp = MediaFileStamp.read(tools.ffmpeg)
        let sourceStamp = MediaFileStamp.read(source.url)
        let version = try await ProcessRunner.run(tools.ffmpeg, ["-version"], control: control)
        let versionLine = String(decoding: version.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init)
        for item in cases {
            try await control.waitUntilResumed()
            // Case identifiers are caller-provided labels, never filesystem paths.
            let output = folder.appendingPathComponent("\(UUID().uuidString).\(item.settings.container.ext)")
            defer { try? FileManager.default.removeItem(at: output) }
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let plan = try Planner.resolve(source, item.settings)
                let encoded = try await Transcoder.encode(source: source, settings: item.settings, output: output, tools: tools, control: control)
                let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - started)
                let baselineBytes = max(1.0, Double(source.bytes) * plan.duration / max(0.001, source.duration))
                let ratio = Double(encoded.bytes) / baselineBytes
                let fellBack = encoded.usedSoftwareDecodeFallback == true
                var quality: (ssim: Double?, psnr: Double?) = (nil, nil)
                if measureQuality && !plan.customGeometry {
                    try await control.waitUntilResumed()
                    quality = await Self.measureQuality(reference: source.url, encoded: encoded.url,
                                                        start: plan.start, duration: plan.duration, referenceFilters: plan.filters,
                                                        tools: tools, control: control)
                }
                try await control.waitUntilResumed()
                results.append(BenchmarkResult(
                    caseID: item.id,
                    label: item.label,
                    elapsedSeconds: elapsed,
                    realtimeMultiplier: plan.duration / elapsed,
                    outputBytes: encoded.bytes,
                    sizeRatio: ratio,
                    videoBitRateKbps: encoded.videoBitRate / 1000.0,
                    fellBackToSoftwareDecode: fellBack,
                    ssimAll: quality.ssim,
                    psnrAverage: quality.psnr
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - started)
                results.append(BenchmarkResult(
                    caseID: item.id,
                    label: item.label,
                    elapsedSeconds: elapsed,
                    realtimeMultiplier: 0,
                    outputBytes: 0,
                    sizeRatio: 0,
                    videoBitRateKbps: 0,
                    fellBackToSoftwareDecode: false,
                    error: error.localizedDescription
                ))
            }
            try await control.waitUntilResumed()
            guard engineStamp == MediaFileStamp.read(tools.ffmpeg), sourceStamp == MediaFileStamp.read(source.url) else {
                throw CompressorError.engine("基准测试期间源文件或 FFmpeg 已变化，请重新测量。")
            }
        }
        let summary = "\(source.displayWidth)×\(source.displayHeight) · \(Display.fps(source.fps)) fps · \(Display.seconds(source.duration)) · \(source.videoCodec.uppercased()) · \(Display.bytes(source.bytes))"
        return BenchmarkReport(sourceName: source.url.lastPathComponent, sourceSummary: summary,
                               ffmpegPath: tools.ffmpeg.path, ffmpegVersion: versionLine, results: results)
    }
}
