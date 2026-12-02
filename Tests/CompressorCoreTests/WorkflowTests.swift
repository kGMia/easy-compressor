import Foundation
import Dispatch
import Testing
@testable import CompressorCore

@Suite(.serialized)
struct WorkflowTests {
    @Test func hardwareStrategyMigratesAndRequiresDetectedOptions() throws {
        let legacy = Data(#"{"bFrames":-1,"referenceFrames":0,"bufferSeconds":2,"speedOverride":-1}"#.utf8)
        let decoded = try JSONDecoder().decode(EncodingControls.self, from: legacy)
        #expect(decoded.hardwareStrategy == .automatic && decoded == EncodingControls())
        let help = """
        Encoder hevc_videotoolbox [VideoToolbox H.265 Encoder]:
          -q:v <int> E..V....... quality
          -realtime <boolean> E..V....... real time
          -prio_speed <boolean> E..V....... prioritize speed
          -power_efficient <int> E..V....... power
             main 1 E..V....... Main Profile
        """
        let names = EngineTools.parseEncoderOptions(help)
        #expect(names == ["q:v", "realtime", "prio_speed", "power_efficient"])
        #expect(EngineTools.parseEncoderOptions("Codec not found").isEmpty)
        let url = URL(fileURLWithPath: "/not-executed/ffmpeg")
        var tools = EngineTools(ffmpeg: url, ffprobe: url, encoders: ["hevc_videotoolbox", "h264_videotoolbox"], filters: [])
        var settings = TranscodeSettings(); settings.codec = .hevc; settings.encoder = .hardware; settings.qualityMode = .bitrate
        try tools.validate(settings) // Legacy bitrate mode needs no extra option probe.
        settings.qualityMode = .constant
        #expect(throws: CompressorError.self) { try tools.validate(settings) }
        settings.options.encoding.hardwareStrategy = .quality
        #expect(throws: CompressorError.self) { try tools.validate(settings) }
        tools.encoderOptions["hevc_videotoolbox"] = names
        try tools.validate(settings)
        settings.codec = .h264
        #expect(throws: CompressorError.self) { try tools.validate(settings) }
        let restored = try JSONDecoder().decode(TranscodeSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.options.encoding.hardwareStrategy == .quality)
        var target = TranscodeSettings()
        PresetScope.encoding.apply(SavedPreset(name: "Hardware", settings: restored), to: &target)
        #expect(target.options.encoding.hardwareStrategy == .quality)
        #expect(PresetParameterChange.compare(current: target, historical: TranscodeSettings()).contains { $0.label == "硬件编码策略" })
    }

    @Test func hardwareArgumentsAndHEVCThreadBudgetStaySeparate() throws {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mp4"), width: 1920, height: 1080, fps: 30, duration: 60)
        let output = URL(fileURLWithPath: "/tmp/output.mp4")
        var settings = TranscodeSettings(); settings.codec = .hevc; settings.encoder = .hardware; settings.qualityMode = .bitrate
        func value(_ args: [String], _ key: String) -> String? {
            args.firstIndex(of: key).map { args[$0 + 1] }
        }
        for strategy in HardwareEncodingStrategy.allCases {
            settings.options.encoding.hardwareStrategy = strategy
            let args = try Planner.arguments(source: source, settings: settings, output: output)
            #expect(value(args, "-b:v") == "2500k" && !args.contains("-crf") && !args.contains("-q:v"))
            if strategy == .automatic {
                #expect(!args.contains("-realtime") && !args.contains("-prio_speed") && !args.contains("-power_efficient"))
            } else {
                #expect(value(args, "-realtime") == "0")
                #expect(value(args, "-prio_speed") == (strategy == .speed ? "1" : "0"))
                #expect(value(args, "-power_efficient") == (strategy == .efficient ? "1" : "0"))
            }
        }
        settings.encoder = .software
        let full = try Planner.arguments(source: source, settings: settings, output: output)
        #expect(!full.contains("-prio_speed") && !full.contains("-power_efficient"))
        #expect(value(full, "-x265-params") == "log-level=error")
        let sample = try Planner.arguments(source: source, settings: settings, output: output, sampleStart: 0, sampleDuration: 2)
        #expect(value(sample, "-x265-params") == "log-level=error:pools=2:frame-threads=2")
        settings.codec = .av1; settings.qualityMode = .constant
        let av1 = try Planner.arguments(source: source, settings: settings, output: output)
        #expect(Double(value(av1, "-crf") ?? "") == 30 && value(av1, "-preset") == "6" && !av1.contains("-x265-params"))
    }

    @Test func comparisonRelocationPreservesExportHistoryAndRejectsMetadataChanges() throws {
        let original = MediaInfo(url: URL(fileURLWithPath: "/old/source.mp4"), width: 1920, height: 1080, fps: 30, duration: 60, bytes: 10000)
        let output = MediaInfo(url: URL(fileURLWithPath: "/output/compressed.mp4"), width: 1280, height: 720, fps: 30, duration: 20, bytes: 2000)
        let settings = TranscodeSettings()
        let asset = ComparisonAsset(source: original, output: output, sourceStart: 12, settings: settings)
        var moved = original; moved.url = URL(fileURLWithPath: "/new/source.mp4")
        let relocated = try #require(asset.relocatingSource(to: moved))
        #expect(relocated.source == moved && relocated.output == output)
        #expect(relocated.sourceStart == 12 && relocated.settings == settings)
        #expect(relocated.sourceTime(outputTime: 5, adjustment: 0) == 17)
        #expect(asset.source == original)
        var changed = moved; changed.duration = 30
        #expect(asset.relocatingSource(to: changed) == nil)
        changed = moved; changed.bytes += 1
        #expect(asset.relocatingSource(to: changed) == nil)
        changed = moved; changed.sar = 2
        #expect(asset.relocatingSource(to: changed) == nil)
        changed = moved; changed.audio = [AudioInfo(codec: "aac", sampleRate: 48000)]
        #expect(asset.relocatingSource(to: changed) == nil)
    }

    @Test func preflightCollectsBlockedItemsWithoutDecodingOrCreatingOutputs() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("preflight-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("source.mp4")
        // Deliberately not video: preflight must only inspect access and supplied metadata.
        try Data("placeholder".utf8).write(to: file)
        let executable = URL(fileURLWithPath: "/usr/bin/true")
        let tools = EngineTools(ffmpeg: executable, ffprobe: executable, encoders: ["libsvtav1"], filters: [])
        let source = MediaInfo(url: file, width: 1920, height: 1080, fps: 30, duration: 10)
        let settings = TranscodeSettings()
        let validID = UUID(), blockedID = UUID(), filterID = UUID(), noFolderID = UUID()
        var missing = source; missing.url = root.appendingPathComponent("moved.mp4")
        var incompatible = settings; incompatible.codec = .h264
        var filtered = settings; filtered.denoise = true
        let entries = try await BatchPreflight.inspect([
            PreflightInput(id: validID, source: source, settings: settings, folder: root),
            PreflightInput(id: blockedID, source: missing, settings: incompatible, folder: root.appendingPathComponent("removed")),
            PreflightInput(id: filterID, source: source, settings: filtered, folder: root),
            PreflightInput(id: noFolderID, source: source, settings: settings, folder: nil)
        ], tools: tools)
        #expect(entries.map(\.id) == [validID, blockedID, filterID, noFolderID])
        #expect(entries[0].canEncode && entries[0].outputSummary != nil)
        #expect(!entries[1].canEncode && entries[1].issues.count == 3)
        #expect(entries[1].issues.contains { $0.contains("libx264") })
        #expect(entries[1].issues.contains { $0.contains("源文件") })
        #expect(entries[1].issues.contains { $0.contains("输出文件夹") })
        #expect(!entries[2].canEncode && entries[2].issues.contains { $0.contains("hqdn3d") })
        #expect(!entries[3].canEncode && entries[3].issues.contains { $0.contains("尚未选择") })
        let unavailable = EngineTools(ffmpeg: root.appendingPathComponent("missing-ffmpeg"), ffprobe: executable, encoders: ["libsvtav1"], filters: [])
        let engineCheck = try await BatchPreflight.inspect([
            PreflightInput(id: validID, source: source, settings: settings, folder: root)
        ], tools: unavailable)
        #expect(engineCheck.first?.canEncode == false)
        #expect(engineCheck.first?.issues.contains { $0.contains("引擎不可执行") } == true)
        #expect(try fm.contentsOfDirectory(atPath: root.path) == ["source.mp4"])
    }

    @Test func engineDownloadRejectsInvalidChecksumsAndUnexpectedOrigins() throws {
        let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(try ManagedEngineInstaller.parseChecksum(Data("\(hash.uppercased())  ffmpeg.zip\n".utf8)) == hash)
        #expect(throws: CompressorError.self) { try ManagedEngineInstaller.parseChecksum(Data("<html>unavailable</html>".utf8)) }
        let url = ManagedEngineInstaller.providerURL.appendingPathComponent("download/file.zip")
        let success = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        try ManagedEngineInstaller.validateResponse(success)
        for value in ["http://ffmpeg.martin-riedl.de/download/file.zip", "https://example.com/file.zip"] {
            let response = try #require(HTTPURLResponse(url: URL(string: value)!, statusCode: 200, httpVersion: nil, headerFields: nil))
            #expect(throws: CompressorError.self) { try ManagedEngineInstaller.validateResponse(response) }
        }
        let missing = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
        #expect(throws: CompressorError.self) { try ManagedEngineInstaller.validateResponse(missing) }
        #expect(ManagedEngineInstaller.isRetriableStatusCode(429))
        #expect(ManagedEngineInstaller.isRetriableStatusCode(503))
        #expect(!ManagedEngineInstaller.isRetriableStatusCode(404))
        #expect(ManagedEngineInstaller.isRetriable(URLError(.timedOut)))
        #expect(!ManagedEngineInstaller.isRetriable(CompressorError.engine("fatal")))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-engines-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let incomplete = root.appendingPathComponent("ffmpeg-old", isDirectory: true)
        let valid = root.appendingPathComponent("ffmpeg-9.0.2-arm64-valid", isDirectory: true)
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: valid, withIntermediateDirectories: true)
        for name in ["ffmpeg", "ffprobe"] {
            let bin = valid.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: bin)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        }
        #expect(ManagedEngineInstaller.latestInstalledDirectory(in: root)?.lastPathComponent == valid.lastPathComponent)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("engine-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        try ManagedEngineInstaller.verifyArchive(file, expected: hash)
        try Data("corrupted".utf8).write(to: file)
        #expect(throws: CompressorError.self) { try ManagedEngineInstaller.verifyArchive(file, expected: hash) }
    }

    @Test func autoSegmentClassificationMarksDarkHighActionAndStaticRegionsCleanly() {
        var settings = TranscodeSettings(); settings.codec = .av1; settings.crf = 30
        let samples: [ContentAnalyzer.SegmentComplexitySample] = [
            // Normal baseline
            .init(start: 0, end: 10, motion: 1.0, detail: 2.0, contrast: 60, p90Luma: 150),
            .init(start: 10, end: 20, motion: 1.1, detail: 2.1, contrast: 65, p90Luma: 155),
            // Dark scene across 2 buckets -> merged into 1 "暗场保护" (CRF 28)
            .init(start: 20, end: 30, motion: 0.9, detail: 1.8, contrast: 25, p90Luma: 60),
            .init(start: 30, end: 40, motion: 0.8, detail: 1.7, contrast: 20, p90Luma: 68),
            // High action/detail -> "高动态/高细节" (CRF 28)
            .init(start: 40, end: 50, motion: 3.5, detail: 4.5, contrast: 90, p90Luma: 180),
            // Static credits -> "静态/低复杂度" (CRF 32)
            .init(start: 50, end: 60, motion: 0.1, detail: 0.5, contrast: 50, p90Luma: 140),
            .init(start: 60, end: 70, motion: 0.15, detail: 0.6, contrast: 50, p90Luma: 140)
        ]
        let segments = ContentAnalyzer.classifySegments(samples: samples, baseSettings: settings)
        #expect(segments.count == 3)
        #expect(segments[0].start == 20 && segments[0].end == 40 && segments[0].crf == 28 && segments[0].label == "暗场保护")
        #expect(segments[1].start == 40 && segments[1].end == 50 && segments[1].crf == 28 && segments[1].label == "高动态/高细节")
        #expect(segments[2].start == 50 && segments[2].end == 70 && segments[2].crf == 32 && segments[2].label == "静态/低复杂度")
        // Fine-texture calm shot -> "细腻纹理" (CRF 29)
        let fineTextureSample = ContentAnalyzer.SegmentComplexitySample(start: 70, end: 80, motion: 0.7, detail: 4.0, contrast: 70, p90Luma: 150)
        let withTexture = ContentAnalyzer.classifySegments(samples: samples + [fineTextureSample], baseSettings: settings)
        #expect(withTexture.count == 4 && withTexture[3].crf == 29 && withTexture[3].label == "细腻纹理")

        // Scene boundary snapping aligns to shot cuts and splits long takes.
        var diffs = [Double](repeating: 1.0, count: 60) // 30s at 2 fps
        diffs[19] = 30.0 // cut at 10.0s
        diffs[39] = 28.0 // cut at 20.0s
        let spans = ContentAnalyzer.detectSceneSpans(differences: diffs, planStart: 0, planDuration: 30, sampleFPS: 2.0)
        #expect(spans.count == 3)
        #expect(abs(spans[0].end - 10.0) < 0.01 && abs(spans[1].end - 20.0) < 0.01 && abs(spans[2].end - 30.0) < 0.01)
    }

    @Test func qualitySegmentsValidatePartitionAndBuildSeamlessConcatArguments() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/movie.mkv"), width: 1920, height: 1080, fps: 30, duration: 100,
                               audio: [AudioInfo(codec: "aac")], subtitleCount: 1)
        source.subtitles = [SubtitleInfo(codec: "subrip", language: "eng")]
        var settings = TranscodeSettings(); settings.codec = .av1; settings.crf = 30; settings.container = .mp4

        let seg1 = QualitySegment(start: 20, end: 40, crf: 26, label: "暗场")
        let seg2 = QualitySegment(start: 70, end: 85, crf: 33, label: "片尾")
        settings.options.qualitySegments = [seg2, seg1]
        let plan = try Planner.resolve(source, settings)
        #expect(plan.warnings.contains { $0.contains("2 个分段质量覆盖") })

        let chunks = QualitySegment.resolveChunks(segments: [seg2, seg1], planStart: 0, planDuration: 100, baseSettings: settings)
        #expect(chunks.count == 5)
        #expect(chunks.map(\.start) == [0, 20, 40, 70, 85])
        #expect(chunks.map(\.duration) == [20, 20, 30, 15, 15])
        #expect(chunks.map { $0.settings.crf } == [30, 26, 30, 33, 30])

        // Trimming clips segments and merges adjacent identical quality chunks.
        let trimmedChunks = QualitySegment.resolveChunks(segments: [QualitySegment(start: 10, end: 30, crf: 30)], planStart: 0, planDuration: 50, baseSettings: settings)
        #expect(trimmedChunks.count == 1 && trimmedChunks[0].duration == 50)

        // Validation rejects overlap, short segment, and out-of-range CRF.
        var bad = settings
        bad.options.qualitySegments = [QualitySegment(start: 10, end: 25, crf: 26), QualitySegment(start: 20, end: 35, crf: 28)]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, bad) }
        bad.options.qualitySegments = [QualitySegment(start: 10, end: 10.2, crf: 26)]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, bad) }
        bad.options.qualitySegments = [QualitySegment(start: 10, end: 20, crf: 99)]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, bad) }

        // Segment video args are video-only with uniform MP4 timescale.
        let segArgs = try Planner.segmentVideoArguments(source: source, settings: chunks[1].settings, start: 20, duration: 20, output: URL(fileURLWithPath: "/tmp/seg-1.mp4"))
        #expect(segArgs.contains("-an") && segArgs.contains("-sn") && segArgs.contains("-dn"))
        #expect(segArgs.contains("-video_track_timescale") && segArgs.contains("90000"))
        let crfIdx = try #require(segArgs.firstIndex(of: "-crf"))
        #expect(Double(segArgs[crfIdx + 1]) == 26)

        // Concat manifest escapes quotes and writes explicit durations.
        let manifest = Planner.concatManifest(segments: [(URL(fileURLWithPath: "/tmp/a'b.mp4"), 20), (URL(fileURLWithPath: "/tmp/c.mp4"), 30)])
        #expect(manifest.contains("ffconcat version 1.0") && manifest.contains("file '/tmp/a'\\''b.mp4'") && manifest.contains("duration 20.000000"))

        // Concat mux copies video from input 0 and takes continuous audio/chapters from input 1.
        let muxArgs = try Planner.concatMuxArguments(concatList: URL(fileURLWithPath: "/tmp/concat.txt"), source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/out.mp4"))
        let vCodec = try #require(muxArgs.firstIndex(of: "-c:v"))
        #expect(muxArgs[vCodec + 1] == "copy")
        let maps = muxArgs.indices.filter { muxArgs[$0] == "-map" }.map { muxArgs[$0 + 1] }
        #expect(maps == ["0:v:0", "1:a:0"])
        #expect(PresetLibrary.portable(settings).options.qualitySegments == nil)
    }

    @Test func qualityRecommendationPresetsAndAdaptiveSamplingScaleCorrectly() {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/sample.mp4"), width: 1920, height: 1080, fps: 30, duration: 60)
        let settings = TranscodeSettings()
        let balanced = Planner.recommend(source, settings: settings, preset: .balanced)
        let higher = Planner.recommend(source, settings: settings, preset: .higherQuality)
        let smaller = Planner.recommend(source, settings: settings, preset: .smallerSize)
        #expect(balanced.crf == 30 && higher.crf == 29 && smaller.crf == 31)
        #expect(higher.explanation.contains("画质优先") && smaller.explanation.contains("体积优先"))

        var applied = settings
        Recommendation.apply(to: &applied, source: source, qualityPreset: .higherQuality)
        #expect(applied.crf == 29)
        Recommendation.apply(to: &applied, source: source, qualityPreset: .smallerSize)
        #expect(applied.crf == 31)

        let standard = AnalysisSamplingProfile.forDevice(processorCount: 8, physicalMemoryGB: 8, duration: 60)
        #expect(standard.windowCount == 3 && standard.spatialFramesPerWindow == 1 && standard.decoderThreads == 2)
        let pro = AnalysisSamplingProfile.forDevice(processorCount: 12, physicalMemoryGB: 24, duration: 60)
        #expect(pro.windowCount == 5 && pro.spatialFramesPerWindow == 2 && pro.decoderThreads == 3)
        let maxDevice = AnalysisSamplingProfile.forDevice(processorCount: 16, physicalMemoryGB: 48, duration: 60)
        #expect(maxDevice.windowCount == 7 && maxDevice.spatialFramesPerWindow == 2 && maxDevice.decoderThreads == 4)
        let shortOnMax = AnalysisSamplingProfile.forDevice(processorCount: 16, physicalMemoryGB: 48, duration: 10)
        #expect(shortOnMax.windowCount == 3)

        let deepAnalysis = ContentAnalysis(
            duplicateFraction: 0.1, spatialResidual: 4.0, sampledFrames: 600,
            suggestedFPS: nil, suggestsHalfSize: false, findings: [], analyzedSource: source,
            qualityEvidence: AnalysisQualityEvidence(
                independentWindows: true, nativeSpatialSampling: true, totalWindows: 7,
                usableWindows: 6, detailedWindows: 5, movingWindows: 5
            )
        )
        #expect(Planner.recommend(source, settings: settings, analysis: deepAnalysis, preset: .balanced).crf == 28)
        #expect(Planner.recommend(source, settings: settings, analysis: deepAnalysis, preset: .higherQuality).crf == 27)
        #expect(Planner.recommend(source, settings: settings, analysis: deepAnalysis, preset: .smallerSize).crf == 29)
    }

    @Test func sampledQualityIsConservativeAndRejectsUnrepresentativeEvidence() {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/detail.mov"), width: 1920, height: 1080, fps: 30, duration: 60)
        var settings = TranscodeSettings()
        var analysis = ContentAnalysis(duplicateFraction: 0.1, spatialResidual: 4, sampledFrames: 120,
            suggestedFPS: nil, suggestsHalfSize: false, findings: [], analyzedSource: source,
            qualityEvidence: AnalysisQualityEvidence(independentWindows: true, nativeSpatialSampling: true,
                usableWindows: 3, detailedWindows: 3, movingWindows: 2))
        let baseline = Planner.recommend(source, settings: settings).crf
        #expect(Planner.recommend(source, settings: settings, analysis: analysis).crf == baseline - 2)
        var recommended = settings
        analysis.suggestsHalfSize = true
        Recommendation.apply(to: &recommended, source: source, analysis: analysis, includeGeometrySuggestions: false)
        #expect(recommended.crf == baseline - 2 && recommended.sizeRule == .keep)
        analysis.qualityEvidence?.nativeSpatialSampling = false
        #expect(Planner.recommend(source, settings: settings, analysis: analysis).crf == baseline - 1)
        analysis.qualityEvidence?.movingWindows = 0
        #expect(Planner.recommend(source, settings: settings, analysis: analysis).crf == baseline)
        analysis.qualityEvidence?.nativeSpatialSampling = true
        analysis.qualityEvidence?.usableWindows = 2
        #expect(Planner.recommend(source, settings: settings, analysis: analysis).crf == baseline)
        analysis.qualityEvidence?.usableWindows = 3
        settings.trimStart = 1
        #expect(Planner.recommend(source, settings: settings, analysis: analysis).crf == baseline)
        settings.trimStart = 0; settings.options.filters.sharpen = 0.5
        #expect(Planner.recommend(source, settings: settings, analysis: analysis).crf == baseline)
        settings.options.filters = FilterControls()
        var changed = source; changed.width = 1800
        #expect(Planner.recommend(changed, settings: settings, analysis: analysis).crf == Planner.recommend(changed, settings: settings).crf)
    }

    @Test func processingControlsMigrateAndRespectPresetScopes() throws {
        // Optional envelopes are absent in legacy queue and preset payloads.
        var oldSettings = TranscodeSettings(); oldSettings.options.copyMetadata = false
        let legacy = try JSONEncoder().encode(oldSettings)
        var decoded = try JSONDecoder().decode(TranscodeSettings.self, from: legacy)
        #expect(decoded.options.encoding == EncodingControls() && decoded.options.filters == FilterControls())
        decoded.options.encoding.bFrames = 3; decoded.options.filters.sharpen = 0.4
        let preset = SavedPreset(name: "Detail", settings: decoded)
        let restored = try #require(PresetLibrary.decode(PresetLibrary.encode([preset])).first)
        var target = TranscodeSettings(); target.trimStart = 2
        PresetScope.encoding.apply(restored, to: &target)
        #expect(target.options.encoding.bFrames == 3 && target.options.filters.sharpen == 0 && target.trimStart == 2)
        PresetScope.filters.apply(restored, to: &target)
        #expect(target.options.filters.sharpen == 0.4 && target.trimStart == 2)
        #expect(PresetParameterChange.compare(current: target, historical: TranscodeSettings()).count == 2)
    }

    @Test func newControlsValidateBeforeEncodingAndPreserveTenBitPlan() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/filters.mov"), width: 1920, height: 1080, fps: 30, duration: 10,
                               audio: [AudioInfo(codec: "aac", sampleRate: 32000)])
        let output = URL(fileURLWithPath: "/tmp/filtered.mp4")
        var settings = TranscodeSettings(); settings.codec = .hevc; settings.options.bitDepth = .ten
        settings.options.encoding.bFrames = 3; settings.options.encoding.referenceFrames = 4
        settings.options.maxVideoKbps = 5000; settings.options.encoding.bufferSeconds = 3
        settings.options.filters.sharpen = 0.4; settings.options.filters.deband = true
        settings.options.filters.mirrorHorizontal = true; settings.options.filters.grayscale = true
        settings.options.filters.highpassHz = 80; settings.options.filters.lowpassHz = 12000
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.audioMode = .aac
        let plan = try Planner.resolve(source, settings)
        #expect(plan.bitDepth == 10 && !plan.customGeometry)
        let args = try Planner.arguments(source: source, settings: settings, output: output)
        func value(_ key: String) -> String? { args.firstIndex(of: key).map { args[$0 + 1] } }
        #expect(value("-bf:v") == "3" && value("-refs:v") == "4" && value("-bufsize:v") == "15000k")
        #expect(value("-pix_fmt") == "yuv420p10le")
        #expect(value("-af") == "highpass=f=80:p=2,lowpass=f=12000:p=2")
        let toolURL = URL(fileURLWithPath: "/tmp/ffmpeg")
        let tools = EngineTools(ffmpeg: toolURL, ffprobe: toolURL, encoders: ["libx265", "aac"], filters: [])
        #expect(throws: CompressorError.self) { try tools.validate(source: source, settings: settings) }
        settings.options.filters.lowpassHz = 16000
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.filters.lowpassHz = 12000
        source.colorTransfer = "smpte2084"; source.colorPrimaries = "bt2020"; source.colorSpace = "bt2020nc"
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.hdrMode = .sdr
        _ = try Planner.resolve(source, settings)
        settings.codec = .av1
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.encoding = EncodingControls(); settings.options.encoding.speedOverride = 5
        let av1 = try Planner.arguments(source: source, settings: settings, output: output)
        let speed = try #require(av1.firstIndex(of: "-preset")); #expect(av1[speed + 1] == "5")
    }

    @Test func batchStopsAtBoundariesAndKeepsUnstartedIDs() {
        let a = UUID(), b = UUID(), c = UUID()
        var run = BatchRunState(ids: [a, b, a, c], failurePolicy: .continueQueue)
        #expect(run.ids == [a, b, c])
        #expect(run.next() == a && run.next() == nil)
        run.stopAfterCurrent(true)
        #expect(run.active == a && run.remaining == [b, c])
        run.finish(.completed)
        #expect(run.next() == nil && run.outcomes[a] == .completed)
        run.stopAfterCurrent(false)
        #expect(run.next() == b)
        run.finish(.failed)
        #expect(run.next() == c)
        run.finish(.cancelled)
        #expect(run.stopReason == .cancelled && run.next() == nil)
        run.stopAfterCurrent(false)
        #expect(run.stopReason == .cancelled)
    }

    @Test func failureStopAndResumeDoNotRepeatProcessedIDs() {
        let a = UUID(), b = UUID(), c = UUID()
        var run = BatchRunState(ids: [a, b, c], failurePolicy: .stopQueue)
        #expect(run.next() == a)
        run.finish(.failed)
        #expect(run.stopReason == .failure && run.next() == nil && run.remaining == [b, c])
        var resumed = BatchRunState(ids: run.remaining, failurePolicy: .continueQueue)
        resumed.stopAfterCurrent(true)
        #expect(resumed.next() == nil && resumed.remaining == [b, c])
        resumed.stopAfterCurrent(false)
        #expect(resumed.next() == b)
        resumed.finish(.completed)
        #expect(resumed.next() == c)
        resumed.finish(.completed)
        #expect(resumed.remaining.isEmpty && resumed.outcomes[a] == nil)
    }

    @Test func feedbackUsesEquivalentDurationAndRequiresExplicitQualityChoice() throws {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.mp4"), width: 1280, height: 720, fps: 30, duration: 100, bytes: 10000)
        var settings = TranscodeSettings(); settings.trimStart = 25; settings.trimEnd = 75
        let estimate = SizeEstimate(lower: 5500, upper: 6500, sampleSeconds: 2, method: "Test")
        let feedback = try #require(TrialFeedback.make(source: source, settings: settings, estimate: estimate))
        #expect(feedback.lowerRatio == 1.1 && feedback.upperRatio == 1.3)
        #expect(feedback.headline == "体积可能不降反升")
        #expect(settings.crf == 30)
        #expect(TrialFeedback.adjustedCRF(settings, favorQuality: true) == 28)
        #expect(TrialFeedback.adjustedCRF(settings, favorQuality: false) == 32)
        settings.crf = 63
        #expect(TrialFeedback.adjustedCRF(settings, favorQuality: false) == nil)
        settings.crf = 0
        #expect(TrialFeedback.adjustedCRF(settings, favorQuality: true) == nil)
        settings.qualityMode = .bitrate
        #expect(TrialFeedback.adjustedCRF(settings, favorQuality: false) == nil)
    }

    @Test func failureAdviceKeepsSourceChangesSeparateFromOutputVerification() {
        #expect(FailureKind.classify("编码期间源文件已变化，未提交输出") == .source)
        #expect(FailureKind.classify("输出复核失败：字幕编码与计划不符") == .verification)
        #expect(FailureKind.classify("No space left on device") == .storage)
        #expect(FailureKind.classify("Permission denied") == .access)
        #expect(FailureKind.classify("当前 FFmpeg 不包含编码器") == .configuration)
        #expect(FailureKind.classify("unexpected termination") == .other)
    }

    @Test func recommendationUsesOutputGeometryAndAvailableEncoders() {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mov"), width: 3840, height: 2160, fps: 60, duration: 20)
        var settings = TranscodeSettings()
        let original = Planner.recommend(source, settings: settings)
        settings.sizeRule = .limit; settings.longEdge = 1280
        let smaller = Planner.recommend(source, settings: settings)
        #expect(smaller.crf < original.crf && smaller.explanation.contains("1280×720"))
        source.width = 2160; source.height = 3840
        #expect(Planner.recommend(source, settings: settings).crf == smaller.crf)
        source.videoBitRate = 10000
        #expect(Planner.recommend(source, settings: settings).crf == smaller.crf)
        settings.trimStart = 2
        Recommendation.apply(to: &settings, source: source, availableEncoders: ["libx264"])
        #expect(settings.codec == .h264 && settings.trimStart == 2 && settings.longEdge == 1280)
        #expect(settings.crf == 19)
        source.colorTransfer = "smpte2084"; source.colorPrimaries = "bt2020"; source.colorSpace = "bt2020nc"
        Recommendation.apply(to: &settings, source: source, availableEncoders: ["libx264", "libx265"])
        #expect(settings.codec == .hevc && settings.options.hdrMode == .preserve && settings.crf == 21)
        #expect(!settings.options.allowDynamicHDRLoss)
        Recommendation.apply(to: &settings, source: source, availableEncoders: ["libx264"])
        #expect(settings.codec == .av1 && settings.options.hdrMode == .preserve)
    }

    @Test func rollingProgressTracksSlowdownAndIgnoresPausedClock() throws {
        let tracker = EncodingProgressTracker(duration: 100)
        #expect(tracker.update(time: 0, frames: 0, elapsed: 10).eta == nil)
        _ = tracker.update(time: 1, frames: 30, elapsed: 11)
        let fast = tracker.update(time: 5, frames: 150, elapsed: 13)
        #expect(fast.fps == 60 && fast.speed == 2 && fast.eta == 47.5)
        // Wall-clock pause produces no active-time delta.
        #expect(tracker.update(time: 5, frames: 150, elapsed: 13) == fast)
        _ = tracker.update(time: 6, frames: 180, elapsed: 17)
        _ = tracker.update(time: 7, frames: 210, elapsed: 21)
        let slow = tracker.update(time: 8, frames: 240, elapsed: 25)
        let remaining = try #require(slow.eta)
        #expect(remaining > 200)
        #expect(slow.fraction >= fast.fraction)
        #expect(tracker.update(time: .nan, frames: 250, elapsed: 26) == slow)
        let regression = tracker.update(time: 7, frames: 230, elapsed: 26)
        #expect(regression.fraction >= slow.fraction)
    }

    @Test func probeCacheInvalidatesChangedFilesToolsAndExpiredEntries() async {
        let cache = ProbeCache(capacity: 2)
        let url = URL(fileURLWithPath: "/tmp/source.mkv")
        let key = ProbeCache.Key(source: url, probe: URL(fileURLWithPath: "/tmp/ffprobe"), frameMetadata: true)
        let stamp = MediaFileStamp(bytes: 10, modified: Date(timeIntervalSince1970: 1), created: Date(timeIntervalSince1970: 0), inode: 1, device: 1)
        let changed = MediaFileStamp(bytes: 10, modified: stamp.modified, created: stamp.created, inode: 2, device: 1)
        let info = MediaInfo(url: url, width: 1280, height: 720, fps: 30, duration: 10)
        await cache.insert(info, for: key, source: stamp, tool: stamp, now: 0)
        #expect(await cache.value(for: key, source: stamp, tool: stamp, now: 10) == info)
        #expect(await cache.value(for: key, source: changed, tool: stamp, now: 11) == nil)
        await cache.insert(info, for: key, source: stamp, tool: stamp, now: 12)
        #expect(await cache.value(for: key, source: stamp, tool: changed, now: 13) == nil)
        await cache.insert(info, for: key, source: stamp, tool: stamp, now: 20)
        #expect(await cache.value(for: key, source: stamp, tool: stamp, now: 320) == nil)
        await cache.insert(info, for: key, source: stamp, tool: stamp, now: 330)
        let partial = ProbeCache.Key(source: url, probe: key.probe, frameMetadata: false)
        #expect(await cache.value(for: partial, source: stamp, tool: stamp, now: 331) == nil)
        await cache.remove(key)
        #expect(await cache.value(for: key, source: stamp, tool: stamp, now: 331) == nil)
        await cache.insert(info, for: key, source: stamp, tool: stamp, now: 340)
        await cache.insert(info, for: partial, source: stamp, tool: stamp, now: 341)
        let other = ProbeCache.Key(source: URL(fileURLWithPath: "/tmp/other.mkv"), probe: key.probe, frameMetadata: true)
        _ = await cache.value(for: key, source: stamp, tool: stamp, now: 342)
        await cache.insert(info, for: other, source: stamp, tool: stamp, now: 343)
        #expect(await cache.value(for: partial, source: stamp, tool: stamp, now: 344) == nil)
        #expect(await cache.value(for: key, source: stamp, tool: stamp, now: 344) == info)
    }

    @Test func subtitleClippingKeepsCrossingCuesAndClampsBothEnds() throws {
        let srt = "1\r\n00:00:01,000 --> 00:00:04,000\r\nAcross start\r\n\r\n2\r\n00:00:06,000 --> 00:00:09,000\r\nAcross end\r\n\r\n3\r\n00:00:07,000 --> 00:00:08,000\r\nOutside\r\n"
        let clipped = try SubtitleTimeline.clip(srt, ass: false, start: 3, duration: 4)
        #expect(clipped.count == 2)
        #expect(clipped.text.contains("00:00:00,000 --> 00:00:01,000\nAcross start"))
        #expect(clipped.text.contains("00:00:03,000 --> 00:00:04,000\nAcross end"))
        #expect(!clipped.text.contains("Outside"))
        let late = try SubtitleTimeline.clip("1\n00:00:08,000 --> 00:00:09,000\nLate\n", ass: false, start: 3, duration: 10)
        #expect(late.text.contains("00:00:05,000 --> 00:00:06,000"))
        #expect(try SubtitleTimeline.clip(srt, ass: false, start: 20, duration: 2).count == 0)
        #expect(throws: CompressorError.self) { try SubtitleTimeline.clip("1\nwrong --> time\nHello", ass: false, start: 0, duration: 2) }
    }

    @Test func assClippingPreservesStylesAndCommaContainingText() throws {
        let ass = """
        [Script Info]
        ScriptType: v4.00+
        [V4+ Styles]
        Format: Name, Fontname
        Style: Default,Example Font
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:06.00,Default,,0,0,0,,{\\i1}Hello, world
        Dialogue: 0,0:00:10.00,0:00:11.00,Default,,0,0,0,,Outside
        """
        let clipped = try SubtitleTimeline.clip(ass, ass: true, start: 2, duration: 3)
        #expect(clipped.count == 1)
        #expect(clipped.text.contains("Style: Default,Example Font"))
        #expect(clipped.text.contains("0:00:00.00,0:00:03.00,Default,,0,0,0,,{\\i1}Hello, world"))
        #expect(!clipped.text.contains("Outside"))
    }

    @Test func preparedSubtitlesKeepMappingMetadataAndForcedFlags() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mkv"), width: 1280, height: 720, fps: 30, duration: 20,
                               audio: [AudioInfo(codec: "aac"), AudioInfo(codec: "aac")], subtitleCount: 3)
        source.subtitles = [SubtitleInfo(codec: "subrip"), SubtitleInfo(codec: "ass"),
                            SubtitleInfo(codec: "ass", language: "eng", title: "Forced", isForced: true)]
        var settings = TranscodeSettings(); settings.container = .mkv; settings.trimStart = 3; settings.trimEnd = 10
        settings.options.subtitles = .copy; settings.options.defaultSubtitleIndex = 2
        settings.options.audioTracks = .selected; settings.options.selectedAudioIndices = [1]
        var prepared = PreparedSubtitles(); prepared.omitted = [0, 1]
        prepared.inputs[2] = URL(fileURLWithPath: "/tmp/clipped.ass"); prepared.inputOffsets[2] = 5
        let args = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/output.mkv"), preparedSubtitles: prepared)
        let maps = args.indices.filter { args[$0] == "-map" }.map { args[$0 + 1] }
        #expect(maps == ["0:V:0", "0:a:1", "1:s:0"])
        let offset = try #require(args.firstIndex(of: "-itsoffset")); #expect(args[offset + 1] == "5.000000")
        let metadata = try #require(args.firstIndex(of: "-map_metadata:s:s:0")); #expect(args[metadata + 1] == "0:s:s:2")
        let audioMetadata = try #require(args.firstIndex(of: "-map_metadata:s:a:0")); #expect(args[audioMetadata + 1] == "0:s:a:1")
        let disposition = try #require(args.firstIndex(of: "-disposition:s:0"))
        #expect(args[disposition + 1] == "forced+default")
        #expect(args.filter { $0 == "-disposition:s:0" }.count == 1)
        settings.options.defaultSubtitleIndex = -1
        let cleared = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/output.mkv"), preparedSubtitles: prepared)
        let clear = try #require(cleared.firstIndex(of: "-disposition:s:0")); #expect(cleared[clear + 1] == "forced")
    }

    @Test func outputVerificationChecksSelectedTracksAndAllowsLanguageAliases() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mkv"), width: 1280, height: 720, fps: 30, duration: 10,
                               audio: [AudioInfo(codec: "aac"), AudioInfo(codec: "aac", language: "zho", title: "Main")], subtitleCount: 2)
        source.subtitles = [SubtitleInfo(codec: "subrip"), SubtitleInfo(codec: "ass", language: "eng", isForced: true)]
        source.attachments = [AttachmentInfo(filename: "Face.ttf", mimeType: "font/ttf", codec: "ttf")]
        var settings = TranscodeSettings(); settings.container = .mkv
        settings.options.audioTracks = .selected; settings.options.selectedAudioIndices = [1]; settings.options.defaultAudioIndex = 1
        settings.options.subtitles = .copy; settings.options.defaultSubtitleIndex = -1; settings.options.copyFonts = true
        var prepared = PreparedSubtitles(); prepared.omitted = [0]; prepared.inputs[1] = URL(fileURLWithPath: "/tmp/text.ass")
        var output = source
        output.audio = [AudioInfo(codec: "aac", language: "chi", title: "Main", isDefault: true)]
        output.subtitleCount = 1; output.subtitles = [SubtitleInfo(codec: "ass", language: "eng", isForced: true)]
        let notes = try OutputVerification.tracks(source: source, settings: settings, output: output, prepared: prepared)
        #expect(notes.contains(where: { $0.contains("已省略") }))
        output.subtitles?[0].isForced = false
        #expect(throws: CompressorError.self) { try OutputVerification.tracks(source: source, settings: settings, output: output, prepared: prepared) }
        output.subtitles?[0].isForced = true; output.audio[0].title = "Wrong"
        #expect(throws: CompressorError.self) { try OutputVerification.tracks(source: source, settings: settings, output: output, prepared: prepared) }
        output.audio[0].title = "Main"; output.attachments = []
        #expect(throws: CompressorError.self) { try OutputVerification.tracks(source: source, settings: settings, output: output, prepared: prepared) }
    }

    @Test func trackMetadataEditsFollowOutputIndicesAndExplicitClearing() throws {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mkv"), width: 1920, height: 1080, fps: 30, duration: 10,
                               audio: [AudioInfo(codec: "aac"), AudioInfo(codec: "aac")], subtitleCount: 1)
        var settings = TranscodeSettings(); settings.container = .mkv; settings.options.copyMetadata = false
        settings.options.audioTracks = .selected; settings.options.selectedAudioIndices = [1]
        var audio = TrackMetadataEdit(); audio.language = " ENG "; audio.title = "Commentary = director"
        var subtitle = TrackMetadataEdit(); subtitle.clearTitle = true
        settings.options.audioMetadata = [1: audio]; settings.options.subtitles = .copy; settings.options.subtitleMetadata = [0: subtitle]
        let args = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/metadata.mkv"))
        let language = try #require(args.firstIndex(of: "language=eng"))
        #expect(args[language - 1] == "-metadata:s:a:0")
        #expect(args.contains("title=Commentary = director"))
        let clear = try #require(args.firstIndex(of: "title=")); #expect(args[clear - 1] == "-metadata:s:s:0")
        let restored = try JSONDecoder().decode(TranscodeSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.options.audioMetadata == settings.options.audioMetadata)
        let portable = PresetLibrary.portable(settings)
        #expect(portable.options.audioMetadata == nil && portable.options.subtitleMetadata == nil)
        audio.language = "invalid"; settings.options.audioMetadata = [1: audio]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.audioMetadata = [9: TrackMetadataEdit()]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
    }

    @Test func defaultsFollowSourceIndicesAndOnlyFontsAreMapped() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/tracks.mkv"), width: 1920, height: 1080, fps: 30, duration: 10,
                               audio: [AudioInfo(codec: "aac"), AudioInfo(codec: "aac")], subtitleCount: 2)
        source.attachments = [AttachmentInfo(filename: "cover.jpg", mimeType: "image/jpeg"),
                              AttachmentInfo(filename: "Face.ttf", mimeType: "application/x-truetype-font", codec: "ttf")]
        var settings = TranscodeSettings(); settings.container = .mkv; settings.options.copyFonts = true
        settings.options.copyMetadata = false
        settings.options.audioTracks = .selected; settings.options.selectedAudioIndices = [1]; settings.options.defaultAudioIndex = 1
        settings.options.subtitles = .copy; settings.options.defaultSubtitleIndex = -1
        let args = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/fonts.mkv"))
        #expect(args.contains("0:t:1") && !args.contains("0:t:0"))
        #expect(args.contains("filename=Face.ttf") && args.contains("mimetype=application/x-truetype-font"))
        let audio = try #require(args.firstIndex(of: "-disposition:a:0")); #expect(args[audio + 1] == "+default")
        let subtitle = try #require(args.firstIndex(of: "-disposition:s:1")); #expect(args[subtitle + 1] == "-default")
        settings.options.defaultAudioIndex = 0
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.defaultAudioIndex = 1; source.attachments = nil
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        let portable = PresetLibrary.portable(settings)
        #expect(portable.options.defaultAudioIndex == nil && portable.options.defaultSubtitleIndex == nil && portable.options.copyFonts)
        let restored = try JSONDecoder().decode(AdvancedSettings.self, from: JSONEncoder().encode(AdvancedSettings()))
        #expect(!restored.copyFonts && restored.defaultAudioIndex == nil && restored.defaultSubtitleIndex == nil)
    }

    @Test func sizeRatioUsesOriginalAsDenominator() {
        #expect(Display.sizeRatio(input: 1000, output: 250) == "25.0%")
        #expect(Display.sizeRatio(input: 1000, output: 1250) == "125.0%")
        #expect(Display.sizeRatio(input: 0, output: 250) == "—")
    }

    @Test func cadenceNeedsAlternationAndMotionNotJustHalfDuplicates() {
        let alternating = (0..<30).map { $0.isMultiple(of: 2) ? 0.1 : 3.0 }
        #expect(ContentAnalyzer.temporalEvidence(alternating).supportsHalfFPS)
        #expect(!ContentAnalyzer.temporalEvidence(Array(repeating: 0.1, count: 15) + Array(repeating: 3.0, count: 15)).supportsHalfFPS)
        #expect(!ContentAnalyzer.temporalEvidence(Array(repeating: 0.1, count: 30)).supportsHalfFPS)
        #expect(!ContentAnalyzer.temporalEvidence((0..<30).map { $0.isMultiple(of: 2) ? 0.1 : 30.0 }).supportsHalfFPS)
        #expect(!ContentAnalyzer.temporalEvidence([]).supportsHalfFPS)
    }

    @Test func vectorizedFrameDifferencesAndSpatialMeasurementMatchExactMath() throws {
        let frame0 = [UInt8](repeating: 10, count: 16)
        let frame1 = [UInt8](repeating: 10, count: 16)
        let frame2 = (0..<16).map { $0.isMultiple(of: 2) ? UInt8(20) : UInt8(40) }
        let diffs = ContentAnalyzer.frameDifferences(from: Data(frame0 + frame1 + frame2), frameBytes: 16)
        #expect(diffs.count == 2)
        #expect(abs(diffs[0] - 0) < 0.0001)
        #expect(abs(diffs[1] - 20) < 0.0001)
        #expect(ContentAnalyzer.frameDifferences(from: Data(frame0), frameBytes: 16).isEmpty)
        #expect(ContentAnalyzer.frameDifferences(from: Data(), frameBytes: 0).isEmpty)

        let flat = try ContentAnalyzer.spatialMeasurement(data: Data([UInt8](repeating: 100, count: 64)), width: 8, height: 8, phase: 0, step: 2)
        #expect(flat.residual == 0 && flat.contrast == 0)

        var checker = [UInt8](repeating: 0, count: 16)
        for y in 0..<4 {
            for x in 0..<4 {
                checker[y * 4 + x] = (x + y).isMultiple(of: 2) ? 0 : 200
            }
        }
        let checkResult = try ContentAnalyzer.spatialMeasurement(data: Data(checker), width: 4, height: 4, phase: 0, step: 2)
        #expect(abs(checkResult.residual - 100) < 0.0001 && checkResult.contrast == 0)

        var gradient = [UInt8](repeating: 0, count: 4 * 20)
        for y in 0..<20 {
            let value = UInt8(y * 10)
            for x in 0..<4 { gradient[y * 4 + x] = value }
        }
        let gradResult = try ContentAnalyzer.spatialMeasurement(data: Data(gradient), width: 4, height: 20, phase: 0, step: 2)
        #expect(abs(gradResult.residual - 5) < 0.0001 && gradResult.contrast == 160)

        let shortResult = try ContentAnalyzer.spatialMeasurement(data: Data([1, 2, 3]), width: 4, height: 4, phase: 0, step: 2)
        #expect(shortResult.residual == 0 && shortResult.contrast == 0)
    }

    @Test func playbackSyncPolicyHoldsWithinDeadbandNudgesMediumDriftAndResyncsLargeDrift() {
        #expect(PlaybackSyncPolicy.evaluate(followerError: 0) == .hold)
        #expect(PlaybackSyncPolicy.evaluate(followerError: 0.02) == .hold)
        #expect(PlaybackSyncPolicy.evaluate(followerError: -0.025) == .hold)
        #expect(PlaybackSyncPolicy.evaluate(followerError: .nan) == .hold)

        if case .adjustFollowerRate(let slowRate) = PlaybackSyncPolicy.evaluate(followerError: 0.08) {
            #expect(slowRate < 1.0 && slowRate >= 0.94)
        } else {
            Issue.record("Expected follower slow-down rate")
        }
        if case .adjustFollowerRate(let fastRate) = PlaybackSyncPolicy.evaluate(followerError: -0.08) {
            #expect(fastRate > 1.0 && fastRate <= 1.06)
        } else {
            Issue.record("Expected follower speed-up rate")
        }

        #expect(PlaybackSyncPolicy.evaluate(followerError: 0.30) == .resync)
        #expect(PlaybackSyncPolicy.evaluate(followerError: -0.26) == .resync)
    }

    @Test func vp9AndSelectedSubtitlesProduceSpecificArguments() throws {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mkv"), width: 1920, height: 1080, fps: 30, duration: 10, subtitleCount: 3)
        var settings = TranscodeSettings(); settings.codec = .vp9; settings.container = .mkv
        settings.options.subtitles = .selected; settings.options.selectedSubtitleIndices = [2, 0]
        let args = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/vp9.mkv"))
        #expect(args.contains("libvpx-vp9") && args.contains("-cpu-used") && !args.contains("-preset"))
        let bitrate = try #require(args.firstIndex(of: "-b:v")); #expect(args[bitrate + 1] == "0")
        let maps = args.indices.filter { args[$0] == "-map" }.map { args[$0 + 1] }
        #expect(maps == ["0:V:0", "0:s:0", "0:s:2"])
        settings.options.selectedSubtitleIndices = [3]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.selectedSubtitleIndices = [0]; settings.container = .mp4
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.container = .mkv; settings.encoder = .hardware
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        let portable = PresetLibrary.portable(settings)
        #expect(portable.options.subtitles == .copy && portable.options.selectedSubtitleIndices == nil)
    }

    @Test func selectedAudioControlsMappingCompatibilityAndEstimate() throws {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/tracks.mkv"), width: 1920, height: 1080, fps: 30, duration: 10,
                               audio: [AudioInfo(codec: "dts"), AudioInfo(codec: "aac"), AudioInfo(codec: "aac")])
        var settings = TranscodeSettings()
        settings.options.audioTracks = .selected; settings.options.selectedAudioIndices = [2, 1]
        let args = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/audio-output.mp4"))
        let maps = args.indices.filter { args[$0] == "-map" }.map { args[$0 + 1] }
        #expect(maps == ["0:V:0", "0:a:1", "0:a:2"])
        let two = try Planner.resolve(source, settings).expectedBytes
        settings.options.selectedAudioIndices = [1]
        #expect(try Planner.resolve(source, settings).expectedBytes.upperBound < two.upperBound)
        settings.options.selectedAudioIndices = [0]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.selectedAudioIndices = [3]
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.options.selectedAudioIndices = []
        #expect(throws: CompressorError.self) { try Planner.resolve(source, settings) }
        settings.audioMode = .remove
        let silent = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/silent.mp4"))
        #expect(!silent.contains(where: { $0.hasPrefix("0:a:") }))
    }

    @Test func audioSelectionKeepsOldSettingsReadableAndStaysOutOfPresets() throws {
        let old = try JSONEncoder().encode(AdvancedSettings())
        // nil optional fields are absent from the old-format representation.
        let decoded = try JSONDecoder().decode(AdvancedSettings.self, from: old)
        #expect(decoded.selectedAudioIndices == nil)
        #expect(try decoded.audioIndices(count: 2) == [0, 1])
        var settings = TranscodeSettings()
        settings.options.audioTracks = .selected; settings.options.selectedAudioIndices = [1]
        let restored = try JSONDecoder().decode(TranscodeSettings.self, from: JSONEncoder().encode(settings))
        #expect(try restored.options.audioIndices(count: 2) == [1])
        let portable = PresetLibrary.portable(settings)
        #expect(portable.options.audioTracks == .all && portable.options.selectedAudioIndices == nil)
    }

    @Test func completedComparisonKeepsEncodingTimeTrimAndLegacyUnknownOffset() throws {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mp4"), width: 1920, height: 1080, fps: 30, duration: 100)
        let output = MediaInfo(url: URL(fileURLWithPath: "/tmp/output.mp4"), width: 960, height: 540, fps: 15, duration: 20)
        var settings = TranscodeSettings(); settings.trimStart = 12; settings.trimEnd = 32
        let asset = ComparisonAsset(source: source, output: output, sourceStart: settings.trimStart, settings: settings)
        settings.trimStart = 50
        let restored = try JSONDecoder().decode(ComparisonAsset.self, from: JSONEncoder().encode(asset))
        #expect(restored.sourceTime(outputTime: 3) == 15)
        #expect(restored.sourceTime(outputTime: 3, adjustment: -1) == 14)
        #expect(restored.settings?.trimStart == 12)
        #expect(restored.sourceTime(outputTime: 3, adjustment: -100) == 0)
        #expect(restored.sourceTime(outputTime: 1000) < source.duration)
        let legacy = ComparisonAsset(source: source, output: output, sourceStart: nil, settings: nil)
        #expect(legacy.sourceStart == nil && legacy.sourceTime(outputTime: 2, adjustment: 12) == 14)
    }

    @Test func comparisonFramesRespectDisplayGeometryAndBoundDecoding() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/non-square.mkv"), width: 720, height: 576, fps: 25, duration: 10, sar: 16.0 / 15)
        source.rotation = 90
        let tools = EngineTools(ffmpeg: URL(fileURLWithPath: "/ffmpeg"), ffprobe: URL(fileURLWithPath: "/ffprobe"), encoders: [], filters: [])
        let args = try ComparisonFrames.arguments(media: source, time: 2, longEdge: 1280, tools: tools)
        let filter = try #require(args.firstIndex(of: "-vf"))
        #expect(args[filter + 1].contains("scale=576:768:flags=lanczos,setsar=1"))
        #expect(args.contains("-frames:v") && args.contains("png") && args.last == "pipe:1")
        let seek = try #require(args.firstIndex(of: "-ss")), input = try #require(args.firstIndex(of: "-i"))
        #expect(seek < input)
        #expect(throws: CompressorError.self) { try ComparisonFrames.arguments(media: source, time: .nan, longEdge: 1280, tools: tools) }
        source.colorTransfer = "smpte2084"
        #expect(throws: CompressorError.self) { try ComparisonFrames.arguments(media: source, time: 2, longEdge: 1280, tools: tools) }
        var hdrTools = tools; hdrTools.filters = ["zscale", "tonemap"]
        let hdr = try ComparisonFrames.arguments(media: source, time: 2, longEdge: 1280, tools: hdrTools)
        #expect(hdr.contains { $0.contains("tonemap=tonemap=hable") })
    }

    @Test func launchWindowDoesNotBlockPauseAndCancel() {
        let control = EncodingControl()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = DispatchGroup(), buttons = DispatchGroup()
        worker.enter()
        DispatchQueue.global().async {
            defer { worker.leave() }
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sleep"); process.arguments = ["1"]
            defer { control.detach(terminating: process.isRunning) }
            try? control.launch(process) { child in
                entered.signal()
                release.wait() // Deterministically hold the slow launch phase open.
                try child.run()
            }
        }
        let didEnter = entered.wait(timeout: .now() + 2) == .success
        #expect(didEnter)
        if didEnter {
            buttons.enter()
            DispatchQueue.global().async {
                defer { buttons.leave() }
                control.setPaused(true); control.setPaused(false); control.cancel()
            }
            // The old implementation held the state lock inside launch and timed out here.
            #expect(buttons.wait(timeout: .now() + 1) == .success)
        }
        release.signal()
        #expect(worker.wait(timeout: .now() + 3) == .success)
        #expect(buttons.wait(timeout: .now() + 1) == .success)
        #expect(control.isCancelled && !control.isPaused)
    }

    @Test func cancelledGateDoesNotWaitForResume() async throws {
        let control = EncodingControl(); control.setPaused(true); control.cancel()
        do { try await control.waitUntilResumed(); Issue.record("Cancelled gate must fail") }
        catch is CancellationError { }
    }

    @Test func quickSamplingBoundsWorkWithoutChangingQualityArguments() throws {
        let quick = EstimateSampling.quick.windows(duration: 100, fps: 120)
        let full = EstimateSampling.representative.windows(duration: 100, fps: 120)
        #expect(quick.count == 1 && quick.length == 0.5)
        #expect(full.count == 3 && full.length == 4)
        #expect(EstimateSampling.quick.windows(duration: 0.1, fps: 24).length == 0.1)
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/source.mp4"), width: 3840, height: 2160, fps: 60, duration: 100)
        var settings = TranscodeSettings(); settings.crf = 23; settings.preset = "slow"
        let args = try Planner.arguments(source: source, settings: settings, output: URL(fileURLWithPath: "/tmp/sample.mp4"), sampleStart: 50, sampleDuration: 1)
        let crf = try #require(args.firstIndex(of: "-crf")), preset = try #require(args.firstIndex(of: "-preset"))
        #expect(args[crf + 1] == "23.000000" && args[preset + 1] == "4")
    }

    @Test func anamorphicGeometryIncludesDisplayRotationAndCrop() throws {
        var source = MediaInfo(url: URL(fileURLWithPath: "/tmp/pal.mp4"), width: 720, height: 576, fps: 25, duration: 10, sar: 16.0 / 15)
        var settings = TranscodeSettings()
        var plan = try Planner.resolve(source, settings)
        #expect(plan.width == 768 && plan.height == 576)
        source.rotation = 90; settings.cropLeft = 8; settings.cropRight = 8
        settings.sizeRule = .ratio; settings.scale = 0.5
        plan = try Planner.resolve(source, settings)
        #expect(plan.width == 280 && plan.height == 384)
        #expect(plan.filters.first == "scale=576:768:flags=lanczos")
    }

    @Test func recommendationsKeepEditsAndRequireExplicitSampling() {
        let source = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.mkv"), width: 1920, height: 1080, fps: 60, duration: 20, audio: [AudioInfo(codec: "flac")])
        var settings = TranscodeSettings(); settings.codec = .h264; settings.trimStart = 2; settings.cropLeft = 8
        settings.videoFilter = "eq=contrast=1.05"; settings.options.copyMetadata = false
        Recommendation.apply(to: &settings, source: source)
        #expect(settings.codec == .av1 && settings.container == .mkv)
        #expect(settings.trimStart == 2 && settings.cropLeft == 8 && settings.videoFilter == "eq=contrast=1.05")
        #expect(settings.sizeRule == .keep && settings.fpsRule == .keep && !settings.options.copyMetadata)
        let analysis = ContentAnalysis(duplicateFraction: 0.5, spatialResidual: 0, sampledFrames: 100, suggestedFPS: 30, suggestsHalfSize: true, findings: [])
        Recommendation.apply(to: &settings, source: source, analysis: analysis)
        #expect(settings.sizeRule == .ratio && settings.scale == 0.5 && settings.maxFPS == 30)
        #expect(!settings.options.allowDynamicHDRLoss)
    }

    @Test func exportNamingNeverReusesSourceOrExistingFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("中文 ' $(test).mp4")
        try Data("source".utf8).write(to: source)
        let next = ExportNaming.availableURL(source: source, folder: folder, container: .mp4, compressedSuffix: false)
        #expect(next.lastPathComponent == "中文 ' $(test)-2.mp4")
        try Data().write(to: next)
        #expect(ExportNaming.availableURL(source: source, folder: folder, container: .mp4, compressedSuffix: false).lastPathComponent == "中文 ' $(test)-3.mp4")
        #expect(ExportNaming.availableURL(source: source, folder: folder, container: .mkv, compressedSuffix: true).lastPathComponent == "中文 ' $(test)-compressed.mkv")
        #expect(try Data(contentsOf: source) == Data("source".utf8))
    }

    @Test func progressParsesPartialBlocksAndUsesActiveTime() {
        var parser = ProgressParser(); var samples: [(Double, Double)] = []
        parser.consume(Data("frame=100\nout_time_us=2000".utf8)) { samples.append(($0, $1)) }
        #expect(samples.isEmpty)
        parser.consume(Data("000\nprogress=continue\nframe=200\nout_time_us=4000000\nprogress=end\n".utf8)) { samples.append(($0, $1)) }
        #expect(samples.count == 2 && samples[0].0 == 2 && samples[1].1 == 200)
        let stats = EncodingProgress.make(time: 4, frames: 200, elapsed: 2, duration: 10)
        #expect(stats.fps == 100 && stats.speed == 2 && stats.eta == 3 && stats.fraction == 0.4)
    }

    @Test func shortAnamorphicEncodeWithRotation() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_SMOKE"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = folder.appendingPathComponent("base.mp4"), rotated = folder.appendingPathComponent("rotated.mp4")
        _ = try await ProcessRunner.run(tools.ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=240x180:rate=20:duration=0.4", "-vf", "setsar=4/3", "-c:v", "libx264", "-preset", "ultrafast", base.path])
        _ = try await ProcessRunner.run(tools.ffmpeg, ["-v", "error", "-i", base.path, "-c", "copy", "-metadata:s:v:0", "rotate=90", rotated.path])
        for (index, input) in [base, rotated].enumerated() {
            let source = try await Probe.inspect(input, tools: tools)
            #expect(abs(source.sar - 4.0 / 3) < 0.001)
            var settings = TranscodeSettings(); settings.codec = index == 0 ? .av1 : .h264; settings.preset = "fast"
            settings.cropLeft = 4; settings.cropRight = 4; settings.sizeRule = .ratio; settings.scale = 0.5
            let plan = try Planner.resolve(source, settings)
            let result = try await Transcoder.encode(source: source, settings: settings, output: folder.appendingPathComponent("out-\(index).mp4"), tools: tools)
            #expect(result.width == plan.width && result.height == plan.height && result.sar == 1)
            #expect(result.rotation == 0)
        }
    }

    @Test func pauseResumeAndCancelWhilePaused() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_SMOKE"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let args = ["-v", "error", "-re", "-f", "lavfi", "-i", "testsrc2=size=64x64:rate=20", "-t", "2", "-progress", "pipe:1", "-f", "null", "-"]
        let control = EncodingControl()
        let task = Task { try await ProcessRunner.run(tools.ffmpeg, args, control: control) }
        try await Task.sleep(for: .milliseconds(400))
        #expect(control.setPaused(true))
        let elapsed = control.activeSeconds
        try await Task.sleep(for: .milliseconds(350))
        #expect(abs(control.activeSeconds - elapsed) < 0.02)
        #expect(control.setPaused(false))
        let result = try await task.value
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("progress=end"))
        let cancelControl = EncodingControl()
        let cancelled = Task { try await ProcessRunner.run(tools.ffmpeg, args, control: cancelControl) }
        try await Task.sleep(for: .milliseconds(250))
        #expect(cancelControl.setPaused(true))
        cancelled.cancel()
        do { _ = try await cancelled.value; Issue.record("Paused process should cancel") }
        catch is CancellationError { }
    }
}
