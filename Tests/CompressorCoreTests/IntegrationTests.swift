import Foundation
import Testing
@testable import CompressorCore

@Suite(.serialized)
struct IntegrationTests {
    private func verifyTrackTiming(_ output: MediaInfo, tools: EngineTools) async throws {
        func timing(_ stream: String) async throws -> VideoPacketSummary {
            let probe = try await ProcessRunner.run(tools.ffprobe, [
                "-v", "error", "-select_streams", stream, "-show_packets",
                "-show_entries", "packet=pts_time,dts_time,duration_time", "-of", "compact", output.url.path
            ])
            return try await OutputVerification.summarizeVideoPackets(probe.stdout)
        }
        let video = try await timing("V:0")
        let audio = try await timing("a:0")
        #expect(video.nonMonotonicDTSCount == 0 && audio.nonMonotonicDTSCount == 0)
        let videoStart = try #require(video.firstPTS)
        let audioStart = try #require(audio.firstPTS)
        let videoSpan = try #require(video.duration)
        let audioSpan = try #require(audio.duration)
        #expect(abs(videoStart - audioStart) < 0.12)
        #expect(abs((videoStart + videoSpan) - (audioStart + audioSpan)) < 0.15)
        #expect((video.maxPTSGap ?? 1) < 0.15)
    }

