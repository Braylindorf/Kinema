// OWNER: App workstream (W7). The project panel's list view: an AppKit outline of bins, clips and sequences
// with sortable columns, multi-select, rename in place (Return, as in Finder), drag out to the timeline and
// monitors, drag into bins, files and folders dropped from Finder, and the context menu.
import AppKit
import KinemaCore
import KinemaMedia
import UniformTypeIdentifiers

/// Row identity for NSOutlineView (which tracks expansion by object).
private final class ItemBox: NSObject {
    let item: ProjectItem
    init(_ item: ProjectItem) { self.item = item }
}

@MainActor
final class ProjectListView: NSScrollView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
    let session: EditorSession
    let state: WorkspaceState
    let facts: ProjectFacts
    let thumbnails: ProjectThumbnails
    let outline = ProjectOutline()
    /// Asked to open, relink or reveal — the panel's container does the AppKit dialogs.
    var actions: ProjectPanelActions?

    private var tree = ProjectTree(assets: [], bins: [], sequences: [])
    private var boxes: [ProjectItem: ItemBox] = [:]
    private var sortColumn: ProjectColumn = .name
    private var ascending = true
    private var reloading = false
    private static let binDragType = NSPasteboard.PasteboardType("com.bsuite.kinema.project-bin")

    init(session: EditorSession, state: WorkspaceState, facts: ProjectFacts, thumbnails: ProjectThumbnails) {
        self.session = session
        self.state = state
        self.facts = facts
        self.thumbnails = thumbnails
        super.init(frame: .zero)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        drawsBackground = true
        backgroundColor = Theme.NS.surface
        borderType = .noBorder
        configureOutline()
        documentView = outline
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ProjectListView is created in code") }

    private func configureOutline() {
        outline.dataSource = self
        outline.delegate = self
        outline.headerView = NSTableHeaderView()
        outline.rowHeight = Theme.rowHeight - 4
        outline.style = .fullWidth
        outline.backgroundColor = Theme.NS.surface
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = true
        outline.allowsColumnReordering = true
        outline.allowsColumnResizing = true
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.indentationPerLevel = Theme.space3
        outline.autosaveName = "KinemaProjectList"
        outline.autosaveTableColumns = true
        outline.intercellSpacing = NSSize(width: Theme.space2, height: 0)
        outline.focusRingType = .none
        outline.setAccessibilityLabel("Project items")
        for column in ProjectColumn.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tableColumn.title = column.title
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            tableColumn.minWidth = column == .name ? 120 : 48
            tableColumn.width = switch column {
            case .name: 180
            case .duration: 88
            case .frameRate: 72
            case .size: 92
            case .codec: 92
            case .audio: 100
            case .label: 60
            }
            tableColumn.headerCell.font = Theme.nsLabelFont
            outline.addTableColumn(tableColumn)
            if column == .name { outline.outlineTableColumn = tableColumn }
        }
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.registerForDraggedTypes([.fileURL, Self.binDragType] + KinemaPasteboard.allTypes)
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.onFocus = { [weak self] in self?.state.focusedPanel = .project }
        outline.onDelete = { [weak self] in self?.deleteSelection() }
        outline.onRename = { [weak self] in self?.renameSelected() }
    }

    // MARK: Columns

    /// Shows the columns that fit beside the name, in order of use (duration first), so a narrow panel
    /// never cuts a column in half; widening the panel brings the others back.
    override func layout() {
        super.layout()
        let available = contentView.bounds.width
        guard available > 0, abs(available - fittedWidth) > 0.5 else { return }
        fittedWidth = available
        var used: CGFloat = 150  // the name column's room
        for column in outline.tableColumns where column.identifier.rawValue != ProjectColumn.name.rawValue {
            let needed = column.width + outline.intercellSpacing.width
            let fits = used + needed <= available
            if column.isHidden == fits { column.isHidden = !fits }
            if fits { used += needed }
        }
        // The name takes what the shown columns leave.
        if let name = outline.tableColumns.first(where: { $0.identifier.rawValue == ProjectColumn.name.rawValue }) {
            name.width = max(available - (used - 150) - outline.intercellSpacing.width * 2 - outline.indentationPerLevel, name.minWidth)
        }
    }
    private var fittedWidth: CGFloat = 0

    // MARK: Data

    func reload() {
        let wasSelected = selectedItems()
        tree = ProjectTree(assets: facts.assets, bins: facts.bins, sequences: facts.sequences, offline: facts.offlineAssetIDs,
                           sortColumn: sortColumn, ascending: ascending, search: state.projectSearch)
        let live = Set(facts.assets.map { ProjectItem.asset($0.id) } + facts.bins.map { ProjectItem.bin($0.id) }
                       + facts.sequences.map { ProjectItem.sequence($0.id) })
        boxes = boxes.filter { live.contains($0.key) }
        reloading = true
        outline.reloadData()
        let rows = wasSelected.compactMap { boxes[$0] }.map { outline.row(forItem: $0) }.filter { $0 >= 0 }
        outline.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        reloading = false
        if let id = actionsPendingRename() { beginRename(.bin(id)) }
    }

    private func actionsPendingRename() -> UUID? { actions?.takePendingRename() }

    private func box(_ item: ProjectItem) -> ItemBox {
        if let box = boxes[item] { return box }
        let box = ItemBox(item)
        boxes[item] = box
        return box
    }

    private func item(_ any: Any?) -> ProjectItem? { (any as? ItemBox)?.item }

    func selectedItems() -> [ProjectItem] {
        outline.selectedRowIndexes.compactMap { item(outline.item(atRow: $0)) }
    }

    /// The items a context menu or command acts on: the clicked row (with the selection when it's part of it).
    private func targetItems() -> [ProjectItem] {
        let clicked = outline.clickedRow
        if clicked >= 0, !outline.selectedRowIndexes.contains(clicked), let item = item(outline.item(atRow: clicked)) { return [item] }
        return selectedItems()
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let parent = self.item(item) else { return tree.children(of: nil).count }
        if case .bin(let id) = parent { return tree.children(of: id).count }
        return 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let parent: UUID? = if case .bin(let id) = self.item(item) { id } else { nil }
        return box(tree.children(of: parent)[index])
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if case .bin = self.item(item), !tree.isSearching { return true }
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = outlineView.sortDescriptors.first, let key = first.key, let column = ProjectColumn(rawValue: key) else { return }
        sortColumn = column
        ascending = first.ascending
        reload()
    }

    // MARK: Cells

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = self.item(item), let id = tableColumn?.identifier, let column = ProjectColumn(rawValue: id.rawValue) else { return nil }
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? ProjectCell) ?? ProjectCell(column: column)
        cell.identifier = id
        let offline: Bool = if case .asset(let assetID) = row { tree.offline.contains(assetID) } else { false }
        cell.textField?.stringValue = tree.text(for: row, column: column)
        cell.textField?.textColor = column == .name ? (offline ? Theme.NS.muted : Theme.NS.fg) : (offline && column == .codec ? Theme.NS.danger : Theme.NS.muted)
        if column == .name {
            cell.textField?.delegate = self
            cell.textField?.isEditable = { if case .bin = row { true } else if case .asset = row { true } else { true } }()
            cell.imageView?.image = NSImage(systemSymbolName: symbol(for: row, offline: offline), accessibilityDescription: nil)
            cell.imageView?.contentTintColor = offline ? Theme.NS.danger : Theme.NS.muted
            cell.setLabel(labelColor(of: row))
            cell.toolTip = offline ? "This file is missing. Choose File ▸ Relink Media… to find it." : nil
        } else if column == .label {
            cell.textField?.stringValue = ""
            cell.setLabel(labelColor(of: row))
        }
        return cell
    }

    private func labelColor(of item: ProjectItem) -> NSColor? {
        if case .asset(let id) = item, let label = tree.assets[id]?.label { return Theme.NS.label(label) }
        return nil
    }

    private func symbol(for item: ProjectItem, offline: Bool) -> String {
        if offline { return "exclamationmark.triangle" }
        switch item {
        case .bin: return "folder"
        case .sequence: return "film.stack"
        case .asset(let id):
            switch tree.assets[id]?.kind {
            case .audio: return "waveform"
            case .image: return "photo"
            default: return "film"
            }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { ProjectRowView() }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        let assets = selectedItems().compactMap { if case .asset(let id) = $0 { id } else { nil } }
        let ids = Set(assets)
        if session.selectedAssetIDs != ids { session.selectedAssetIDs = ids }
        state.focusedPanel = .project
    }

    // MARK: Rename

    private func renameSelected() {
        guard let first = selectedItems().first else { return }
        beginRename(first)
    }

    func beginRename(_ item: ProjectItem) {
        guard let box = boxes[item] ?? Optional(self.box(item)) else { return }
        let row = outline.row(forItem: box)
        guard row >= 0, let column = outline.tableColumns.firstIndex(where: { $0.identifier.rawValue == ProjectColumn.name.rawValue }) else { return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.editColumn(column, row: row, with: nil, select: true)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let row = outline.row(for: field)
        guard row >= 0, let item = item(outline.item(atRow: row)) else { return }
        let commands = SessionCommands(session)
        let name = field.stringValue
        guard name != tree.name(of: item) else { return }
        switch item {
        case .bin(let id): commands.renameBin(id, to: name)
        case .asset(let id): commands.renameAsset(id, to: name)
        case .sequence(let id): commands.renameSequence(id, to: name)
        }
        window?.makeFirstResponder(outline)
    }

    // MARK: Open

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = item(outline.item(atRow: row)) else { return }
        open(item)
    }

    func open(_ item: ProjectItem) {
        switch item {
        case .bin:
            guard let box = boxes[item] else { return }
            if outline.isItemExpanded(box) { outline.collapseItem(box) } else { outline.expandItem(box) }
        case .asset(let id):
            session.openInSource(id)
            state.activeMonitor = .source
            state.focusedPanel = .source
        case .sequence(let id):
            session.activateTimeline(id)
            state.activeMonitor = .program
        }
    }

    // MARK: Delete

    func deleteSelection() {
        let items = selectedItems()
        guard !items.isEmpty else { return }
        actions?.confirmDelete(items)
    }

    // MARK: Drag out

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let row = self.item(item) else { return nil }
        switch row {
        case .asset(let id):
            let pasteboardItem = KinemaPasteboard.item(for: KinemaPasteboard.AssetDrag(assetID: id))
            return pasteboardItem
        case .sequence(let id):
            return KinemaPasteboard.item(sequence: id)
        case .bin(let id):
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(id.uuidString, forType: Self.binDragType)
            return pasteboardItem
        }
    }

    // MARK: Drop in

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        // Drops land in a bin (or the top level), never between rows.
        var targetBin: UUID?
        if let row = self.item(item) {
            guard case .bin(let id) = row else {
                // Over a clip: retarget to the clip's own bin.
                let bin: UUID? = if case .asset(let assetID) = row { tree.assets[assetID]?.binID } else { nil }
                outlineView.setDropItem(bin.flatMap { boxes[.bin($0)] }, dropChildIndex: NSOutlineViewDropOnItemIndex)
                return info.draggingPasteboard.types?.contains(.fileURL) == true ? .copy : .move
            }
            targetBin = id
        }
        outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
        let pasteboard = info.draggingPasteboard
        if pasteboard.types?.contains(.fileURL) == true, info.draggingSource == nil { return .copy }
        let bins = (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: Self.binDragType).flatMap(UUID.init(uuidString:)) }
        if let target = targetBin, bins.contains(where: { SessionCommands(session).bin(target, isInside: $0) }) { return [] }
        return bins.isEmpty && KinemaPasteboard.assets(on: pasteboard).isEmpty ? [] : .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let target: UUID? = if case .bin(let id) = self.item(item) { id } else { nil }
        let pasteboard = info.draggingPasteboard
        if info.draggingSource == nil, let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            actions?.importFiles(urls, into: target)
            return true
        }
        let assets = Set(KinemaPasteboard.assets(on: pasteboard).map(\.assetID))
        let bins = Set((pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: Self.binDragType).flatMap(UUID.init(uuidString:)) })
        guard !assets.isEmpty || !bins.isEmpty else { return false }
        SessionCommands(session).move(assets: assets, bins: bins, into: target)
        if let target, let box = boxes[.bin(target)] { outline.expandItem(box) }
        return true
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let items = targetItems()
        let assets = items.compactMap { if case .asset(let id) = $0 { id } else { nil } }
        func add(_ title: String, _ enabled: Bool = true, _ action: @escaping () -> Void) {
            let entry = menuItem(title, action)
            entry.isEnabled = enabled
            menu.addItem(entry)
        }
        if let first = items.first, items.count == 1 {
            switch first {
            case .asset: add("Open in Source Monitor") { [weak self] in self?.open(first) }
            case .sequence: add("Open in Timeline") { [weak self] in self?.open(first) }
            case .bin: add(boxes[first].map { outline.isItemExpanded($0) } == true ? "Collapse" : "Expand") { [weak self] in self?.open(first) }
            }
        }
        if let asset = assets.first, assets.count == 1 {
            add("New Sequence From Clip") { [weak self] in
                guard let self else { return }
                SessionCommands(self.session).newSequence(from: asset)
            }
        }
        if !items.isEmpty { menu.addItem(.separator()) }
        if items.count == 1, let first = items.first { add("Rename") { [weak self] in self?.beginRename(first) } }
        if !assets.isEmpty {
            let label = NSMenuItem(title: "Label", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Label")
            let none = menuItem("None") { [weak self] in
                guard let self else { return }
                SessionCommands(self.session).setAssetLabel(nil, for: Set(assets))
            }
            sub.addItem(none)
            sub.addItem(.separator())
            for color in LabelColor.allCases {
                let entry = menuItem(color.rawValue.capitalized) { [weak self] in
                    guard let self else { return }
                    SessionCommands(self.session).setAssetLabel(color, for: Set(assets))
                }
                entry.image = MainMenu.swatch(Theme.NS.label(color))
                sub.addItem(entry)
            }
            label.submenu = sub
            menu.addItem(label)
            add("Duplicate") { [weak self] in
                guard let self else { return }
                SessionCommands(self.session).duplicate(assets: Set(assets))
            }
            add("Reveal in Finder") { [weak self] in self?.actions?.reveal(assets) }
            add("Relink Media…", assets.count == 1) { [weak self] in self?.actions?.relink(assets[0]) }
            let movies = assets.compactMap { id in facts.assets.first { $0.id == id } }.filter { $0.kind == .video }
            if movies.contains(where: { $0.proxyURL != nil }) {
                add("Remove Proxy") { [weak self] in
                    guard let self else { return }
                    SessionCommands(self.session).removeProxies(Set(movies.map(\.id)))
                }
            }
            add("Create Proxy", movies.contains { $0.proxyURL == nil }) { [weak self] in
                guard let self else { return }
                let session = self.session
                Task { await SessionCommands(session).makeProxies(movies.map(\.id)) }
            }
            add("Attach Proxy…", movies.count == 1) { [weak self] in
                guard let self, let movie = movies.first else { return }
                let panel = NSOpenPanel()
                panel.message = "Choose a smaller copy of “\(movie.name)” to play while editing."
                panel.allowedContentTypes = [.movie]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let session = self.session
                Task {
                    do { try await SessionCommands(session).attachProxy(url, to: movie.id) }
                    catch { session.statusMessage = "\(error)" }
                }
            }
        }
        if !items.isEmpty { menu.addItem(.separator()) }
        let parent: UUID? = items.count == 1 ? { if case .bin(let id) = items[0] { id } else { nil } }() : nil
        add(parent == nil ? "New Bin" : "New Bin Inside") { [weak self] in
            guard let self else { return }
            let id = SessionCommands(self.session).newBin(in: parent)
            if let parent, let box = self.boxes[.bin(parent)] { self.outline.expandItem(box) }
            DispatchQueue.main.async { self.beginRename(.bin(id)) }
        }
        add("Import…") { NSApp.sendAction(#selector(WorkspaceActions.importMedia(_:)), to: nil, from: nil) }
        if !items.isEmpty {
            menu.addItem(.separator())
            add("Delete") { [weak self] in
                guard let self else { return }
                self.actions?.confirmDelete(items)
            }
        }
    }
}

/// The outline itself: reports focus, and takes Delete and Return as Finder does.
final class ProjectOutline: NSOutlineView {
    var onFocus: (() -> Void)?
    var onDelete: (() -> Void)?
    var onRename: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: onDelete?()  // Delete, Forward Delete
        case 36, 76: onRename?()   // Return, Enter
        default: super.keyDown(with: event)
        }
    }

    /// Edit ▸ Clear arrives here while the project panel has focus.
    @objc func delete(_ sender: Any?) { onDelete?() }

    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

