import Accelerate
import Foundation

public struct AnalysisQualityEvidence: Sendable, Equatable {
    public var independentWindows: Bool
    public var nativeSpatialSampling: Bool
    public var totalWindows: Int
    public var usableWindows: Int
    public var detailedWindows: Int
    public var movingWindows: Int

    public init(independentWindows: Bool, nativeSpatialSampling: Bool, totalWindows: Int = 3,
                usableWindows: Int, detailedWindows: Int, movingWindows: Int) {
        self.independentWindows = independentWindows
        self.nativeSpatialSampling = nativeSpatialSampling
        self.totalWindows = totalWindows
        self.usableWindows = usableWindows
        self.detailedWindows = detailedWindows
        self.movingWindows = movingWindows
    }
}

public struct AnalysisSamplingProfile: Sendable, Equatable {
    public var windowCount: Int
    public var spatialFramesPerWindow: Int
    public var decoderThreads: Int
    public var label: String

    public static func forDevice(
        processorCount: Int = ProcessInfo.processInfo.activeProcessorCount,
        physicalMemoryGB: Int = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824),
        duration: Double
    ) -> AnalysisSamplingProfile {
        let targetWindows: Int
        let spatialFrames: Int
        let threads: Int
        let label: String
        if processorCount >= 14 && physicalMemoryGB >= 32 {
            targetWindows = 7; spatialFrames = 2; threads = 4; label = "高性能深度采样"
        } else if processorCount >= 10 && physicalMemoryGB >= 16 {
            targetWindows = 5; spatialFrames = 2; threads = 3; label = "增强多窗口采样"
        } else {
            targetWindows = 3; spatialFrames = 1; threads = 2; label = "标准采样"
        }
        let maxIndependent: Int
        if duration >= 24 { maxIndependent = targetWindows }
        else if duration >= 14 { maxIndependent = min(targetWindows, 5) }
        else { maxIndependent = 3 }
        return AnalysisSamplingProfile(
            windowCount: max(3, maxIndependent),
            spatialFramesPerWindow: duration >= 4 ? spatialFrames : 1,
            decoderThreads: threads,
            label: label
        )
    }
}

public struct ContentAnalysis: Sendable, Equatable {
    public var duplicateFraction: Double
    public var spatialResidual: Double
    public var sampledFrames: Int
    public var suggestedFPS: Double?
    public var suggestsHalfSize: Bool
    public var findings: [String]
    public var analyzedSource: MediaInfo? = nil
    public var qualityEvidence: AnalysisQualityEvidence? = nil
}

public enum ContentAnalyzer {
    struct TemporalEvidence {
        var sampledPairs: Int
        var duplicateFraction: Double
        var movingFraction: Double
        var alternatingFraction: Double
        var cutFraction: Double
        var supportsHalfFPS: Bool
    }
    // Count the temporal pattern, not just how many low-difference pairs exist.
    // Long still holds and fades cannot establish an alternating repeat cadence.
    static func temporalEvidence(_ differences: [Double]) -> TemporalEvidence {
        let count = Double(max(1, differences.count))
        let duplicate = Double(differences.filter { $0 < 0.45 }.count) / count
        let moving = Double(differences.filter { $0 >= 0.9 && $0 < 18 }.count) / count
        let cuts = Double(differences.filter { $0 >= 18 }.count) / count
        var changes = 0, eligible = 0
        for i in 1..<max(1, differences.count) {
            guard differences[i] < 18, differences[i - 1] < 18 else { continue }
            eligible += 1
            if (differences[i] < 0.45) != (differences[i - 1] < 0.45) { changes += 1 }
        }
        let alternating = Double(changes) / Double(max(1, eligible))
        return TemporalEvidence(sampledPairs: differences.count, duplicateFraction: duplicate, movingFraction: moving, alternatingFraction: alternating, cutFraction: cuts,
                                supportsHalfFPS: differences.count >= 12 && (0.4...0.6).contains(duplicate) && moving >= 0.3 && alternating >= 0.85 && cuts < 0.1)
    }

