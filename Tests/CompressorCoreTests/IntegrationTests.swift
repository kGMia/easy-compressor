import Foundation
import Testing
@testable import CompressorCore

@Suite(.serialized)
struct IntegrationTests {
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
}
