import Foundation
import Testing
@testable import CompressorCore

// Focused checks for the new paths, provided for the user's own test run.
struct ColorPlanTests {
    var hdr: MediaInfo {
        MediaInfo(url: URL(fileURLWithPath: "/tmp/hdr.mp4"), width: 3840, height: 2160, fps: 30, duration: 10,
                  pixelFormat: "yuv420p10le", colorTransfer: "smpte2084", colorPrimaries: "bt2020", colorSpace: "bt2020nc")
    }
    @Test func preservesHDRTagsAndTenBit() throws {
        var media = hdr; var metadata = HDRMetadata()
        metadata.masteringDisplay = "G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)"
        metadata.maxCLL = 1000; metadata.maxFALL = 400; media.hdrMetadata = metadata
        var settings = TranscodeSettings(); settings.codec = .hevc
        let plan = try Planner.resolve(media, settings)
        let args = try Planner.arguments(source: media, settings: settings, output: URL(fileURLWithPath: "/tmp/result.mp4"))
        #expect(plan.bitDepth == 10 && plan.dynamicRange == "HDR10 / PQ")
        #expect(args.contains("yuv420p10le") && args.contains("main10") && args.contains("smpte2084"))
        #expect(args.contains { $0.contains("max-cll=1000,400") && $0.contains("master-display=") })
    }
    @Test func toneMapProducesSDRAndDeletesHDRMetadata() throws {
        var s = TranscodeSettings(); s.options.hdrMode = .sdr
        let plan = try Planner.resolve(hdr, s)
        #expect(plan.bitDepth == 8 && plan.dynamicRange == "SDR")
        #expect(plan.filters.contains { $0.hasPrefix("zscale=t=linear") })
        #expect(plan.filters.contains("sidedata=mode=delete:type=MASTERING_DISPLAY_METADATA"))
    }
    @Test func incompatibleDepthAndDynamicMetadataNeedExplicitChoice() {
        var s = TranscodeSettings(); s.options.bitDepth = .eight
        #expect(throws: CompressorError.self) { try Planner.resolve(hdr, s) }
        s = TranscodeSettings(); var media = hdr; var metadata = HDRMetadata(); metadata.hasHDR10Plus = true; media.hdrMetadata = metadata
        #expect(throws: CompressorError.self) { try Planner.resolve(media, s) }
    }
    @Test func oldSettingsDecodeWithDefaults() throws {
        let data = try JSONEncoder().encode(TranscodeSettings())
        let restored = try JSONDecoder().decode(TranscodeSettings.self, from: data)
        #expect(restored.advanced == nil && restored.options.bitDepth == .auto)
    }
    @Test func defaultsUseAV1AndPreserveMetadata() throws {
        let settings = TranscodeSettings()
        #expect(settings.codec == .av1 && settings.crf == 30)
        #expect(settings.options.copyMetadata && settings.options.copyChapters)
        let args = try Planner.arguments(source: hdr, settings: settings, output: URL(fileURLWithPath: "/tmp/av1.mp4"))
        #expect(args.contains("libsvtav1") && args.contains("-svtav1-params"))
        #expect(args.contains("+faststart+use_metadata_tags"))
    }
}
