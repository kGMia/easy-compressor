import SwiftUI
import CompressorCore

struct PresetPicker: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var search = ""
    @State private var scope: PresetScope = .all
    @State private var renaming: SavedPreset?
    @State private var renamedName = ""
    @State private var historyPreset: SavedPreset?
    private var canApply: Bool { !store.isBusy && !store.isImporting && !store.selectionIDs.isEmpty }
    private var matchingPresets: [SavedPreset] {
        store.presets.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("预设库").font(.title2.bold())
                    Text(store.selectionIDs.isEmpty ? "管理可重复使用的转码规则" : "向\(store.selectionTitle)应用，每个文件独立计算规则。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.defaultAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("内置起点").font(.headline)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(BuiltinPreset.allCases) { preset in
                            Button { store.applyPreset(preset); dismiss() } label: {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(LocalizedStringKey(preset.rawValue)).font(.headline)
                                    Text(LocalizedStringKey(preset.subtitle)).font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
                            }.buttonStyle(.plain).disabled(!canApply)
                        }
                    }
                    Text("内置预设保留各文件的剪切、裁剪与自定义滤镜。").font(.caption).foregroundStyle(.secondary)
                    Divider()
                    HStack {
                        Text("我的预设 · \(store.presets.count)").font(.headline)
                        Spacer()
                        TextField("搜索预设", text: $search).textFieldStyle(.roundedBorder).frame(width: 180)
                    }
                    Picker("应用范围", selection: $scope) {
                        ForEach(PresetScope.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }.frame(maxWidth: 350)
                    Text(scope == .all ? "应用预设中的全部参数（含滤镜），保留各文件的剪切、裁剪与旋转。" : "只应用所选范围，其余参数各自保留；组合不兼容时会显示待调整提示。")
                        .font(.caption).foregroundStyle(.secondary)
                    if matchingPresets.isEmpty {
                        Text(search.isEmpty ? "尚未保存预设。可保存当前参考文件的设置，或导入预设 JSON。" : "没有匹配的预设。")
                            .foregroundStyle(.secondary).padding(.vertical, 14)
                    }
                    ForEach(matchingPresets) { preset in presetRow(preset) }
                }.padding(.trailing, 5)
            }
            Divider()
            HStack {
                TextField("将参考文件设置保存为…", text: $name).textFieldStyle(.roundedBorder)
                Button("保存") { store.savePreset(name: name); if store.presetError == nil { name = "" } }
                    .disabled(!canApply || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("保存不含剪切、裁剪、旋转、导出位置及动态 HDR 舍弃许可；自定义滤镜会保存。多选时使用队列中第一个选中项的设置。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("导入…", systemImage: "square.and.arrow.down", action: store.importPresets)
                Button("导出全部…", systemImage: "square.and.arrow.up") { store.exportPresets(store.presets) }.disabled(store.presets.isEmpty)
                Spacer()
                Button("撤销预设库修改", systemImage: "arrow.uturn.backward", action: store.undoPresetChange).disabled(!store.canUndoPresets)
            }.disabled(store.isBusy || store.isImporting)
            if let notice = store.presetNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }.padding(24).frame(width: 660, height: 730)
            .sheet(item: $historyPreset) { preset in PresetHistoryView(store: store, presetID: preset.id) }
            .alert("重命名预设", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("名称", text: $renamedName)
                Button("保存") { if let preset = renaming { store.renamePreset(preset.id, name: renamedName) }; renaming = nil }
                Button("取消", role: .cancel) { renaming = nil }
            }
            .alert("预设操作失败", isPresented: Binding(get: { store.presetError != nil }, set: { if !$0 { store.presetError = nil } })) {
                Button("好", role: .cancel) { store.presetError = nil }
            } message: { Text(store.presetError ?? "") }
    }

    private func presetRow(_ preset: SavedPreset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(preset.name, systemImage: "bookmark").font(.headline)
                Text("修订 \(preset.revision)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("应用") { store.applySavedPreset(preset, scope: scope); dismiss() }.disabled(!canApply)
                Menu {
                    Button("重命名…") { renamedName = preset.name; renaming = preset }
                    Button("创建副本") { store.duplicatePreset(preset.id) }
                    Button("以参考文件的设置更新") { store.updatePreset(preset.id) }.disabled(!canApply)
                    Button("版本历史…") { historyPreset = preset }
                    Button("导出此预设…") { store.exportPresets([preset]) }
                    Divider()
                    Button("删除预设", role: .destructive) { store.deletePreset(preset.id) }
                } label: { Image(systemName: "ellipsis.circle") }.menuIndicator(.hidden).fixedSize()
                    .disabled(store.isBusy || store.isImporting)
            }
            Text(preset.summary).font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("详细参数") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(preset.settings.container.rawValue) · \(L10n.tr(preset.settings.encoder.rawValue)) · \(L10n.tr(preset.settings.options.bitDepth.rawValue)) · \(L10n.tr(preset.settings.options.hdrMode.rawValue))")
                    Text("\(L10n.tr(preset.settings.audioMode.rawValue)) · \(L10n.tr("元数据"))\(L10n.tr(preset.settings.options.copyMetadata ? "保留" : "移除")) · \(L10n.tr("章节"))\(L10n.tr(preset.settings.options.copyChapters ? "保留" : "移除"))")
                    Text("视频滤镜：\(preset.settings.videoFilter.isEmpty ? "无" : preset.settings.videoFilter)")
                    Text("音频滤镜：\(preset.settings.audioFilter.isEmpty ? "无" : preset.settings.audioFilter)")
                    if let date = preset.modifiedAt { Text("修改于 \(date.formatted(date: .abbreviated, time: .shortened))") }
                }.textSelection(.enabled)
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(14).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct PresetHistoryView: View {
    @Bindable var store: AppStore
    let presetID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRevision: Int?
    @State private var error: String?
    private var preset: SavedPreset? { store.presets.first { $0.id == presetID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("版本历史").font(.title2.bold())
                    if let preset { Text("\(preset.name) · 当前修订 \(preset.revision)").foregroundStyle(.secondary) }
                }
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
            }
            if let preset, !preset.history.isEmpty {
                historyContent(preset)
            } else {
                ContentUnavailableView("暂无历史修订", systemImage: "clock.arrow.circlepath",
                                       description: Text("用参考文件的设置更新预设后，旧设置会保存在这里。旧版应用未记录的历史无法恢复。"))
            }
            Text("每个预设保留最近 \(PresetLibrary.maximumHistory) 个旧修订，重启及导入导出后仍可查看。恢复只更新预设库，随后可按所选范围应用到任务。重命名不产生参数修订，创建副本从修订 1 开始。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 720, height: 600)
            .alert("恢复失败", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
    }

    @ViewBuilder private func historyContent(_ preset: SavedPreset) -> some View {
        let selected = preset.history.first { $0.revision == selectedRevision } ?? preset.history.last
        Picker("历史修订", selection: Binding<Int?>(get: { selected?.revision }, set: { selectedRevision = $0 })) {
            ForEach(preset.history.reversed()) { snapshot in
                Text("修订 \(snapshot.revision) · \(snapshot.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "日期未记录")")
                    .tag(Optional(snapshot.revision))
            }
        }
        if let selected {
            let changes = PresetParameterChange.compare(current: preset.settings, historical: selected.settings)
            Text("与当前设置相比，\(changes.count) 项参数不同（含暂未启用的选项）。").font(.callout).foregroundStyle(.secondary)
            if changes.isEmpty {
                ContentUnavailableView("设置相同", systemImage: "equal.circle",
                                       description: Text("这个历史版本与当前预设一致，无需恢复。"))
            } else {
                HStack(alignment: .top, spacing: 16) {
                    Text("参数").frame(width: 145, alignment: .leading)
                    Text("当前修订 \(preset.revision)").frame(maxWidth: .infinity, alignment: .leading)
                    Text("历史修订 \(selected.revision)").frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption.bold()).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(changes) { change in
                            HStack(alignment: .top, spacing: 16) {
                                Text(LocalizedStringKey(change.label)).frame(width: 145, alignment: .leading)
                                Text(change.current).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                                Text(change.historical).frame(maxWidth: .infinity, alignment: .leading)
                            }.font(.callout).textSelection(.enabled)
                            Divider()
                        }
                    }.padding(.trailing, 6)
                }
            }
            HStack {
                Text("恢复后保存为新修订，当前设置会进入历史。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("恢复此版本") {
                    if store.restorePreset(presetID, revision: selected.revision) { dismiss() }
                    else { error = store.presetError; store.presetError = nil }
                }.buttonStyle(.glassProminent)
                    .disabled(changes.isEmpty || store.isBusy || store.isImporting)
            }
        }
    }
}
