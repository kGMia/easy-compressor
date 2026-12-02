import Foundation

public enum HardwareEncodingStrategy: String, Codable, CaseIterable, Sendable {
    case automatic = "跟随系统", quality = "质量优先", speed = "速度优先", efficient = "节能"

    public var arguments: [String] {
        guard self != .automatic else { return [] }
        return ["-realtime", "0", "-prio_speed", self == .speed ? "1" : "0",
                "-power_efficient", self == .efficient ? "1" : "0"]
    }
    public var requiredOptions: Set<String> {
        self == .automatic ? [] : ["realtime", "prio_speed", "power_efficient"]
    }
}

/// Stored inside optional envelopes so queues and presets written before these controls remain readable.
public struct EncodingControls: Codable, Sendable, Equatable {
    public var bFrames = -1
    public var referenceFrames = 0
    public var bufferSeconds: Double = 2
    public var speedOverride = -1
    // Optional storage preserves decoding of existing nonempty controls envelopes.
    public var hardwarePolicy: HardwareEncodingStrategy?
    public var hardwareDecoding: Bool?
    public var hardwareStrategy: HardwareEncodingStrategy {
        get { hardwarePolicy ?? .automatic }
        set { hardwarePolicy = newValue == .automatic ? nil : newValue }
    }
    public var useHardwareDecoding: Bool {
        get { hardwareDecoding ?? false }
        set { hardwareDecoding = newValue ? true : nil }
    }
    public init() {}

    public func validate() throws {
        guard (-1...8).contains(bFrames), (0...6).contains(referenceFrames),
              bufferSeconds.isFinite, (0.5...10).contains(bufferSeconds), (-1...8).contains(speedOverride) else {
            throw CompressorError.invalid("编码控制超出范围：B 帧 -1–8、参考帧 0–6、缓冲 0.5–10 秒、速度 -1–8。")
        }
    }
}

public struct FilterControls: Codable, Sendable, Equatable {
    public var mirrorHorizontal = false
    public var mirrorVertical = false
    public var sharpen: Double = 0
    public var deband = false
    public var grayscale = false
    public var highpassHz = 0
    public var lowpassHz = 0
    public init() {}
    public var editsDetail: Bool { sharpen > 0 || deband || grayscale }
    public var editsAudio: Bool { highpassHz > 0 || lowpassHz > 0 }
    public func validate() throws {
        guard sharpen.isFinite, (0...1.5).contains(sharpen), (0...20000).contains(highpassHz),
              (0...20000).contains(lowpassHz), highpassHz == 0 || lowpassHz == 0 || highpassHz < lowpassHz else {
            throw CompressorError.invalid("锐化范围为 0–1.5；高低通截止频率为 0–20000 Hz，0 关闭，同时启用时高通须低于低通。")
        }
    }
    public var videoFilters: [String] {
        var result: [String] = []
        if mirrorHorizontal { result.append("hflip") }
        if mirrorVertical { result.append("vflip") }
        if deband { result.append("deband=1thr=0.015:2thr=0.015:3thr=0.015:range=16") }
        if sharpen > 0 { result.append("unsharp=5:5:\(Planner.decimal(sharpen)):5:5:0") }
        if grayscale { result.append("hue=s=0") }
        return result
    }
    public var audioFilters: [String] {
        var result: [String] = []
        if highpassHz > 0 { result.append("highpass=f=\(highpassHz):p=2") }
        if lowpassHz > 0 { result.append("lowpass=f=\(lowpassHz):p=2") }
        return result
    }
    public var requiredFilters: Set<String> {
        Set((videoFilters + audioFilters).map { String($0.prefix(while: { $0 != "=" })) })
    }
}
