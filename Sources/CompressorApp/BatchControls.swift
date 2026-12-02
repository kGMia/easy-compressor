import SwiftUI
import CompressorCore

struct BatchPicker<Value: Hashable & CaseIterable & RawRepresentable>: View where Value.RawValue == String {
    let title: String
    @Bindable var store: AppStore
    let path: WritableKeyPath<TranscodeSettings, Value>
    var body: some View {
        Picker(LocalizedStringKey(title), selection: store.enumField(path)) {
            if store.isMixed(path) { Text("多种值").tag(Optional<Value>.none) }
            ForEach(Array(Value.allCases), id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag(Optional($0)) }
        }
    }
}

struct BatchToggle: View {
    let title: String
    @Bindable var store: AppStore
    let path: WritableKeyPath<TranscodeSettings, Bool>
    var body: some View {
        Toggle(isOn: Binding(get: { !store.isMixed(path) && store.field(path).wrappedValue }, set: { store.field(path).wrappedValue = $0 })) {
            HStack { Text(LocalizedStringKey(title)); if store.isMixed(path) { Text("多种值").font(.caption).foregroundStyle(.secondary) } }
        }.contextMenu {
            Button("全部开启") { store.field(path).wrappedValue = true }
            Button("全部关闭") { store.field(path).wrappedValue = false }
        }
    }
}

/// Keep a local draft while typing; coalesce valid changes into one undo transaction.
struct BatchNumber<Value: Equatable & LosslessStringConvertible>: View {
    let title: String
    @Bindable var store: AppStore
    let path: WritableKeyPath<TranscodeSettings, Value>
    @State private var draft = ""
    @State private var editIDs: Set<UUID> = []
    @State private var invalid = false
    @State private var editToken = UUID()
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TextField(LocalizedStringKey(title), text: $draft, prompt: Text(store.isMixed(path) ? "多种值" : ""))
                .focused($focused).onSubmit(commit)
                .onChange(of: focused) { if focused { editIDs = store.selectionIDs; editToken = UUID() } else { commit() } }
                .onChange(of: draft) { if focused { commit() } }
                .onChange(of: store.selectionIDs) { focused = false; reload() }
                .onChange(of: store.field(path).wrappedValue) {
                    if !focused || Value(draft) != store.field(path).wrappedValue { reload() }
                }
                .onChange(of: store.isMixed(path)) { if store.isMixed(path) { reload() } }
                .onAppear { reload() }
            if invalid { Text("请输入有效数字").font(.caption).foregroundStyle(.orange) }
        }
    }
    private func reload() {
        draft = store.isMixed(path) ? "" : String(store.field(path).wrappedValue)
        editIDs = store.selectionIDs; invalid = false
    }
    private func commit() {
        guard !draft.isEmpty else { return }
        guard let value = Value(draft.trimmingCharacters(in: .whitespaces)) else { invalid = true; return }
        guard editIDs == store.selectionIDs else { return }
        store.setField(path, value: value, editToken: editToken); invalid = false
    }
}

struct BatchText: View {
    let title: String
    @Bindable var store: AppStore
    let path: WritableKeyPath<TranscodeSettings, String>
    var body: some View {
        TextField(LocalizedStringKey(title), text: Binding(get: { store.isMixed(path) ? "" : store.field(path).wrappedValue }, set: { store.field(path).wrappedValue = $0 }),
                  prompt: store.isMixed(path) ? Text("多种值 · 输入后同步") : Text(LocalizedStringKey(title)), axis: .vertical)
    }
}

struct BatchSlider: View {
    @Bindable var store: AppStore
    let path: WritableKeyPath<TranscodeSettings, Double>
    let range: ClosedRange<Double>
    let step: Double
    let title: String
    var format: (Double) -> String = { String(format: "%.0f", $0) }
    @State private var draft = 0.0
    @State private var dragging = false
    @State private var cancelledGesture = false
    @State private var editIDs: Set<UUID> = []
    @State private var editToken = UUID()
    private var value: Double { min(range.upperBound, max(range.lowerBound, dragging ? draft : store.field(path).wrappedValue)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(LocalizedStringKey(title)) {
                Text(!dragging && store.isMixed(path) ? L10n.tr("多种值") : format(value))
                    .monospacedDigit().fontWeight(.semibold).foregroundStyle(dragging ? Color.accentColor : Color.primary)
            }
            Slider(value: Binding(get: { value }, set: {
                guard !cancelledGesture else { return }
                draft = $0
                if !dragging { store.field(path).wrappedValue = $0 }
            }), in: range, step: step, onEditingChanged: { editing in
                if editing { cancelledGesture = false; draft = store.field(path).wrappedValue; editIDs = store.selectionIDs; editToken = UUID(); dragging = true }
                else {
                    let shouldCommit = dragging && !cancelledGesture && editIDs == store.selectionIDs
                    dragging = false; cancelledGesture = false
                    if shouldCommit { store.setField(path, value: draft, editToken: editToken) }
                }
            }).accessibilityValue(!dragging && store.isMixed(path) ? L10n.tr("多种值") : format(value))
        }
        .onChange(of: store.selectionIDs) { if dragging { cancelledGesture = true }; dragging = false }
        .onChange(of: range) { if dragging { cancelledGesture = true }; dragging = false }
    }
}