    @Test func segmentedTrialAndExportAtFractionalFrameRate() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_INTEGRATION"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-seam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("source.mp4")
        _ = try await ProcessRunner.run(tools.ffmpeg, [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30000/1001:duration=6",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=6",
            "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", input.path
        ])
        let source = try await Probe.inspect(input, tools: tools)
        var settings = TranscodeSettings()
        settings.codec = .h264
        settings.audioMode = .aac
        settings.trimStart = 0.5
        settings.trimEnd = 5.5
        settings.options.qualitySegments = [QualitySegment(start: 2.5, end: 3.5, crf: 18)]
        let estimate = try await Transcoder.estimate(source: source, settings: settings, tools: tools, previewDirectory: folder)
        let sample = try #require(estimate.previews.first)
        #expect(sample.sourceStart == 2.5 && sample.settings?.crf == 18)
        #expect(estimate.sampleSeconds == 1 && abs(sample.output.duration - 1) < 0.1)
        let output = try await Transcoder.encode(source: source, settings: settings,
                                                 output: folder.appendingPathComponent("result.mp4"), tools: tools)
        #expect(output.audio.count == 1 && abs(output.duration - 5) < 0.1)
        try await verifyTrackTiming(output, tools: tools)
        // Container duration alone can hide a truncated video when the continuous audio is intact.
        let frames = try await ProcessRunner.run(tools.ffprobe, [
            "-v", "error", "-select_streams", "v:0", "-count_frames", "-show_entries", "stream=nb_read_frames",
            "-of", "default=noprint_wrappers=1:nokey=1", output.url.path
        ])
        let count = try #require(Int(String(decoding: frames.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(abs(count - 150) <= 2)
    }

    @Test func segmentedExportAt23976AndVFRMaintainsSyncAndTimestamps() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_INTEGRATION"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-p0-seam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // 1. 23.976 fps (24000/1001) segmented export with trim and audio
        let input23976 = folder.appendingPathComponent("source-23976.mp4")
        _ = try await ProcessRunner.run(tools.ffmpeg, [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24000/1001:duration=6",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=6",
            "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", input23976.path
        ])
        let source23976 = try await Probe.inspect(input23976, tools: tools)
        var settings23976 = TranscodeSettings()
        settings23976.codec = .h264
        settings23976.audioMode = .aac
        settings23976.trimStart = 0.5
        settings23976.trimEnd = 5.5
        settings23976.options.qualitySegments = [QualitySegment(start: 2.0, end: 4.0, crf: 20)]
        let out23976 = try await Transcoder.encode(source: source23976, settings: settings23976,
                                                   output: folder.appendingPathComponent("out-23976.mp4"), tools: tools)
        #expect(out23976.audio.count == 1 && abs(out23976.duration - 5.0) < 0.15)
        try await verifyTrackTiming(out23976, tools: tools)

        // 2. Synthetic VFR (24 fps + 60 fps MKV) segmented export
        let partA = folder.appendingPathComponent("vfr-a.mkv")
        let partB = folder.appendingPathComponent("vfr-b.mkv")
        let vfrInput = folder.appendingPathComponent("source-vfr.mkv")
        _ = try await ProcessRunner.run(tools.ffmpeg, [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=3",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=3",
            "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", partA.path
        ])
        _ = try await ProcessRunner.run(tools.ffmpeg, [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=60:duration=3",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=3",
            "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", partB.path
        ])
        let vfrList = folder.appendingPathComponent("vfr-list.txt")
        try Data("file '\(partA.path)'\nfile '\(partB.path)'\n".utf8).write(to: vfrList)
        _ = try await ProcessRunner.run(tools.ffmpeg, [
            "-v", "error", "-nostdin", "-f", "concat", "-safe", "0", "-i", vfrList.path, "-c", "copy", vfrInput.path
        ])
        let sourceVFR = try await Probe.inspect(vfrInput, tools: tools)
        var settingsVFR = TranscodeSettings()
        settingsVFR.codec = .h264
        settingsVFR.container = .mkv
        settingsVFR.audioMode = .aac
        settingsVFR.options.qualitySegments = [QualitySegment(start: 2.0, end: 4.0, crf: 22)]
        let outVFR = try await Transcoder.encode(source: sourceVFR, settings: settingsVFR,
                                                 output: folder.appendingPathComponent("out-vfr.mkv"), tools: tools)
        #expect(outVFR.audio.count == 1 && abs(outVFR.duration - 6.0) < 0.25)
        try await verifyTrackTiming(outVFR, tools: tools)
    }

    @Test func realEncodeProbeEstimateAndAnalysis() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_INTEGRATION"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("test ' $().mp4")
        _ = try await ProcessRunner.run(tools.ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-shortest", input.path])
        let media = try await Probe.inspect(input, tools: tools)
        #expect(media.width == 640 && media.height == 360 && media.audio.count == 1)
        var s = TranscodeSettings(); s.codec = .h264; s.preset = "fast"; s.sizeRule = .ratio; s.scale = 0.5
        s.fpsRule = .limit; s.maxFPS = 15; s.trimStart = 0.5; s.trimEnd = 2.5; s.audioMode = .aac
        s.audioFilter = "volume=0.5"; s.videoFilter = "eq=contrast=1.05"
        let output = folder.appendingPathComponent("output.mp4")
        let result = try await Transcoder.encode(source: media, settings: s, output: output, tools: tools)
        #expect(result.width == 320 && result.height == 180 && abs(result.fps - 15) < 0.1)
        #expect(abs(result.duration - 2) < 0.2 && result.audio.first?.codec == "aac")
        #expect(result.bytes > 0)
        await #expect(throws: CompressorError.self) { try await Transcoder.encode(source: media, settings: s, output: output, tools: tools) }
        let estimate = try await Transcoder.estimate(source: media, settings: s, tools: tools)
        #expect(estimate.lower > 0 && estimate.upper > estimate.lower)
        let analysis = try await ContentAnalyzer.analyze(media, tools: tools)
        #expect(analysis.sampledFrames > 20 && analysis.duplicateFraction < 0.9)
        s.audioMode = .remove; s.audioFilter = ""; s.container = .mkv; s.codec = .hevc; s.videoFilter = ""; s.rotation = .clockwise
        let hevc = try await Transcoder.encode(source: media, settings: s, output: folder.appendingPathComponent("hevc.mkv"), tools: tools)
        #expect(hevc.videoCodec == "hevc" && hevc.audio.isEmpty && hevc.width == 180 && hevc.height == 320)
        s.codec = .av1; s.preset = "fast"
        let av1 = try await Transcoder.encode(source: media, settings: s, output: folder.appendingPathComponent("av1.mkv"), tools: tools)
        #expect(av1.videoCodec == "av1" && av1.audio.isEmpty)
        let originalBytes = try Data(contentsOf: input)
        s.codec = .h264; s.preset = "slow"; s.videoFilter = "minterpolate=fps=120"
        let cancelSettings = s
        let cancelledOutput = folder.appendingPathComponent("cancelled.mp4")
        let cancellation = Task { try await Transcoder.encode(source: media, settings: cancelSettings, output: cancelledOutput, tools: tools) }
        try await Task.sleep(for: .milliseconds(150)); cancellation.cancel()
        do { _ = try await cancellation.value; Issue.record("Expected encode cancellation") } catch is CancellationError { }
        #expect(!FileManager.default.fileExists(atPath: cancelledOutput.path))
        #expect(try !FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.contains(".partial.") })
        #expect(try Data(contentsOf: input) == originalBytes)
    }
    @Test func cancellationStopsProcess() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_INTEGRATION"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let task = Task { try await ProcessRunner.run(tools.ffmpeg, ["-v", "error", "-re", "-f", "lavfi", "-i", "testsrc2=size=64x64:rate=30", "-t", "60", "-f", "null", "-"]) }
        try await Task.sleep(for: .milliseconds(250)); task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled process unexpectedly succeeded") }
        catch is CancellationError { }
    }
    @Test func repeatedFramesAreSuggestedButStaticSceneIsNot() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_INTEGRATION"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-cadence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, filter) in [("moving", "testsrc2=size=640x360:rate=24:duration=5"), ("static", "color=black:size=640x360:rate=24:duration=5")] {
            let input = folder.appendingPathComponent(name + ".mp4")
            _ = try await ProcessRunner.run(tools.ffmpeg, ["-v", "error", "-f", "lavfi", "-i", filter, "-vf", "fps=48", "-c:v", "libx264", "-crf", "16", input.path])
            let media = try await Probe.inspect(input, tools: tools)
            let analysis = try await ContentAnalyzer.analyze(media, tools: tools)
            if name == "moving" { #expect(analysis.suggestedFPS == 24) }
            else { #expect(analysis.suggestedFPS == nil && analysis.duplicateFraction > 0.95) }
        }
    }

    @Test func hardwareAndSoftwareBenchmarkMatrix() async throws {
        guard ProcessInfo.processInfo.environment["COMPRESSOR_BENCHMARK"] == "1" else { return }
        let tools = try await EngineTools.discover()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-bench-suite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let sourceURL: URL
        if let customPath = ProcessInfo.processInfo.environment["COMPRESSOR_BENCHMARK_INPUT"], !customPath.isEmpty {
            sourceURL = URL(fileURLWithPath: customPath)
        } else {
            let synthetic = folder.appendingPathComponent("bench-1080p.mp4")
            _ = try await ProcessRunner.run(tools.ffmpeg, [
                "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=4",
                "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=4",
                "-c:v", "libx264", "-preset", "fast", "-crf", "16", "-c:a", "aac", synthetic.path
            ])
            sourceURL = synthetic
        }

        let source = try await Probe.inspect(sourceURL, tools: tools)
        var base = TranscodeSettings()
        base.audioMode = .remove
        base.container = .mp4
        let cases = BenchmarkCase.m5ProMatrix(base: base)
        let report = try await EncodingBenchmark.run(source: source, cases: cases, tools: tools, measureQuality: true)
        print("\n" + report.markdownSummary() + "\n")
        #expect(report.results.count == cases.count)
        #expect(report.results.contains { $0.error == nil && $0.outputBytes > 0 })
    }
}
