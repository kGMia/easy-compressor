import Foundation
import Testing
@testable import CompressorCore

struct PlannerTests {
    func source(_ w: Int = 3840, _ h: Int = 2160, fps: Double = 60) -> MediaInfo {
        MediaInfo(url: URL(fileURLWithPath: "/tmp/source ' $(test).mp4"), width: w, height: h, fps: fps, duration: 60,
                  bytes: 30_000_000, audio: [AudioInfo(codec: "aac")])
    }
    @Test func adaptiveRulesResolvePerSource() throws {
        var s = TranscodeSettings(); s.sizeRule = .conditional; s.threshold = 1920; s.scale = 0.5
        #expect(try Planner.resolve(source(), s).width == 1920)
        #expect(try Planner.resolve(source(1920, 1080), s).width == 1920)
        #expect(try Planner.resolve(source(1280, 720), s).width == 1280)
        s.sizeRule = .limit; s.longEdge = 1920
        let portrait = try Planner.resolve(source(2160, 3840), s)
        #expect(portrait.width == 1080 && portrait.height == 1920)
        #expect(try Planner.resolve(source(640, 480), s).width == 640)
    }
    @Test func thresholdBoundaryDoesNotForceCFR() throws {
        var s = TranscodeSettings(); s.fpsRule = .limit; s.maxFPS = 30
        #expect(try !Planner.resolve(source(fps: 29.97), s).filters.contains { $0.hasPrefix("fps=") })
        #expect(try Planner.resolve(source(), s).fps == 30)
    }
    @Test func rotationCropAndTrim() throws {
        var s = TranscodeSettings(); s.cropLeft = 40; s.cropRight = 40; s.rotation = .clockwise
        s.sizeRule = .ratio; s.scale = 0.5; s.trimStart = 3; s.trimEnd = 12
        let plan = try Planner.resolve(source(1920, 1080), s)
        #expect(plan.width == 540 && plan.height == 920 && plan.duration == 9)
        #expect(plan.filters.first == "crop=1840:1080:40:0")
    }
    @Test func invalidSettingsFailBeforeExecution() {
        var s = TranscodeSettings(); s.trimStart = 60
        #expect(throws: CompressorError.self) { try Planner.resolve(source(), s) }
        s = TranscodeSettings(); s.cropLeft = 3
        #expect(throws: CompressorError.self) { try Planner.resolve(source(), s) }
        s = TranscodeSettings(); s.audioFilter = "volume=0.5"
        #expect(throws: CompressorError.self) { try Planner.resolve(source(), s) }
        s = TranscodeSettings(); s.scale = .nan
        #expect(throws: CompressorError.self) { try Planner.resolve(source(), s) }
        s = TranscodeSettings(); s.videoFilter = "[0:v]null[out]"
        #expect(throws: CompressorError.self) { try Planner.resolve(source(), s) }
    }
    @Test func commandUsesArgumentBoundariesAndProtectsSource() throws {
        let media = source(); var s = TranscodeSettings(); s.codec = .h264
        let args = try Planner.arguments(source: media, settings: s, output: URL(fileURLWithPath: "/tmp/new.mp4"))
        #expect(args.contains(media.url.path)); #expect(args.contains("-n")); #expect(!args.contains("-y"))
        #expect(!args.contains("-r")); #expect(args.contains("copy"))
        #expect(throws: CompressorError.self) { try Planner.arguments(source: media, settings: s, output: media.url) }
    }
    @Test func probeHandlesRotationAudioAndMissingBitrate() throws {
        let json = #"{"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080,"avg_frame_rate":"30000/1001","r_frame_rate":"30/1","side_data_list":[{"rotation":90}]},{"codec_type":"audio","codec_name":"aac","channels":2,"sample_rate":"48000"}],"format":{"duration":"10.5","size":"1000"}}"#
        let p = try Probe.decode(Data(json.utf8), url: URL(fileURLWithPath: "/nonexistent/video.mp4"))
        #expect(p.displayWidth == 1080 && p.displayHeight == 1920)
        #expect(abs(p.fps - 29.97) < 0.01 && p.duration == 10.5)
        #expect(p.audio.count == 1 && p.audio[0].bitRate == 0)
    }
    @Test func incompleteHDRAndInvalidSARAreBlocked() {
        var media = source(); media.colorTransfer = "smpte2084"
        #expect(throws: CompressorError.self) { try Planner.resolve(media, TranscodeSettings()) }
        media.colorTransfer = "bt709"; media.sar = -1
        #expect(throws: CompressorError.self) { try Planner.resolve(media, TranscodeSettings()) }
    }
    @Test func hardwareSupportsQualityAndBitrateModes() throws {
        var s = TranscodeSettings(); s.codec = .hevc; s.encoder = .hardware
        let qualityArgs = try Planner.arguments(source: source(), settings: s, output: URL(fileURLWithPath: "/tmp/out.mp4"))
        #expect(qualityArgs.contains("-q:v") && qualityArgs.contains("65") && !qualityArgs.contains("-crf") && !qualityArgs.contains("-b:v"))
        s.qualityMode = .bitrate
        let bitrateArgs = try Planner.arguments(source: source(), settings: s, output: URL(fileURLWithPath: "/tmp/out.mp4"))
        #expect(bitrateArgs.contains("-b:v") && !bitrateArgs.contains("-crf") && !bitrateArgs.contains("-q:v"))
        s.codec = .av1
        #expect(throws: CompressorError.self) { try Planner.resolve(source(), s) }
    }
    @Test func customFilterBlocksFileIOAndCommandInjection() throws {
        var s = TranscodeSettings(); s.videoFilter = "eq=contrast=1.05,unsharp=5:5:0.8"
        #expect(try Planner.resolve(source(), s).filters.last == "eq=contrast=1.05,unsharp=5:5:0.8")
        for dangerous in ["movie=/etc/passwd", "amovie=/tmp/a.wav", "sendcmd=c=0.0", "drawtext=textfile=/etc/passwd", "scale=640:360,zmq=b=tcp\\://127.0.0.1\\:5555"] {
            var bad = TranscodeSettings(); bad.videoFilter = dangerous
            #expect(throws: CompressorError.self) { try Planner.resolve(source(), bad) }
        }
    }
    @Test func commitPartialRenamesOnCollisionInsteadOfLosingOutput() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compressor-commit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceURL = folder.appendingPathComponent("clip.mp4")
        let requested = folder.appendingPathComponent("clip-compressed.mp4")
        let partial = folder.appendingPathComponent(".temp.partial.mp4")
        try Data("source".utf8).write(to: sourceURL)
        try Data("occupied".utf8).write(to: requested)
        try Data("encoded".utf8).write(to: partial)
        let committed = try Transcoder.commitPartial(partial, to: requested, source: sourceURL, container: .mp4)
        #expect(committed.renamed)
        #expect(committed.url != requested && committed.url != sourceURL)
        #expect(try Data(contentsOf: committed.url) == Data("encoded".utf8))
        #expect(try Data(contentsOf: requested) == Data("occupied".utf8))
    }
    @Test func previewCompatibilityDetectsUnsupportedContainersAndCodecs() {
        let mp4 = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.mp4"), width: 1920, height: 1080, fps: 30, duration: 10, videoCodec: "h264", pixelFormat: "yuv420p")
        #expect(!PreviewCompatibility.diagnose(mp4).prefersEngineFallback)
        let mkv = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.mkv"), width: 1920, height: 1080, fps: 30, duration: 10, videoCodec: "hevc", pixelFormat: "yuv420p10le")
        #expect(PreviewCompatibility.diagnose(mkv).prefersEngineFallback && PreviewCompatibility.diagnose(mkv).reason != nil)
        let vp9 = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.mp4"), width: 1920, height: 1080, fps: 30, duration: 10, videoCodec: "vp9", pixelFormat: "yuv420p")
        #expect(PreviewCompatibility.diagnose(vp9).prefersEngineFallback)
        let h264Ten = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.mp4"), width: 1920, height: 1080, fps: 30, duration: 10, videoCodec: "h264", pixelFormat: "yuv420p10le")
        #expect(PreviewCompatibility.diagnose(h264Ten).prefersEngineFallback)
    }
    @Test func encodingSpeedRoundTripsWithPresetString() {
        var s = TranscodeSettings()
        #expect(s.speed == .medium && s.preset == "medium")
        s.speed = .slow
        #expect(s.preset == "slow" && s.speed == .slow)
        s.preset = "fast"
        #expect(s.speed == .fast)
    }
    @Test func hardwareDecodingCapabilityAndArgumentPlacement() throws {
        let hw = EngineTools.parseHwaccels("Hardware acceleration methods:\nvideotoolbox\nvulkan\n")
        #expect(hw == ["videotoolbox", "vulkan"])
        var s = TranscodeSettings(); s.codec = .hevc; s.encoder = .hardware; s.options.encoding.useHardwareDecoding = true
        let toolsMissingHW = EngineTools(ffmpeg: URL(fileURLWithPath: "/ffmpeg"), ffprobe: URL(fileURLWithPath: "/ffprobe"),
                                         encoders: ["hevc_videotoolbox"], filters: [], hwaccels: [],
                                         encoderOptions: ["hevc_videotoolbox": ["q:v"]])
        #expect(throws: CompressorError.self) { try toolsMissingHW.validate(s) }
        var toolsWithHW = toolsMissingHW; toolsWithHW.hwaccels = ["videotoolbox"]
        try toolsWithHW.validate(s)
        let args = try Planner.arguments(source: source(), settings: s, output: URL(fileURLWithPath: "/tmp/hw.mp4"), useHardwareDecoding: true)
        let hwIndex = try #require(args.firstIndex(of: "-hwaccel")), inputIndex = try #require(args.firstIndex(of: "-i"))
        #expect(args[hwIndex + 1] == "videotoolbox" && hwIndex < inputIndex)
    }
}
