import Foundation
import Testing
@testable import CompressorCore

struct PresetLibraryTests {
    @Test func legacyLibraryMigratesWithoutChangingIdentity() throws {
        let original = SavedPreset(name: "旧版", settings: TranscodeSettings())
        let data = try JSONEncoder().encode([original])
        var objects = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        objects[0].removeValue(forKey: "revision"); objects[0].removeValue(forKey: "modifiedAt")
        objects[0].removeValue(forKey: "history")
        let migrated = try PresetLibrary.decode(JSONSerialization.data(withJSONObject: objects))
        #expect(migrated.first?.id == original.id && migrated.first?.revision == 1)
        #expect(migrated.first?.settings == original.settings)
        #expect(try PresetLibrary.decode(PresetLibrary.encode(migrated)) == migrated)
    }

    @Test func futureSchemasFailBeforeTryingToDecodeSettings() throws {
        let data = Data(#"{"format":"easycompressor.presets","schemaVersion":999,"presets":[{"unknown":true}]}"#.utf8)
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(data) }
    }

    @Test func importedEditsAndHDRConsentCannotTravelBetweenFiles() throws {
        var preset = SavedPreset(name: "不携带剪辑", settings: TranscodeSettings())
        preset.settings.trimStart = 5; preset.settings.cropLeft = 16; preset.settings.rotation = .half
        preset.settings.options.allowDynamicHDRLoss = true
        // Model decoding must sanitize legacy and hand-edited files, not just files exported by us.
        let imported = try #require(PresetLibrary.decode(JSONEncoder().encode([preset])).first)
        #expect(imported.settings.trimStart == 0 && imported.settings.cropLeft == 0 && imported.settings.rotation == .none)
        #expect(!imported.settings.options.allowDynamicHDRLoss)
        var target = TranscodeSettings(); target.trimStart = 2; target.cropTop = 8
        PresetScope.all.apply(imported, to: &target)
        #expect(target.trimStart == 2 && target.cropTop == 8 && !target.options.allowDynamicHDRLoss)
    }

    @Test func geometryScopeKeepsEachTargetsEncodingAndFilters() {
        var rules = TranscodeSettings(); rules.sizeRule = .conditional; rules.threshold = 1920
        rules.scale = 0.5; rules.fpsRule = .limit; rules.maxFPS = 30
        let preset = SavedPreset(name: "高分辨率减半", settings: rules)
        var target = TranscodeSettings(); target.codec = .hevc; target.crf = 20; target.videoFilter = "eq=contrast=1.1"
        PresetScope.geometry.apply(preset, to: &target)
        #expect(target.codec == .hevc && target.crf == 20 && target.videoFilter == "eq=contrast=1.1")
        #expect(target.sizeRule == .conditional && target.scale == 0.5 && target.maxFPS == 30)
    }

