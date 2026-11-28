import AppKit

@MainActor
protocol LibraryBrowserDelegate: AnyObject {
    func browserRating(for file: URL) -> Rating?
    func browserIsPlaying(_ file: URL) -> Bool
    func browserPlay(_ file: URL)
    func browserPlayFolder(_ folder: URL)
    func browserAddToQueue(_ file: URL)
    func browserUseAsMoveFolder(_ folder: URL)
    func browserFindDuplicates(_ folder: URL)
    func browserTrash(_ file: URL)
}

/// The open library as a folder tree. Folders load when first expanded.
@MainActor
final class LibraryBrowser: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    final class Node {
        let url: URL
        let isFolder: Bool
        var children: [Node]?
        var loading = false
        var needsReload = false

        init(url: URL, isFolder: Bool) {
            self.url = url
            self.isFolder = isFolder
        }
    }

    weak var delegate: LibraryBrowserDelegate?
    let outline: NSOutlineView = BrowserOutline()
    let view = NSView()
    private let placeholder = NSTextField(labelWithString: "Open a folder to browse it here.")
    private var root: Node?
    /// Every node in the tree by path, so redraws and refreshes touch only the rows they need.
    private var nodes: [String: Node] = [:]
    private var generation = 0
    private var needsRefreshWhenShown = false

    override init() {
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Item"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.style = .sourceList
        outline.headerView = nil
        outline.rowHeight = 28
        outline.indentationPerLevel = 12
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openClicked)
        outline.menu = NSMenu()
        outline.menu?.delegate = self
        outline.setAccessibilityLabel("Library")

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        for child in [scroll, placeholder] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            placeholder.topAnchor.constraint(equalTo: view.topAnchor, constant: 40)
        ])
    }

    func setRoot(_ url: URL?) {
        guard url != root?.url else { return }
        generation += 1
        needsRefreshWhenShown = false
        root = url.map { Node(url: $0, isFolder: true) }
        nodes = root.map { [$0.url.path: $0] } ?? [:]
        placeholder.isHidden = url != nil
        outline.reloadData()
        if let root {
            outline.expandItem(root)
            load(root)
        }
    }

    /// Lists the given folders again if they are open.
    func invalidate(_ folders: [URL]) {
        folders.compactMap { nodes[$0.path] }.filter { $0.children != nil }.forEach(load)
    }

    /// Lists every open folder again, for changes made outside Flickli.
    func refreshLoaded() {
        needsRefreshWhenShown = false
        nodes.values.filter { $0.children != nil }.forEach(load)
    }

    /// Defers disk refreshes while the library tab is hidden.
    func markNeedsRefresh() {
        if root != nil { needsRefreshWhenShown = true }
    }

    func refreshIfNeeded() {
        if needsRefreshWhenShown { refreshLoaded() }
    }

    /// Redraws the rows of these files, after a rating or the playing video changes.
    func redraw(_ files: [URL?]) {
        guard !nodes.isEmpty else { return }
        let shown = files.compactMap { $0.flatMap { nodes[$0.path] } }.map(outline.row(forItem:))
        let rows = IndexSet(shown.filter { $0 >= 0 })
        if !rows.isEmpty { outline.reloadData(forRowIndexes: rows, columnIndexes: [0]) }
    }

    /// Plays the selected video or opens or closes the selected folder.
    func openSelection() {
        if let node = outline.item(atRow: outline.selectedRow) as? Node { open(node) }
    }

    private func open(_ node: Node) {
        guard node.isFolder else {
            delegate?.browserPlay(node.url)
            return
        }
        if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
    }

    @objc private func openClicked() {
        if let node = outline.item(atRow: outline.clickedRow) as? Node { open(node) }
    }

    private func load(_ node: Node) {
        if node.loading {
            node.needsReload = true
            return
        }
        node.loading = true
        node.needsReload = false
        let id = generation
        let folder = node.url
        Task { [weak self] in
            let entries = await Task.detached(priority: .userInitiated) {
                (try? MediaFiles.browse(folder)) ?? []
            }.value
            guard let self, self.generation == id else { return }
            node.loading = false
            self.update(node, with: entries)
            if node.needsReload, self.nodes[node.url.path] === node { self.load(node) }
        }
    }

    /// Keeps existing nodes, so open folders stay open, and skips the reload when nothing changed.
    private func update(_ node: Node, with entries: [MediaFiles.Entry]) {
        let previous = node.children
        let byPath = Dictionary((previous ?? []).map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        let children = entries.map { entry in
            byPath[entry.url.path].flatMap { $0.isFolder == entry.isFolder ? $0 : nil }
                ?? Node(url: entry.url, isFolder: entry.isFolder)
        }
        if let previous, previous.count == children.count, zip(previous, children).allSatisfy({ $0 === $1 }) { return }
        let kept = Set(children.map(ObjectIdentifier.init))
        for removed in previous ?? [] where !kept.contains(ObjectIdentifier(removed)) { forget(removed) }
        for child in children { nodes[child.url.path] = child }
        node.children = children
        outline.reloadItem(node, reloadChildren: true)
        if node === root { outline.expandItem(node) }
    }

    private func forget(_ node: Node) {
        nodes[node.url.path] = nil
        node.children?.forEach(forget)
    }

    // MARK: Data source

    // The library folder is the one top-level row, shown as a section header like Finder’s Favorites.

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? Node else { return root == nil ? 0 : 1 }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? Node else { return root as Any }
        return node.children?[index] as Any
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? Node) === root
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Node) !== root
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.isFolder == true
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        if let node = notification.userInfo?["NSObject"] as? Node, node.children == nil { load(node) }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        if node === root {
            let header = outlineView.makeView(withIdentifier: Self.headerIdentifier, owner: nil) as? NSTableCellView
                ?? Self.headerCell()
            header.textField?.stringValue = node.url.lastPathComponent
            return header
        }
        let cell = outlineView.makeView(withIdentifier: BrowserCell.identifier, owner: nil) as? BrowserCell
            ?? BrowserCell()
        let playing = !node.isFolder && delegate?.browserIsPlaying(node.url) == true
        cell.configure(
            name: node.isFolder ? node.url.lastPathComponent : node.url.deletingPathExtension().lastPathComponent,
            isFolder: node.isFolder, playing: playing,
            rating: node.isFolder ? nil : delegate?.browserRating(for: node.url)
        )
        cell.toolTip = node.url.lastPathComponent
        return cell
    }

    private static let headerIdentifier = NSUserInterfaceItemIdentifier("LibraryHeader")

    private static func headerCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = headerIdentifier
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard let node = outline.item(atRow: row) as? Node else { return }
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = node
            menu.addItem(item)
        }
        if node.isFolder {
            add("Play Folder", #selector(playFolder(_:)))
            add("Use as Move Folder", #selector(useAsMoveFolder(_:)))
            add("Find Duplicates…", #selector(findDuplicates(_:)))
        } else {
            add("Play", #selector(play(_:)))
            add("Add to Queue", #selector(addToQueue(_:)))
        }
        menu.addItem(.separator())
        add("Show in Finder", #selector(reveal(_:)))
        if !node.isFolder {
            menu.addItem(.separator())
            add("Move to Trash", #selector(trash(_:)))
        }
    }

    private func node(_ sender: NSMenuItem) -> Node? { sender.representedObject as? Node }

    @objc private func play(_ sender: NSMenuItem) { node(sender).map { delegate?.browserPlay($0.url) } }
    @objc private func playFolder(_ sender: NSMenuItem) { node(sender).map { delegate?.browserPlayFolder($0.url) } }
    @objc private func addToQueue(_ sender: NSMenuItem) { node(sender).map { delegate?.browserAddToQueue($0.url) } }
    @objc private func trash(_ sender: NSMenuItem) { node(sender).map { delegate?.browserTrash($0.url) } }
    @objc private func useAsMoveFolder(_ sender: NSMenuItem) {
        node(sender).map { delegate?.browserUseAsMoveFolder($0.url) }
    }
    @objc private func findDuplicates(_ sender: NSMenuItem) {
        node(sender).map { delegate?.browserFindDuplicates($0.url) }
    }
    @objc private func reveal(_ sender: NSMenuItem) {
        node(sender).map { NSWorkspace.shared.activateFileViewerSelecting([$0.url]) }
    }
}

/// Plain Left and Right Arrow collapse and expand folders, as in Finder, before menu shortcuts see them.
private final class BrowserOutline: NSOutlineView {
    private var fitting = false

    /// Keeps the one column as wide as the list, even after being laid out while hidden.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !fitting else { return }
        fitting = true
        sizeLastColumnToFit()
        fitting = false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let plain = event.modifierFlags.intersection(Shortcut.allowedModifiers).isEmpty
        if plain, window?.firstResponder === self,
           let key = event.charactersIgnoringModifiers, key == "\u{F702}" || key == "\u{F703}" {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// One library row in Finder’s sidebar style: a tinted symbol, the name, and a video’s rating.
private final class BrowserCell: NSTableCellView {
    private enum IconKind: Equatable { case playing, folder, video }

    static let identifier = NSUserInterfaceItemIdentifier("BrowserCell")
    private static let playImage = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Playing")
    private static let folderImage = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
    private static let videoImage = NSImage(systemSymbolName: "film", accessibilityDescription: nil)

    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let stars = NSTextField(labelWithString: "")
    private var iconKind: IconKind?

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stars.font = .systemFont(ofSize: 9)
        stars.textColor = .secondaryLabelColor
        stars.setContentHuggingPriority(.required, for: .horizontal)
        stars.setContentCompressionResistancePriority(.required, for: .horizontal)
        imageView = icon
        textField = name
        for view in [icon, name, stars] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            stars.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 6),
            stars.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stars.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(name text: String, isFolder: Bool, playing: Bool, rating: Rating?) {
        if name.stringValue != text { name.stringValue = text }
        let kind: IconKind = playing ? .playing : isFolder ? .folder : .video
        if iconKind != kind {
            iconKind = kind
            name.font = .systemFont(ofSize: NSFont.systemFontSize, weight: playing ? .semibold : .regular)
            icon.image = switch kind {
            case .playing: Self.playImage
            case .folder: Self.folderImage
            case .video: Self.videoImage
            }
        }
        let ratingText = rating?.stars ?? ""
        if stars.stringValue != ratingText { stars.stringValue = ratingText }
        stars.setAccessibilityLabel(rating.map(\.spokenName))
    }
}
