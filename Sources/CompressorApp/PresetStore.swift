import SwiftUI
import Observation
import CompressorCore
import UniformTypeIdentifiers

@Observable @MainActor
final class PresetStore {
    var presets: [SavedPreset] = []
    var notice: String?
    var error: String?
    @ObservationIgnored private var undoStack: [[SavedPreset]] = []
    var canUndo: Bool { !undoStack.isEmpty }
    private let storageKey = "presetLibraryV2"

    func loadInitial() -> String? {
        guard let data = UserDefaults.standard.data(forKey: storageKey)
            ?? UserDefaults.standard.data(forKey: "presetLibraryV1")
            ?? UserDefaults.standard.data(forKey: "savedPresets") else { return nil }
        do {
            presets = try PresetLibrary.decode(data)
            // Keep the old key as a backup; only write the versioned library after successful decoding.
            UserDefaults.standard.set(try PresetLibrary.encode(presets), forKey: storageKey)
            return nil
        } catch {
            return "读取预设失败，原数据已保留：\(error.localizedDescription)"
        }
    }

    @discardableResult
    private func commit(_ next: [SavedPreset], message: String, recordUndo: Bool = true, canMutate: Bool) -> Bool {
        guard canMutate else { return false }
        do {
            let data = try PresetLibrary.encode(next)
            if recordUndo {
                undoStack.append(presets)
                if undoStack.count > 30 { undoStack.removeFirst() }
            }
            UserDefaults.standard.set(data, forKey: storageKey)
            presets = next
            notice = message
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func save(name: String, settings: TranscodeSettings, canMutate: Bool) {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let preset = SavedPreset(name: PresetLibrary.uniqueName(name, in: presets), settings: settings)
        _ = commit(presets + [preset], message: "已保存“\(preset.name)” · 不含当前文件的剪辑或动态 HDR 舍弃许可", canMutate: canMutate)
    }

    func rename(_ id: UUID, name: String, canMutate: Bool) {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let index = presets.firstIndex(where: { $0.id == id }) else { return }
        var next = presets
        let unique = PresetLibrary.uniqueName(name, in: presets.filter { $0.id != id })
        guard unique != next[index].name else { return }
        next[index].name = unique
        next[index].modifiedAt = Date()
        _ = commit(next, message: "预设已重命名 · 可撤销", canMutate: canMutate)
    }

    func duplicate(_ id: UUID, canMutate: Bool) {
        guard let preset = presets.first(where: { $0.id == id }) else { return }
        let copy = SavedPreset(name: PresetLibrary.uniqueName(preset.name + " 副本", in: presets), settings: preset.settings)
        _ = commit(presets + [copy], message: "已复制“\(preset.name)”", canMutate: canMutate)
    }

    func update(_ id: UUID, with settings: TranscodeSettings, canMutate: Bool) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        var next = presets
        do {
            guard try next[index].update(settings: settings) else {
                notice = "参考文件的可保存设置与此预设相同，无需更新"
                return
            }
            _ = commit(next, message: "已更新“\(next[index].name)”至修订 \(next[index].revision) · 旧设置已存入版本历史", canMutate: canMutate)
        } catch {
            self.error = error.localizedDescription
        }
    }

    @discardableResult
    func restore(_ id: UUID, revision: Int, canMutate: Bool) -> Bool {
        guard canMutate, let index = presets.firstIndex(where: { $0.id == id }) else { return false }
        var next = presets
        do {
            guard try next[index].restore(revision: revision) else {
                notice = "此历史版本与当前设置相同，无需恢复"
                return false
            }
            return commit(next, message: "已将修订 \(revision) 的设置恢复为修订 \(next[index].revision) · 可撤销；任务设置未改变", canMutate: canMutate)
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func delete(_ id: UUID, canMutate: Bool) {
        _ = commit(presets.filter { $0.id != id }, message: "预设已删除 · 可撤销", canMutate: canMutate)
    }

    func undo(canMutate: Bool) {
        guard let previous = undoStack.last else { return }
        if commit(previous, message: "已撤销上次预设库修改", recordUndo: false, canMutate: canMutate) {
            undoStack.removeLast()
        }
    }

    func importFromPanel(canMutate: Bool) {
        guard canMutate else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "导入的预设会加入预设库，同名自动编号；不会覆盖现有预设或直接应用到任务。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= PresetLibrary.maximumBytes else { throw CompressorError.invalid("预设文件超过 2 MB。") }
            let imported = try PresetLibrary.decode(Data(contentsOf: url))
            var next = presets
            for preset in imported {
                var copy = preset
                copy.id = UUID()
                copy.name = PresetLibrary.uniqueName(preset.name, in: next)
                next.append(copy)
            }
            if imported.isEmpty { notice = "文件中没有预设"; return }
            let customFilterCount = imported.filter { preset in
                let all = [preset.settings] + preset.history.map(\.settings)
                return all.contains { !$0.videoFilter.trimmingCharacters(in: .whitespaces).isEmpty || !$0.audioFilter.trimmingCharacters(in: .whitespaces).isEmpty }
            }.count
            let filterReminder = customFilterCount > 0 ? "（含 \(customFilterCount) 个自定义滤镜预设，应用前请复核滤镜文本）" : ""
            _ = commit(next, message: "已导入 \(imported.count) 个预设\(filterReminder) · 同名自动编号，可整批撤销", canMutate: canMutate)
        } catch {
            self.error = "导入失败：\(error.localizedDescription)"
        }
    }

    func exportToPanel(_ values: [SavedPreset], canMutate: Bool) {
        guard !values.isEmpty, canMutate else { return }
        do {
            let data = try PresetLibrary.encode(values)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "EasyCompressor-presets.json"
            panel.message = "导出当前设置及最多 20 个历史修订，不含源文件路径、剪辑范围或导出文件夹。历史中的自定义滤镜文本也会导出。"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
            notice = "已导出 \(values.count) 个预设"
        } catch {
            self.error = "导出失败：\(error.localizedDescription)"
        }
    }
}