/// A row: the theme's selection tint, the same size in every state.
final class ProjectRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        (isEmphasized ? Theme.NS.accent.withAlphaComponent(0.28) : Theme.NS.fg.withAlphaComponent(0.1)).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: Theme.space1, dy: 1), xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall).fill()
    }
}

/// A cell: icon, label swatch and text.
final class ProjectCell: NSTableCellView {
    private let swatch = NSView()

    init(column: ProjectColumn) {
        super.init(frame: .zero)
        let text = NSTextField(labelWithString: "")
        text.font = column == .name ? Theme.nsBodyFont : Theme.nsSmallDataFont
        text.lineBreakMode = .byTruncatingTail
        text.cell?.truncatesLastVisibleLine = true
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        textField = text
        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 2
        swatch.translatesAutoresizingMaskIntoConstraints = false
        addSubview(swatch)
        if column == .name {
            let image = NSImageView()
            image.symbolConfiguration = .init(pointSize: Theme.iconMedium - 1, weight: .regular)
            image.translatesAutoresizingMaskIntoConstraints = false
            addSubview(image)
            imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
                swatch.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 4),
                swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
                swatch.widthAnchor.constraint(equalToConstant: 4),
                swatch.heightAnchor.constraint(equalToConstant: 14),
                text.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                text.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        } else if column == .label {
            NSLayoutConstraint.activate([
                swatch.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
                swatch.widthAnchor.constraint(equalToConstant: 12),
                swatch.heightAnchor.constraint(equalToConstant: 12),
                text.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 4),
                text.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        } else {
            swatch.isHidden = true
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                text.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ProjectCell is created in code") }

    private var labelColor: NSColor?

    func setLabel(_ color: NSColor?) {
        labelColor = color
        swatch.layer?.backgroundColor = color?.cgColor(in: effectiveAppearance) ?? NSColor.clear.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        setLabel(labelColor)
    }
}