    @Test func namesAndInvalidImportsAreHandledWithoutSilentReplacement() throws {
        let original = SavedPreset(name: "Archive", settings: TranscodeSettings())
        #expect(PresetLibrary.uniqueName("archive", in: [original]) == "archive (2)")
        #expect(throws: CompressorError.self) { try PresetLibrary.encode([original, original]) }
        var invalid = original; invalid.settings.scale = 200
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(JSONEncoder().encode([invalid])) }
    }

    @Test func versionOneKeepsItsRevisionWithoutInventingHistory() throws {
        var original = SavedPreset(name: "格式 1", settings: TranscodeSettings()); original.revision = 7
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object.removeValue(forKey: "history")
        let data = try JSONSerialization.data(withJSONObject: ["format": "easycompressor.presets", "schemaVersion": 1, "presets": [object]])
        var migrated = try #require(PresetLibrary.decode(data).first)
        #expect(migrated == original && migrated.history.isEmpty)
        var next = migrated.settings; next.codec = .hevc
        try migrated.update(settings: next)
        #expect(migrated.revision == 8 && migrated.history.map(\.revision) == [7])
        #expect(try PresetLibrary.decode(PresetLibrary.encode([migrated])) == [migrated])
    }

    @Test func persistedHistoryRestoresAsANewRecoverableRevision() throws {
        var preset = SavedPreset(name: "存档", settings: TranscodeSettings())
        let original = preset.settings
        var next = original; next.crf = 22; next.options.bitDepth = .ten; next.options.copyMetadata = false
        try preset.update(settings: next)
        var reloaded = try #require(PresetLibrary.decode(PresetLibrary.encode([preset])).first)
        let changes = PresetParameterChange.compare(current: reloaded.settings, historical: original)
        #expect(Set(changes.map(\.label)) == ["CRF", "位深", "保留元数据"])
        #expect(changes.first { $0.label == "CRF" }?.current == "22.0")
        try reloaded.restore(revision: 1)
        #expect(reloaded.id == preset.id && reloaded.name == preset.name)
        #expect(reloaded.revision == 3 && reloaded.settings == original)
        #expect(reloaded.history.map(\.revision) == [1, 2])
        try reloaded.restore(revision: 2)
        #expect(reloaded.revision == 4 && reloaded.settings == PresetLibrary.portable(next))
        #expect(try PresetLibrary.decode(PresetLibrary.encode([reloaded])) == [reloaded])
    }

    @Test func unchangedOrFileSpecificEditsDoNotCreateRevisions() throws {
        var preset = SavedPreset(name: "可复用规则", settings: TranscodeSettings())
        let before = preset
        var next = preset.settings; next.trimStart = 8; next.cropTop = 2; next.rotation = .half
        next.options.allowDynamicHDRLoss = true
        #expect(try preset.update(settings: next) == false)
        #expect(preset == before)
        #expect(PresetParameterChange.compare(current: before.settings, historical: next).isEmpty)
        #expect(throws: CompressorError.self) { try preset.restore(revision: 99) }
        #expect(preset == before)
    }

    @Test func historyRetainsMostRecentRevisionsAndRejectsOverflow() throws {
        var preset = SavedPreset(name: "有限历史", settings: TranscodeSettings())
        for i in 1...25 {
            var next = preset.settings; next.videoKbps = 2500 + i
            try preset.update(settings: next)
        }
        #expect(preset.revision == 26 && preset.history.count == PresetLibrary.maximumHistory)
        #expect(preset.history.first?.revision == 6 && preset.history.last?.revision == 25)
        #expect(try PresetLibrary.decode(PresetLibrary.encode([preset])) == [preset])
        preset.revision = 1_000_000
        let before = preset
        var next = preset.settings; next.crf = 20
        #expect(throws: CompressorError.self) { try preset.update(settings: next) }
        #expect(preset == before)
    }

    @Test func historyImportsValidateEverySnapshotAndStripFileSpecificState() throws {
        var preset = SavedPreset(name: "历史校验", settings: TranscodeSettings())
        var next = preset.settings; next.crf = 20
        try preset.update(settings: next)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(preset)) as? [String: Any])
        var history = try #require(object["history"] as? [[String: Any]])
        var settings = try #require(history[0]["settings"] as? [String: Any])
        settings["trimStart"] = 15; settings["cropLeft"] = 8
        var advanced = try #require(settings["advanced"] as? [String: Any]); advanced["allowDynamicHDRLoss"] = true
        settings["advanced"] = advanced; history[0]["settings"] = settings; object["history"] = history
        let clean = try #require(PresetLibrary.decode(JSONSerialization.data(withJSONObject: [object])).first)
        #expect(clean.history.first?.settings.trimStart == 0 && clean.history.first?.settings.cropLeft == 0)
        #expect(clean.history.first?.settings.options.allowDynamicHDRLoss == false)
        settings["crf"] = 999; history[0]["settings"] = settings; object["history"] = history
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(JSONSerialization.data(withJSONObject: [object])) }
        history[0]["settings"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preset.settings))
        history[0]["revision"] = preset.revision; object["history"] = history
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(JSONSerialization.data(withJSONObject: [object])) }
        history[0]["revision"] = 1; object["history"] = [history[0], history[0]]
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(JSONSerialization.data(withJSONObject: [object])) }
        object["history"] = Array(repeating: history[0], count: PresetLibrary.maximumHistory + 1)
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(JSONSerialization.data(withJSONObject: [object])) }
    }

    @Test func presetDecodeRejectsDangerousCustomFilters() throws {
        var preset = SavedPreset(name: "恶意滤镜", settings: TranscodeSettings())
        preset.settings.videoFilter = "drawtext=textfile=/etc/passwd"
        #expect(throws: CompressorError.self) { try PresetLibrary.decode(JSONEncoder().encode([preset])) }
    }
}