    static func frameDifferences(from data: Data, frameBytes: Int) -> [Double] {
        guard frameBytes > 0 else { return [] }
        let count = data.count / frameBytes
        guard count > 1 else { return [] }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let n = vDSP_Length(frameBytes)
            var previous = [Float](repeating: 0, count: frameBytes)
            var current = [Float](repeating: 0, count: frameBytes)
            var diff = [Float](repeating: 0, count: frameBytes)
            var absDiff = [Float](repeating: 0, count: frameBytes)
            var differences: [Double] = []
            differences.reserveCapacity(count - 1)
            vDSP_vfltu8(base, 1, &previous, 1, n)
            for frame in 1..<count {
                vDSP_vfltu8(base.advanced(by: frame * frameBytes), 1, &current, 1, n)
                vDSP_vsub(previous, 1, current, 1, &diff, 1, n)
                vDSP_vabs(diff, 1, &absDiff, 1, n)
                var mean: Float = 0
                vDSP_meanv(absDiff, 1, &mean, n)
                differences.append(Double(mean))
                swap(&previous, &current)
            }
            return differences
        }
    }

    static func spatialMeasurement(data: Data, width w: Int, height h: Int, phase: Int, step: Int) throws -> (residual: Double, contrast: Double) {
        guard w >= 2, h >= 2, step >= 1, phase >= 0, phase < w - 1, phase < h - 1, data.count >= w * h else { return (0, 0) }
        return try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return (0, 0) }
            let colCount = (w - 1 - phase + step - 1) / step
            guard colCount > 0 else { return (0, 0) }
            let n = vDSP_Length(colCount)
            let vStride = vDSP_Stride(step)
            var a = [Float](repeating: 0, count: colCount)
            var b = [Float](repeating: 0, count: colCount)
            var c = [Float](repeating: 0, count: colCount)
            var d = [Float](repeating: 0, count: colCount)
            var sumAB = [Float](repeating: 0, count: colCount)
            var sumCD = [Float](repeating: 0, count: colCount)
            var sum = [Float](repeating: 0, count: colCount)
            var negSum = [Float](repeating: 0, count: colCount)
            var scratch = [Float](repeating: 0, count: colCount)
            var absScratch = [Float](repeating: 0, count: colCount)
            var histogram = [Int](repeating: 0, count: 256)
            var total = 0.0, samples = 0
            var four: Float = 4
            for y in stride(from: phase, to: h - 1, by: step) {
                try Task.checkCancellation()
                let rowOffset = y * w
                let nextRowOffset = (y + 1) * w
                var x = phase
                for _ in 0..<colCount {
                    histogram[Int(base[rowOffset + x])] += 1
                    x += step
                }
                vDSP_vfltu8(base.advanced(by: rowOffset + phase), vStride, &a, 1, n)
                vDSP_vfltu8(base.advanced(by: rowOffset + phase + 1), vStride, &b, 1, n)
                vDSP_vfltu8(base.advanced(by: nextRowOffset + phase), vStride, &c, 1, n)
                vDSP_vfltu8(base.advanced(by: nextRowOffset + phase + 1), vStride, &d, 1, n)
                vDSP_vadd(a, 1, b, 1, &sumAB, 1, n)
                vDSP_vadd(c, 1, d, 1, &sumCD, 1, n)
                vDSP_vadd(sumAB, 1, sumCD, 1, &sum, 1, n)
                vDSP_vneg(sum, 1, &negSum, 1, n)
                var partial: Float = 0
                vDSP_vsma(a, 1, &four, negSum, 1, &scratch, 1, n); vDSP_vabs(scratch, 1, &absScratch, 1, n); vDSP_sve(absScratch, 1, &partial, n); total += Double(partial)
                vDSP_vsma(b, 1, &four, negSum, 1, &scratch, 1, n); vDSP_vabs(scratch, 1, &absScratch, 1, n); vDSP_sve(absScratch, 1, &partial, n); total += Double(partial)
                vDSP_vsma(c, 1, &four, negSum, 1, &scratch, 1, n); vDSP_vabs(scratch, 1, &absScratch, 1, n); vDSP_sve(absScratch, 1, &partial, n); total += Double(partial)
                vDSP_vsma(d, 1, &four, negSum, 1, &scratch, 1, n); vDSP_vabs(scratch, 1, &absScratch, 1, n); vDSP_sve(absScratch, 1, &partial, n); total += Double(partial)
                samples += colCount
            }
            func percentile(_ fraction: Double) -> Int {
                let target = max(1, Int(Double(samples) * fraction))
                var accumulated = 0
                for value in 0..<256 { accumulated += histogram[value]; if accumulated >= target { return value } }
                return 0
            }
            return (total / Double(max(1, samples) * 16), Double(percentile(0.9) - percentile(0.1)))
        }
    }

    public static func analyze(_ source: MediaInfo, tools: EngineTools,
                               control: EncodingControl = EncodingControl(),
                               progress: (@Sendable (PreparationProgress) -> Void)? = nil) async throws -> ContentAnalysis {
        try await BackgroundWork.run { try await analyzeInBackground(source, tools: tools, control: control, progress: progress) }
    }

    private static func analyzeInBackground(_ source: MediaInfo, tools: EngineTools, control: EncodingControl,
                                           progress: (@Sendable (PreparationProgress) -> Void)?) async throws -> ContentAnalysis {
        guard source.duration.isFinite, source.duration > 0, source.fps.isFinite, source.fps > 0,
              source.displayWidth >= 4, source.displayHeight >= 4 else { throw CompressorError.invalid("无有效尺寸、时长或帧率，无法采样。") }
        let sourceStamp = MediaFileStamp.read(source.url)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-analysis-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = AnalysisSamplingProfile.forDevice(duration: source.duration)
        let windowCount = profile.windowCount
        let spatialFrames = profile.spatialFramesPerWindow
        let threadText = String(profile.decoderThreads)
        var evidence: [TemporalEvidence] = [], residuals: [Double] = [], contrasts: [Double] = [], frames = 0
        var windowFindings: [String] = []
        let factor = min(1, 1920 / Double(max(source.displayWidth, source.displayHeight)))
        let w = max(4, Int(Double(source.displayWidth) * factor) / 2 * 2)
        let h = max(4, Int(Double(source.displayHeight) * factor) / 2 * 2)
        let spatialFilter = spatialFrames > 1
            ? "fps=1.3333,scale=\(w):\(h):flags=lanczos,format=gray"
            : "scale=\(w):\(h):flags=lanczos,format=gray"
        for i in 0..<windowCount {
            try await control.waitUntilResumed()
            let start = max(0, source.duration - 1.5) * Double(i + 1) / Double(windowCount + 1)
            let raw = folder.appendingPathComponent("temporal-\(i).raw")
            let spatial = folder.appendingPathComponent("spatial-\(i).raw")
            let base = Double(i) / Double(windowCount)
            progress?(.init(fraction: base, message: "采样 \(i + 1)/\(windowCount) · 解码定位"))
            // One input decode supplies both outputs. Do not seek/decode the same window twice.
            _ = try await ProcessRunner.run(tools.ffmpeg, ["-v", "error", "-nostdin", "-n", "-progress", "pipe:1", "-stats_period", "0.25", "-nostats", "-threads", threadText, "-filter_threads", threadText,
                "-ss", Planner.decimal(start), "-i", source.url.path,
                "-map", "0:V:0", "-t", "1.5", "-vf", "scale=160:90:flags=area,format=gray",
                "-frames:v", "180", "-threads:v", "1", "-fps_mode", "passthrough", "-f", "rawvideo", raw.path,
                "-map", "0:V:0", "-t", "1.5", "-frames:v", String(spatialFrames), "-vf", spatialFilter,
                "-threads:v", "1", "-fps_mode", "passthrough", "-f", "rawvideo", spatial.path], control: control, captureStdout: false, progress: { time in
                    progress?(.init(fraction: base + min(1, time / 1.5) * 0.7 / Double(windowCount), message: "采样 \(i + 1)/\(windowCount) · 解码中"))
                })
            try await control.waitUntilResumed()
            progress?(.init(fraction: base + 0.7 / Double(windowCount), message: "采样 \(i + 1)/\(windowCount) · 比较帧与细节"))
            let data = try Data(contentsOf: raw), frameBytes = 160 * 90, count = data.count / frameBytes
            frames += count
            let differences = frameDifferences(from: data, frameBytes: frameBytes)
            if !differences.isEmpty {
                let temporal = temporalEvidence(differences)
                evidence.append(temporal)
                windowFindings.append(String(format: "窗口 %d · %.2f s · %d 帧：重复 %.0f%%，运动帧对 %.0f%%，交替节奏 %.0f%%，大变化 %.0f%%。", i + 1, start, count,
                                             temporal.duplicateFraction * 100, temporal.movingFraction * 100, temporal.alternatingFraction * 100, temporal.cutFraction * 100))
            }
            try await control.waitUntilResumed()
            let spatialData = try Data(contentsOf: spatial)
            let spatialFrameBytes = w * h
            let decodedSpatialFrames = spatialFrameBytes > 0 ? min(spatialFrames, spatialData.count / spatialFrameBytes) : 0
            if decodedSpatialFrames > 0 {
                let step = max(2, Int(ceil(sqrt(Double(spatialFrameBytes) / 65536) / 2)) * 2)
                var windowResidualSum = 0.0, windowContrastSum = 0.0
                for f in 0..<decodedSpatialFrames {
                    let slice = spatialData.subdata(in: (f * spatialFrameBytes)..<((f + 1) * spatialFrameBytes))
                    let phase = ((i + f) % max(1, step / 2)) * 2
                    let measurement = try spatialMeasurement(data: slice, width: w, height: h, phase: phase, step: step)
                    windowResidualSum += measurement.residual
                    windowContrastSum += measurement.contrast
                }
                let avgResidual = windowResidualSum / Double(decodedSpatialFrames)
                let avgContrast = windowContrastSum / Double(decodedSpatialFrames)
                residuals.append(avgResidual); contrasts.append(avgContrast)
                windowFindings.append(String(format: "窗口 %d 空间采样（%d 帧）：残差 %.2f / 255，亮度 P90−P10 %.0f / 255。", i + 1, decodedSpatialFrames, avgResidual, avgContrast))
            }
        }
        try await control.waitUntilResumed()
        let duplicates = evidence.map(\.duplicateFraction).reduce(0,+) / Double(max(1, evidence.count))
        let residual = residuals.reduce(0,+) / Double(max(1, residuals.count))
        let nominalConsistent = abs(source.nominalFPS - source.fps) <= max(0.1, source.fps * 0.02)
        let independentWindows = source.duration >= 8
        let cadenceEvidence = independentWindows && nominalConsistent && source.fps >= 24 && evidence.count == windowCount && evidence.allSatisfy(\.supportsHalfFPS)
        // A downscaled, dark, flat, or HDR gray sample cannot establish removable source detail.
        let halfSize = independentWindows && !source.isHDR && factor == 1 && residuals.count == windowCount
            && contrasts.allSatisfy({ $0 >= 24 }) && residuals.allSatisfy({ $0 < 1.4 })
            && max(source.displayWidth, source.displayHeight) >= 1920
        var findings = ["\(profile.label)：采样 \(frames) 帧，\(windowCount) 个窗口，空间每窗最多 \(spatialFrames) 帧；近似重复帧平均占比 \(Int(duplicates * 100))%。阈值为启发式，不是置信概率。",
                        String(format: "空间残差均值 %.2f / 255；采样尺寸 %d × %d，网格采样。", residual, w, h)]
        findings += windowFindings
        if cadenceEvidence { findings.append("全部 \(windowCount) 个窗口均有运动及稳定的重复/变化交替节奏，可试验半帧率；动画、录屏停顿仍可能误判，请先对比运动片段。") }
        if halfSize { findings.append("全部 \(windowCount) 个有足够亮度变化的采样窗口均为低空间残差，可试验半尺寸；不代表已确认原始分辨率较低。") }
        if !independentWindows { findings.append("素材过短，采样窗口可能重叠，不给出降采样建议。") }
        if !nominalConsistent { findings.append("平均与标称帧率不一致，不根据帧数比例推荐半帧率；需检查原始时间戳。") }
        if factor < 1 { findings.append("空间采样已缩小，不能据此判断原始细节是否冗余，因此不推荐半尺寸。") }
        if source.isHDR { findings.append("HDR 灰度采样不等于线性光或 SDR 画质评估，因此不推荐半尺寸。") }
        if contrasts.contains(where: { $0 < 24 }) { findings.append("存在低对比度/平坦采样，低残差可能来自暗场、背景或景深，因此不推荐半尺寸。") }
        if duplicates > 0.85 { findings.append("采样以静态或微小变化为主，不能推断实际帧率。") }
        if !cadenceEvidence && !halfSize { findings.append("没有足够一致的降采样证据，建议保留尺寸和帧率。") }
        let quality = AnalysisQualityEvidence(
            independentWindows: independentWindows && evidence.count == windowCount && evidence.allSatisfy { $0.sampledPairs >= 12 },
            nativeSpatialSampling: factor == 1,
            totalWindows: windowCount,
            usableWindows: contrasts.filter { $0 >= 24 }.count,
            detailedWindows: zip(residuals, contrasts).filter { $0.0 >= 3.5 && $0.1 >= 24 }.count,
            movingWindows: evidence.filter { $0.movingFraction >= 0.5 && $0.cutFraction < 0.1 }.count
        )
        findings.append("质量建议复用已有采样：多数有效窗口残差 ≥ 3.5 且对比度 ≥ 24 时保守一档，多数窗口运动帧对 ≥ 50% 且大变化 < 10% 时再保守一档。HDR、短片、滤镜或剪切后的画面回退基础建议；这些阈值尚需真实素材校准，不是画质评分。")
        try await control.waitUntilResumed()
        if let sourceStamp, MediaFileStamp.read(source.url) != sourceStamp {
            throw CompressorError.invalid("分析期间源文件发生变化，请重新读取媒体信息后再分析。")
        }
        progress?(.init(fraction: 1, message: "分析完成"))
        return ContentAnalysis(duplicateFraction: duplicates, spatialResidual: residual, sampledFrames: frames,
                               suggestedFPS: cadenceEvidence ? source.fps / 2 : nil, suggestsHalfSize: halfSize, findings: findings,
                               analyzedSource: source, qualityEvidence: quality)
    }

    public struct SegmentComplexitySample: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var motion: Double
        public var p75Motion: Double
        public var detail: Double
        public var contrast: Double
        public var p90Luma: Double
        public init(start: Double, end: Double, motion: Double, p75Motion: Double? = nil, detail: Double, contrast: Double, p90Luma: Double) {
            self.start = start; self.end = end; self.motion = motion
            self.p75Motion = p75Motion ?? motion
            self.detail = detail; self.contrast = contrast; self.p90Luma = p90Luma
        }
    }

    static func detectSceneSpans(
        differences: [Double],
        planStart: Double,
        planDuration: Double,
        sampleFPS: Double,
        cutThreshold: Double = 22.0,
        minSceneDuration: Double = 3.0,
        maxSceneDuration: Double = 20.0,
        maxScenes: Int = 24
    ) -> [(start: Double, end: Double)] {
        let planEnd = planStart + planDuration
        guard planDuration >= minSceneDuration, sampleFPS > 0 else {
            return planDuration > 0 ? [(planStart, planEnd)] : []
        }
        var cutTimes: [Double] = [planStart]
        for (idx, diff) in differences.enumerated() where diff >= cutThreshold {
            let t = planStart + Double(idx + 1) / sampleFPS
            if t - (cutTimes.last ?? planStart) >= minSceneDuration, planEnd - t >= minSceneDuration {
                cutTimes.append(t)
            }
        }
        cutTimes.append(planEnd)
        var spans: [(start: Double, end: Double)] = []
        for i in 0..<(cutTimes.count - 1) {
            let s = cutTimes[i], e = cutTimes[i + 1]
            let len = e - s
            if len > maxSceneDuration {
                let parts = Int(ceil(len / maxSceneDuration))
                let step = len / Double(parts)
                for p in 0..<parts {
                    let ps = s + Double(p) * step
                    let pe = (p == parts - 1) ? e : (ps + step)
                    spans.append((ps, pe))
                }
            } else {
                spans.append((s, e))
            }
        }
        while spans.count > maxScenes {
            var bestIdx = 0
            var bestLen = Double.infinity
            for i in 0..<(spans.count - 1) {
                let combined = spans[i + 1].end - spans[i].start
                if combined < bestLen { bestLen = combined; bestIdx = i }
            }
            spans[bestIdx] = (spans[bestIdx].start, spans[bestIdx + 1].end)
            spans.remove(at: bestIdx + 1)
        }
        return spans
    }

    public static func detectQualitySegments(
        for source: MediaInfo,
        settings: TranscodeSettings,
        tools: EngineTools,
        control: EncodingControl = EncodingControl(),
        progress: (@Sendable (PreparationProgress) -> Void)? = nil
    ) async throws -> [QualitySegment] {
        try await BackgroundWork.run {
            try await detectQualitySegmentsInBackground(source: source, settings: settings, tools: tools, control: control, progress: progress)
        }
    }

    /// Keeps short/medium clips at 0.5–2.0 fps while tapering very long videos down to 0.25 fps
    /// so full-timeline decoding stays fast and bounded in time.
    static func timelineScanFPS(for duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0.5 }
        let floorFPS = duration > 3600 ? 0.25 : 0.5
        return min(2.0, max(floorFPS, 3600.0 / duration))
    }

    struct TimelineScanResult: Equatable {
        var tickCount: Int
        var differences: [Double]
        var p90s: [Double]
        var contrasts: [Double]
    }

    /// Streams raw grayscale timeline frames in fixed-size chunks (O(1) RAM) and computes
    /// frame-to-frame motion differences plus per-tick luma percentiles in one pass.
    static func scanTimelineStream(at url: URL, width w: Int = 160, height h: Int = 90, step: Int = 2) throws -> TimelineScanResult {
        let frameBytes = w * h
        guard w >= 2, h >= 2, step >= 1, frameBytes > 0 else {
            throw CompressorError.engine(L10n.tr("自动分段未读到足够的完整画面，请检查剪辑范围或源文件。"))
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard totalBytes >= frameBytes * 2, totalBytes.isMultiple(of: frameBytes) else {
            throw CompressorError.engine(L10n.tr("自动分段未读到足够的完整画面，请检查剪辑范围或源文件。"))
        }
        let tickCount = totalBytes / frameBytes
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let n = vDSP_Length(frameBytes)
        var previous = [Float](repeating: 0, count: frameBytes)
        var current = [Float](repeating: 0, count: frameBytes)
        var diff = [Float](repeating: 0, count: frameBytes)
        var absDiff = [Float](repeating: 0, count: frameBytes)
        var hasPrevious = false

        var differences: [Double] = []
        differences.reserveCapacity(max(0, tickCount - 1))
        var p90s: [Double] = []
        p90s.reserveCapacity(tickCount)
        var contrasts: [Double] = []
        contrasts.reserveCapacity(tickCount)

        let chunkFrames = 64
        let chunkBytes = frameBytes * chunkFrames
        var processedFrames = 0
        var carry = Data()

        func processFrame(_ base: UnsafePointer<UInt8>) {
            vDSP_vfltu8(base, 1, &current, 1, n)
            if hasPrevious {
                vDSP_vsub(previous, 1, current, 1, &diff, 1, n)
                vDSP_vabs(diff, 1, &absDiff, 1, n)
                var mean: Float = 0
                vDSP_meanv(absDiff, 1, &mean, n)
                differences.append(Double(mean))
            }
            swap(&previous, &current)
            hasPrevious = true

            let (p10, p90) = lumaPercentiles(base: base, width: w, height: h, step: step)
            p90s.append(p90)
            contrasts.append(max(0, p90 - p10))
            processedFrames += 1
        }

        while true {
            try Task.checkCancellation()
            let readData = try handle.read(upToCount: chunkBytes) ?? Data()
            if readData.isEmpty { break }
            let buffer: Data
            if carry.isEmpty {
                buffer = readData
            } else {
                var combined = carry
                combined.append(readData)
                buffer = combined
                carry.removeAll(keepingCapacity: true)
            }
            let fullFrames = buffer.count / frameBytes
            let consumedBytes = fullFrames * frameBytes
            if fullFrames > 0 {
                buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<fullFrames {
                        processFrame(base.advanced(by: i * frameBytes))
                    }
                }
            }
            if consumedBytes < buffer.count {
                carry = buffer.subdata(in: consumedBytes..<buffer.count)
            }
        }
        guard processedFrames == tickCount, carry.isEmpty else {
            throw CompressorError.engine(L10n.tr("自动分段未读到足够的完整画面，请检查剪辑范围或源文件。"))
        }
        return TimelineScanResult(tickCount: processedFrames, differences: differences, p90s: p90s, contrasts: contrasts)
    }

    private static func detectQualitySegmentsInBackground(
        source: MediaInfo,
        settings: TranscodeSettings,
        tools: EngineTools,
        control: EncodingControl,
        progress: (@Sendable (PreparationProgress) -> Void)?
    ) async throws -> [QualitySegment] {
        var baseSettings = settings
        baseSettings.options.qualitySegments = nil
        let plan = try Planner.resolve(source, baseSettings)
        guard plan.duration >= 12 else {
            throw CompressorError.invalid("有效时长不足 12 秒，暂不需要自动分段。")
        }
        let sourceStamp = MediaFileStamp.read(source.url)
        let profile = AnalysisSamplingProfile.forDevice(duration: plan.duration)
        let threadText = String(profile.decoderThreads)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-autoseg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var preferHWDecode = settings.options.encoding.useHardwareDecoding && tools.hwaccels.contains("videotoolbox")

        // Pass 1: Continuous low-res full-timeline scan for accurate scene cuts, motion & luma profiles.
        let scanFPS = timelineScanFPS(for: plan.duration)
        let timelineRaw = folder.appendingPathComponent("timeline.raw")
        progress?(.init(fraction: 0.02, message: "全片场景与动态扫描中…"))
        func pass1Args(hardware: Bool) -> [String] {
            var args = [
                "-v", "error", "-nostdin", "-n", "-progress", "pipe:1", "-stats_period", "0.25", "-nostats",
                "-threads", threadText, "-filter_threads", threadText
            ]
            if hardware { args += ["-hwaccel", "videotoolbox"] }
            args += [
                "-ss", Planner.decimal(plan.start), "-i", source.url.path, "-t", Planner.decimal(plan.duration),
                "-map", "0:V:0", "-vf", "fps=\(Planner.decimal(scanFPS)),scale=160:90:flags=area,format=gray",
                "-threads:v", "1", "-f", "rawvideo", timelineRaw.path
            ]
            return args
        }
        do {
            _ = try await ProcessRunner.run(tools.ffmpeg, pass1Args(hardware: preferHWDecode), control: control, captureStdout: false, progress: { time in
                progress?(.init(fraction: 0.02 + min(1, max(0, time / plan.duration)) * 0.36, message: "全片场景与动态扫描中…"))
            })
        } catch CompressorError.engine(let message) where preferHWDecode && !control.isCancelled && Transcoder.shouldRetrySoftwareDecode(message) {
            preferHWDecode = false
            try? FileManager.default.removeItem(at: timelineRaw)
            _ = try await ProcessRunner.run(tools.ffmpeg, pass1Args(hardware: false), control: control, captureStdout: false, progress: { time in
                progress?(.init(fraction: 0.02 + min(1, max(0, time / plan.duration)) * 0.36, message: "全片场景与动态扫描中…"))
            })
        }
        try await control.waitUntilResumed()
        progress?(.init(fraction: 0.40, message: "定位镜头切点与亮度分布…"))

        let scan = try scanTimelineStream(at: timelineRaw, width: 160, height: 90, step: 2)
        try? FileManager.default.removeItem(at: timelineRaw)
        let tickCount = scan.tickCount
        let allDiffs = scan.differences
        let tickP90 = scan.p90s
        let tickContrast = scan.contrasts
        let effectiveFPS = Double(tickCount) / plan.duration
        let maxScenes = profile.windowCount >= 7 ? 20 : (profile.windowCount >= 5 ? 16 : 12)
        let spans = detectSceneSpans(
            differences: allDiffs,
            planStart: plan.start,
            planDuration: plan.duration,
            sampleFPS: effectiveFPS,
            maxScenes: maxScenes
        )

        // Pass 2: High-resolution spatial texture verification inside each detected scene.
        let factor = min(1, 1280 / Double(max(source.displayWidth, source.displayHeight)))
        let w = max(4, Int(Double(source.displayWidth) * factor) / 2 * 2)
        let h = max(4, Int(Double(source.displayHeight) * factor) / 2 * 2)
        let step = max(2, Int(ceil(sqrt(Double(w * h) / 65536) / 2)) * 2)
        let dualProbeThreshold = (plan.duration > 1200 || spans.count >= 12) ? 8.0 : 4.0

        var samples: [SegmentComplexitySample] = []
        samples.reserveCapacity(spans.count)
        for (i, span) in spans.enumerated() {
            try await control.waitUntilResumed()
            let baseFrac = 0.42 + (Double(i) / Double(max(1, spans.count))) * 0.56
            progress?(.init(fraction: baseFrac, message: "纹理复核 \(i + 1)/\(spans.count) · \(Int(span.start))s–\(Int(span.end))s"))

            let startTick = max(0, min(max(0, tickCount - 1), Int(((span.start - plan.start) * effectiveFPS).rounded(.down))))
            let endTick = max(startTick + 1, min(tickCount, Int(((span.end - plan.start) * effectiveFPS).rounded(.up))))
            let diffStart = max(0, min(allDiffs.count, startTick))
            let diffEnd = max(diffStart, min(allDiffs.count, endTick - 1))
            let sceneDiffs = diffEnd > diffStart ? allDiffs[diffStart..<diffEnd].filter { $0 < 22.0 } : []
            let meanMotion = sceneDiffs.isEmpty ? 0 : (sceneDiffs.reduce(0, +) / Double(sceneDiffs.count))
            let p75Motion: Double = {
                guard !sceneDiffs.isEmpty else { return 0 }
                let sorted = sceneDiffs.sorted()
                return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.75))]
            }()
            let sceneP90s = endTick > startTick ? Array(tickP90[startTick..<endTick]).sorted() : []
            let sceneContrasts = endTick > startTick ? Array(tickContrast[startTick..<endTick]).sorted() : []
            let medianP90 = sceneP90s.isEmpty ? 128 : sceneP90s[sceneP90s.count / 2]
            let medianContrast = sceneContrasts.isEmpty ? 40 : sceneContrasts[sceneContrasts.count / 2]

            let probeOffsets = (span.end - span.start) >= dualProbeThreshold ? [0.33, 0.67] : [0.5]
            var detailSum = 0.0, contrastSum = 0.0, probeCount = 0
            for (pIdx, frac) in probeOffsets.enumerated() {
                try await control.waitUntilResumed()
                let probeTime = span.start + (span.end - span.start) * frac
                let spatialFile = folder.appendingPathComponent("s-\(i)-\(pIdx).raw")
                defer { try? FileManager.default.removeItem(at: spatialFile) }
                func probeArgs(hardware: Bool) -> [String] {
                    var args = ["-v", "error", "-nostdin", "-n", "-threads", threadText, "-filter_threads", threadText]
                    if hardware { args += ["-hwaccel", "videotoolbox"] }
                    args += [
                        "-ss", Planner.decimal(probeTime), "-i", source.url.path,
                        "-map", "0:V:0", "-frames:v", "1", "-vf", "scale=\(w):\(h):flags=lanczos,format=gray",
                        "-threads:v", "1", "-f", "rawvideo", spatialFile.path
                    ]
                    return args
                }
                do {
                    _ = try await ProcessRunner.run(tools.ffmpeg, probeArgs(hardware: preferHWDecode), control: control, captureStdout: false)
                } catch CompressorError.engine(let message) where preferHWDecode && !control.isCancelled && Transcoder.shouldRetrySoftwareDecode(message) {
                    preferHWDecode = false
                    try? FileManager.default.removeItem(at: spatialFile)
                    _ = try await ProcessRunner.run(tools.ffmpeg, probeArgs(hardware: false), control: control, captureStdout: false)
                }
                let spatialData = try Data(contentsOf: spatialFile)
                if spatialData.count >= w * h {
                    let m = try spatialMeasurement(data: spatialData, width: w, height: h, phase: (pIdx * 2) % max(2, step), step: step)
                    detailSum += m.residual; contrastSum += m.contrast; probeCount += 1
                }
            }
            let avgDetail = probeCount > 0 ? (detailSum / Double(probeCount)) : 1.5
            let avgContrast = probeCount > 0 ? (contrastSum / Double(probeCount)) : medianContrast
            samples.append(SegmentComplexitySample(
                start: span.start, end: span.end,
                motion: meanMotion, p75Motion: p75Motion,
                detail: avgDetail, contrast: max(avgContrast, medianContrast), p90Luma: medianP90
            ))
        }
        try await control.waitUntilResumed()
        if let sourceStamp, MediaFileStamp.read(source.url) != sourceStamp {
            throw CompressorError.invalid("分析期间源文件发生变化，请重新读取媒体信息后再试。")
        }
        progress?(.init(fraction: 1, message: "自动分段识别完成"))
        return classifySegments(samples: samples, baseSettings: baseSettings)
    }

    private static func lumaPercentiles(base: UnsafePointer<UInt8>, width w: Int, height h: Int, step: Int) -> (p10: Double, p90: Double) {
        var histogram = [Int](repeating: 0, count: 256)
        var count = 0
        for y in stride(from: 0, to: h, by: step) {
            let row = y * w
            for x in stride(from: 0, to: w, by: step) {
                histogram[Int(base[row + x])] += 1; count += 1
            }
        }
        func at(_ fraction: Double) -> Double {
            let target = max(1, Int(Double(count) * fraction))
            var acc = 0
            for v in 0..<256 { acc += histogram[v]; if acc >= target { return Double(v) } }
            return 255
        }
        return (at(0.1), at(0.9))
    }

    public static func classifySegments(samples: [SegmentComplexitySample], baseSettings: TranscodeSettings) -> [QualitySegment] {
        guard !samples.isEmpty else { return [] }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
        }
        let medianMotion = max(0.25, median(samples.map(\.motion)))
        let medianDetail = max(0.8, median(samples.map(\.detail)))

        struct TaggedBucket { var start: Double; var end: Double; var crfDelta: Double; var label: String }
        var tagged: [TaggedBucket] = []
        for s in samples {
            let isDark = s.p90Luma < 85 && s.contrast >= 12
            let isHighAction = s.p75Motion >= max(2.6, medianMotion * 1.7)
                || (s.detail >= max(2.2, medianDetail * 1.35) && s.motion >= max(0.8, medianMotion * 1.15))
            let isFineTexture = !isDark && !isHighAction && s.detail >= max(3.2, medianDetail * 1.55)
            let isSimple = !isDark && !isHighAction && !isFineTexture
                && s.p75Motion <= min(0.65, medianMotion * 0.45)
                && s.detail <= medianDetail * 0.75
            let delta: Double; let label: String
            if isDark { delta = -2; label = "暗场保护" }
            else if isHighAction { delta = -2; label = "高动态/高细节" }
            else if isFineTexture { delta = -1; label = "细腻纹理" }
            else if isSimple { delta = 2; label = "静态/低复杂度" }
            else { delta = 0; label = "" }
            if var last = tagged.last, last.crfDelta == delta, last.label == label {
                last.end = s.end; tagged[tagged.count - 1] = last
            } else {
                tagged.append(TaggedBucket(start: s.start, end: s.end, crfDelta: delta, label: label))
            }
        }
        let overrides = tagged.filter { $0.crfDelta != 0 && ($0.end - $0.start) >= 2.5 }
        return overrides.prefix(QualitySegment.maximumCount).map { item in
            let nextCRF = min(baseSettings.codec.maximumCRF, max(0, baseSettings.crf + item.crfDelta))
            let nextVT = min(100, max(1, baseSettings.vtQuality - Int(item.crfDelta * 3)))
            let factor = item.crfDelta <= -2 ? 1.25 : (item.crfDelta < 0 ? 1.12 : 0.8)
            let peak = baseSettings.options.maxVideoKbps
            let limit = baseSettings.usesBitrate && peak > 0 ? min(peak, 200000) : 200000
            let nextKbps = min(limit, max(100, Int((Double(baseSettings.videoKbps) * factor).rounded())))
            return QualitySegment(
                start: item.start, end: item.end,
                crf: nextCRF, vtQuality: nextVT, videoKbps: nextKbps, label: item.label
            )
        }
    }
}
