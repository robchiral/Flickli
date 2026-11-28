import AppKit

@MainActor
protocol SettingsDelegate: AnyObject {
    /// The open library’s name, or nil without one.
    var libraryName: String? { get }
    var canChangeLibraryData: Bool { get }
    func preferencesDidChange()
    func shortcutsDidChange()
    func removeLibraryFile()
    func clearRatings()
    func resetSettings()
}

@MainActor
final class SettingsWindow: NSObject {
    weak var delegate: SettingsDelegate?
    let window: NSWindow
    private let skipPopup = NSPopUpButton()
    private let subfolders = NSButton(checkboxWithTitle: "Include videos in subfolders", target: nil, action: nil)
    private let advance = NSButton(checkboxWithTitle: "Play the next video after rating", target: nil, action: nil)
    private let library = NSTextField(labelWithString: "")
    private let removeFile = NSButton(title: "Remove Saved Playlists and Move Folder…", target: nil, action: nil)
    private let clearRatings = NSButton(title: "Clear Ratings…", target: nil, action: nil)
    private let reset = NSButton(title: "Reset Settings…", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let shortcutStatus = NSTextField(wrappingLabelWithString: "")
    private var recorders: [ShortcutAction: ShortcutRecorder] = [:]
    private var working = false

    override init() {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        window = NSWindow(contentViewController: tabs)
        super.init()

        for seconds in Preferences.skipChoices {
            skipPopup.addItem(withTitle: "\(seconds) seconds")
            skipPopup.lastItem?.tag = seconds
        }
        for (control, action) in [
            (skipPopup as NSControl, #selector(changePreference)), (subfolders, #selector(changePreference)),
            (advance, #selector(changePreference)), (removeFile, #selector(confirmRemoveFile)),
            (clearRatings, #selector(confirmClearRatings)), (reset, #selector(confirmReset)),
        ] {
            control.target = self
            control.action = action
        }
        library.lineBreakMode = .byTruncatingMiddle
        library.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byWordWrapping
        status.preferredMaxLayoutWidth = 320
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let progress = NSStackView(views: [spinner, status])
        progress.spacing = 6

        let general = Self.grid([
            [Self.label("Skip interval:"), skipPopup],
            [nil, Self.note("Left Arrow and Right Arrow skip this far.")],
            [Self.label("Queue:"), subfolders],
            [Self.label("Rating:"), advance],
        ], spaceAbove: [2: 10])
        let data = Self.grid([
            [Self.label("Library:"), library],
            [nil, removeFile],
            [nil, Self.note("Deletes the .flickli.json file that Flickli keeps in the library folder.")],
            [nil, clearRatings],
            [nil, Self.note("Removes the rating from every video in the library.")],
            [Self.label("This Mac:"), reset],
            [nil, Self.note("Restores default settings, shortcuts, window size, sidebar, and volume.")],
            [nil, progress],
        ], spaceAbove: [1: 8, 3: 8, 5: 18, 7: 8])
        tabs.addTabViewItem(Self.tab("General", "gearshape") { general })
        tabs.addTabViewItem(Self.tab("Shortcuts", "command") { [unowned self] in shortcutsPane() })
        tabs.addTabViewItem(Self.tab("Data", "externaldrive") { data })

        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("Settings")
    }

    func show() {
        refresh()
        window.makeKeyAndOrderFront(nil)
    }

    /// Reads settings and library state again.
    func refresh() {
        skipPopup.selectItem(withTag: Int(Preferences.skip))
        subfolders.state = Preferences.subfolders ? .on : .off
        advance.state = Preferences.advancesAfterRating ? .on : .off
        let name = delegate?.libraryName
        library.stringValue = name.map { "“\($0)”" } ?? "No library open"
        library.textColor = name == nil ? .secondaryLabelColor : .labelColor
        let enabled = delegate?.canChangeLibraryData == true && !working
        removeFile.isEnabled = enabled
        clearRatings.isEnabled = enabled
        for (action, recorder) in recorders { recorder.shortcut = action.shortcut }
    }

    func showStatus(_ text: String, working: Bool = false) {
        self.working = working
        status.stringValue = text
        if working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        refresh()
    }

    @objc private func changePreference() {
        let defaults = UserDefaults.standard
        defaults.set(skipPopup.selectedTag(), forKey: Preferences.skipSeconds)
        defaults.set(subfolders.state == .on, forKey: Preferences.includeSubfolders)
        defaults.set(advance.state == .on, forKey: Preferences.advanceAfterRating)
        delegate?.preferencesDidChange()
    }

    // MARK: Shortcuts

    private func shortcutsPane() -> NSView {
        var rows: [[NSView?]] = []
        var headers: [Int] = []
        for (section, actions) in ShortcutAction.sections {
            headers.append(rows.count)
            let header = NSTextField(labelWithString: section)
            header.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            rows.append([header, nil, nil])
            for action in actions {
                let recorder = ShortcutRecorder()
                recorder.onRecord = { [weak self] in self?.record($0, for: action) }
                recorder.setAccessibilityLabel(action.title)
                recorders[action] = recorder
                let clear = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill",
                                                    accessibilityDescription: "Clear \(action.title)") ?? NSImage(),
                                     target: self, action: #selector(clearShortcut(_:)))
                clear.isBordered = false
                clear.contentTintColor = .tertiaryLabelColor
                clear.tag = ShortcutAction.allCases.firstIndex(of: action) ?? 0
                clear.toolTip = "Clear"
                rows.append([NSTextField(labelWithString: action.title), recorder, clear])
            }
        }
        let grid = NSGridView(views: rows.map { $0.map { $0 ?? NSGridCell.emptyContentView } })
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        for (index, row) in headers.enumerated() {
            grid.row(at: row).mergeCells(in: NSRange(location: 0, length: 3))
            grid.cell(atColumnIndex: 0, rowIndex: row).xPlacement = .leading
            grid.row(at: row).topPadding = index == 0 ? 0 : 12
            grid.row(at: row).bottomPadding = 2
        }
        grid.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(grid)
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let restore = NSButton(title: "Restore Defaults", target: self, action: #selector(restoreShortcuts))
        shortcutStatus.textColor = .secondaryLabelColor
        shortcutStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        shortcutStatus.preferredMaxLayoutWidth = 280
        let footer = NSStackView(views: [restore, shortcutStatus])
        footer.spacing = 10
        footer.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(scroll)
        container.addSubview(footer)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            grid.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
            grid.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 360),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            footer.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            container.widthAnchor.constraint(equalToConstant: 480)
        ])
        return container
    }

    private func record(_ shortcut: Shortcut, for action: ShortcutAction) {
        if let owner = Shortcuts.reservedTitle(for: shortcut, in: NSApp.mainMenu) {
            shortcutStatus.stringValue = "\(shortcut.display) is used by \(owner)."
            NSSound.beep()
            return
        }
        var note = ""
        if let other = Shortcuts.action(using: shortcut), other != action {
            Shortcuts.set(.none, for: other)
            note = "\(shortcut.display) was removed from \(other.title)."
        }
        Shortcuts.set(shortcut, for: action)
        shortcutStatus.stringValue = note
        refresh()
        delegate?.shortcutsDidChange()
    }

    @objc private func clearShortcut(_ sender: NSButton) {
        guard ShortcutAction.allCases.indices.contains(sender.tag) else { return }
        Shortcuts.set(.none, for: ShortcutAction.allCases[sender.tag])
        shortcutStatus.stringValue = ""
        refresh()
        delegate?.shortcutsDidChange()
    }

    @objc private func restoreShortcuts() {
        Shortcuts.resetAll()
        shortcutStatus.stringValue = "Shortcuts restored to their defaults."
        refresh()
        delegate?.shortcutsDidChange()
    }

    @objc private func confirmRemoveFile() {
        confirm("Remove saved playlists and the move folder from this library?",
                "Flickli deletes its .flickli.json file. Your videos are not changed.", button: "Remove") {
            $0.removeLibraryFile()
        }
    }

    @objc private func confirmClearRatings() {
        confirm("Clear the ratings of every video in this library?",
                "This includes videos in subfolders. It can’t be undone.", button: "Clear Ratings") {
            $0.clearRatings()
        }
    }

    @objc private func confirmReset() {
        confirm("Reset Flickli’s settings?",
                "Settings, shortcuts, window size, sidebar, and volume return to their defaults. "
                    + "Library files are not changed.",
                button: "Reset") {
            $0.resetSettings()
        }
    }

    private func confirm(
        _ title: String, _ detail: String, button: String, then action: @escaping (SettingsDelegate) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        Task {
            guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn, let delegate else { return }
            action(delegate)
        }
    }

    private static func tab(_ label: String, _ symbol: String, content: @escaping () -> NSView) -> NSTabViewItem {
        let controller = LazyPane(content: content)
        controller.title = label
        let item = NSTabViewItem(viewController: controller)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        return item
    }

    private static func grid(_ rows: [[NSView?]], spaceAbove: [Int: CGFloat]) -> NSView {
        let grid = NSGridView(views: rows.map { $0.map { $0 ?? NSGridCell.emptyContentView } })
        for (row, space) in spaceAbove { grid.row(at: row).topPadding = space }
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 30),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -30),
            container.widthAnchor.constraint(equalToConstant: 480)
        ])
        return container
    }

    private static func label(_ text: String) -> NSTextField {
        NSTextField(labelWithString: text)
    }

    private static func note(_ text: String) -> NSTextField {
        let note = NSTextField(wrappingLabelWithString: text)
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 320
        return note
    }
}

/// Builds its view the first time its tab is shown, so Settings opens without building every pane.
private final class LazyPane: NSViewController {
    private let content: () -> NSView

    init(content: @escaping () -> NSView) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let built = content()
        built.layoutSubtreeIfNeeded()
        preferredContentSize = built.fittingSize
        view = built
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
