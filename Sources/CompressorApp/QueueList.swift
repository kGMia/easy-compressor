import SwiftUI
import AppKit
import CompressorCore

/// NSTableView supplies native anchor/range selection, including Shift + arrow keys.
struct QueueList: NSViewRepresentable {
    @Bindable var store: AppStore
    func makeCoordinator() -> Coordinator { Coordinator(store) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let table = QueueTable()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("queue"))
        column.resizingMask = .autoresizingMask
        column.minWidth = 190
        table.autoresizingMask = [.width]
        table.addTableColumn(column); table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil; table.rowHeight = 80; table.intercellSpacing = NSSize(width: 0, height: 2)
        table.allowsMultipleSelection = true; table.allowsEmptySelection = true
        table.style = .sourceList; table.backgroundColor = .clear
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.registerForDraggedTypes([Coordinator.dragType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.removeItems = { [weak coordinator = context.coordinator] in coordinator?.store.removeSelection() }
        table.undoRemoval = { [weak coordinator = context.coordinator] in coordinator?.store.undoRemoval() }
        let menu = NSMenu(); menu.delegate = context.coordinator; table.menu = menu
        context.coordinator.table = table
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        table.setAccessibilityLabel(L10n.tr("视频队列，支持多选与拖拽排序"))
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        coordinator.store = store
        let next = store.visibleJobs, old = coordinator.rows
        let languageChanged = coordinator.language != store.appLanguage
        coordinator.language = store.appLanguage
        coordinator.updating = true
        coordinator.rows = next
        if languageChanged || old.map(\.id) != next.map(\.id) { table.reloadData() }
        else {
            // Only visible row fields trigger a hosting-view refresh, not every settings edit.
            let changed = IndexSet(next.indices.filter { i in
                let a = old[i], b = next[i]
                return a.source.url != b.source.url || a.source.displayWidth != b.source.displayWidth || a.source.displayHeight != b.source.displayHeight
                    || a.source.bytes != b.source.bytes || a.status != b.status || a.progress != b.progress || a.settings.codec != b.settings.codec
            })
            if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0)) }
        }
        let selected = IndexSet(next.indices.filter { store.selectionIDs.contains(next[$0].id) })
        if table.selectedRowIndexes != selected { table.selectRowIndexes(selected, byExtendingSelection: false) }
        coordinator.updating = false
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        static let dragType = NSPasteboard.PasteboardType("studio.local.EasyCompressor.queue-row")
        var store: AppStore
        var language: AppLanguage = .system
        var rows: [Job] = []
        weak var table: NSTableView?
        var updating = false
        init(_ store: AppStore) { self.store = store; self.language = store.appLanguage }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("queue-cell")
            if let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSHostingView<QueueCell> {
                cell.rootView = QueueCell(job: rows[row], locale: language.locale); return cell
            }
            let cell = NSHostingView(rootView: QueueCell(job: rows[row], locale: language.locale)); cell.identifier = identifier
            return cell
        }
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard store.canReorderQueue, rows.indices.contains(row) else { return nil }
            let item = NSPasteboardItem()
            item.setString(rows[row].id.uuidString, forType: Self.dragType)
            return item
        }
        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard store.canReorderQueue, info.draggingSource as? NSTableView === tableView else { return [] }
            if dropOperation == .on { tableView.setDropRow(row, dropOperation: .above) }
            return .move
        }
        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard store.canReorderQueue, info.draggingSource as? NSTableView === tableView else { return false }
            var draggedIDs: Set<UUID> = []
            info.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
                if let pasteboardItem = item.item as? NSPasteboardItem,
                   let string = pasteboardItem.string(forType: Self.dragType),
                   let id = UUID(uuidString: string) {
                    draggedIDs.insert(id)
                }
            }
            guard !draggedIDs.isEmpty else { return false }
            store.reorderJobs(ids: draggedIDs, toIndex: row)
            return true
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            store.selectionIDs = Set(table.selectedRowIndexes.filter { rows.indices.contains($0) }.map { rows[$0].id })
        }
        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let table else { return }
            if rows.indices.contains(table.clickedRow), !table.selectedRowIndexes.contains(table.clickedRow) {
                table.selectRowIndexes(IndexSet(integer: table.clickedRow), byExtendingSelection: false)
            }
            menu.removeAllItems()
            for (title, action) in [("转码所选项", #selector(run)), ("重试所选失败 / 取消项", #selector(retry)), ("复制为新任务", #selector(duplicate)),
                                    ("上移", #selector(up)), ("下移", #selector(down)),
                                    ("在 Finder 中显示", #selector(reveal)), ("重新定位原文件…", #selector(relocate)), ("从队列移除", #selector(remove))] {
                let item = NSMenuItem(title: L10n.tr(title), action: action, keyEquivalent: "")
                item.target = self; item.isEnabled = !store.selectionIDs.isEmpty && !store.isBusy && !store.isImporting
                if action == #selector(run) { item.isEnabled = store.canStartWork && !store.selectionIDs.isEmpty }
                if action == #selector(retry) { item.isEnabled = store.canStartWork && store.retryableSelectionCount > 0 }
                if action == #selector(reveal) { item.isEnabled = !store.selectionIDs.isEmpty }
                if action == #selector(relocate) { item.isEnabled = store.canStartWork && store.selectedJobs.count == 1 }
                menu.addItem(item)
            }
            menu.autoenablesItems = false
        }
        @objc func run() { store.startSelected() }
        @objc func retry() { store.retrySelection() }
        @objc func relocate() { store.relocateSelectedSource() }
        @objc func duplicate() { store.duplicateSelection() }
        @objc func up() { store.moveSelection(-1) }
        @objc func down() { store.moveSelection(1) }
        @objc func remove() { store.removeSelection() }
        @objc func reveal() { NSWorkspace.shared.activateFileViewerSelecting(store.selectedJobs.map { $0.source.url }) }
    }
}

private struct QueueCell: View {
    let job: Job
    let locale: Locale
    var body: some View { QueueRow(job: job).padding(.horizontal, 10).environment(\.locale, locale) }
}

private final class QueueTable: NSTableView {
    var removeItems: (() -> Void)?
    var undoRemoval: (() -> Void)?
    private func handleQueueShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command && event.keyCode == 51 { removeItems?(); return true }
        if modifiers == .command && event.charactersIgnoringModifiers == "z" { undoRemoval?(); return true }
        return false
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let responder = window?.firstResponder,
           responder === self || (responder as? NSView)?.isDescendant(of: self) == true,
           handleQueueShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if handleQueueShortcut(event) { return }
        super.keyDown(with: event)
    }
}
