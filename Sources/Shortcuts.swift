import AppKit

/// A menu key equivalent: a lowercase key and its modifiers.
struct Shortcut: Equatable {
    var key: String
    var modifiers: NSEvent.ModifierFlags

    static let none = Shortcut(key: "", modifiers: [])
    static let allowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    init(key: String, modifiers: NSEvent.ModifierFlags = []) {
        self.key = key
        self.modifiers = modifiers.intersection(Self.allowedModifiers)
    }

    init?(stored: String) {
        guard let split = stored.firstIndex(of: ":"), let raw = UInt(stored[..<split]) else { return nil }
        self.init(key: String(stored[stored.index(after: split)...]), modifiers: .init(rawValue: raw))
    }

    var stored: String { "\(modifiers.rawValue):\(key)" }
    var isEmpty: Bool { key.isEmpty }

    var display: String {
        guard !key.isEmpty else { return "" }
        let symbols: [(NSEvent.ModifierFlags, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
        ]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + Self.name(of: key)
    }

    static func name(of key: String) -> String {
        let names: [String: String] = [
            " ": "Space", "\r": "↩", "\u{8}": "⌫", "\t": "⇥", "\u{1B}": "⎋",
            "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→",
            "\u{F728}": "⌦", "\u{F729}": "↖", "\u{F72B}": "↘", "\u{F72C}": "⇞", "\u{F72D}": "⇟",
        ]
        if let name = names[key] { return name }
        if let scalar = key.unicodeScalars.first, (0xF704...0xF70F).contains(scalar.value) {
            return "F\(scalar.value - 0xF703)"
        }
        return key.uppercased()
    }

    /// Reads the shortcut a key press makes. Shift stays a modifier rather than changing the key.
    static func from(_ event: NSEvent) -> Shortcut? {
        guard var key = event.characters(byApplyingModifiers: [])?.lowercased(), !key.isEmpty else { return nil }
        if key == "\u{7F}" { key = "\u{8}" }
        if key == "\u{3}" { key = "\r" }
        return Shortcut(key: key, modifiers: event.modifierFlags)
    }
}

enum ShortcutAction: String, CaseIterable {
    case playPause, skipBack, skipForward, previousVideo, nextVideo, replay, playSelected, shuffle
    case volumeUp, volumeDown, mute
    case rate0, rate1, rate2, rate3, rate4, rate5
    case move1, move2, move3, move4, move5, move6, move7, move8, move9, undoMove, moveToTrash
    case showQueue, showLibrary, toggleSidebar, removeFromQueue
    case openFolder, openVideos, queueFolder, findDuplicates, revealInFinder, savePlaylist

    static let sections: [(String, [ShortcutAction])] = [
        ("Playback", [
            .playPause, .skipBack, .skipForward, .previousVideo, .nextVideo, .replay, .playSelected, .shuffle,
            .volumeUp, .volumeDown, .mute,
        ]),
        ("Rating", [.rate0, .rate1, .rate2, .rate3, .rate4, .rate5]),
        ("Sorting", [.move1, .move2, .move3, .move4, .move5, .move6, .move7, .move8, .move9, .undoMove, .moveToTrash]),
        ("Sidebar", [.showQueue, .showLibrary, .toggleSidebar, .removeFromQueue]),
        ("File", [.openFolder, .openVideos, .queueFolder, .findDuplicates, .revealInFinder, .savePlaylist]),
    ]

    static func move(_ index: Int) -> ShortcutAction? {
        [.move1, .move2, .move3, .move4, .move5, .move6, .move7, .move8, .move9].dropFirst(index).first
    }

    static func rate(_ rating: Rating) -> ShortcutAction {
        [.rate0, .rate1, .rate2, .rate3, .rate4, .rate5][Int(rating.rawValue)]
    }

    var identifier: NSUserInterfaceItemIdentifier { .init("shortcut." + rawValue) }

    var title: String {
        switch self {
        case .playPause: "Play or Pause"
        case .skipBack: "Skip Back"
        case .skipForward: "Skip Forward"
        case .previousVideo: "Previous Video"
        case .nextVideo: "Next Video"
        case .replay: "Replay Video"
        case .playSelected: "Play Selected Item"
        case .shuffle: "Shuffle"
        case .volumeUp: "Volume Up"
        case .volumeDown: "Volume Down"
        case .mute: "Mute"
        case .rate0: "No Rating"
        case .rate1, .rate2, .rate3, .rate4, .rate5:
            String(repeating: "★", count: Int(rawValue.dropFirst(4)) ?? 0)
        case .move1, .move2, .move3, .move4, .move5, .move6, .move7, .move8, .move9:
            "Move to Folder \(rawValue.dropFirst(4))"
        case .undoMove: "Undo Move"
        case .moveToTrash: "Move to Trash"
        case .showQueue: "Show Queue"
        case .showLibrary: "Show Library"
        case .toggleSidebar: "Show or Hide Sidebar"
        case .removeFromQueue: "Remove from Queue"
        case .openFolder: "Open Folder"
        case .openVideos: "Open Videos"
        case .queueFolder: "Queue Folder"
        case .findDuplicates: "Find Duplicates"
        case .revealInFinder: "Show in Finder"
        case .savePlaylist: "Save Playlist"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .playPause: Shortcut(key: " ")
        case .skipBack: Shortcut(key: "\u{F702}")
        case .skipForward: Shortcut(key: "\u{F703}")
        case .previousVideo: Shortcut(key: "[", modifiers: .command)
        case .nextVideo: Shortcut(key: "]", modifiers: .command)
        case .replay: Shortcut(key: "r", modifiers: .command)
        case .playSelected: Shortcut(key: "\r")
        case .shuffle: .none
        case .volumeUp: Shortcut(key: "\u{F700}", modifiers: .command)
        case .volumeDown: Shortcut(key: "\u{F701}", modifiers: .command)
        case .mute: Shortcut(key: "\u{F701}", modifiers: [.command, .option])
        case .rate0, .rate1, .rate2, .rate3, .rate4, .rate5: Shortcut(key: String(rawValue.dropFirst(4)))
        case .move1, .move2, .move3, .move4, .move5, .move6, .move7, .move8, .move9:
            Shortcut(key: String(rawValue.dropFirst(4)), modifiers: .option)
        case .undoMove: Shortcut(key: "z", modifiers: .command)
        case .moveToTrash: Shortcut(key: "\u{8}", modifiers: .command)
        case .showQueue: Shortcut(key: "1", modifiers: .command)
        case .showLibrary: Shortcut(key: "2", modifiers: .command)
        case .toggleSidebar: Shortcut(key: "l", modifiers: [.command, .shift])
        case .removeFromQueue: Shortcut(key: "\u{8}")
        case .openFolder: Shortcut(key: "o", modifiers: [.command, .shift])
        case .openVideos: Shortcut(key: "o", modifiers: .command)
        case .queueFolder: .none
        case .findDuplicates: Shortcut(key: "d", modifiers: [.command, .shift])
        case .revealInFinder: Shortcut(key: "r", modifiers: [.command, .shift])
        case .savePlaylist: Shortcut(key: "s", modifiers: .command)
        }
    }

    var shortcut: Shortcut {
        guard let stored = Shortcuts.overrides[rawValue] else { return defaultShortcut }
        return Shortcut(stored: stored) ?? defaultShortcut
    }

    func tooltip(_ base: String) -> String {
        let key = shortcut.display
        return key.isEmpty ? base : "\(base) (\(key))"
    }
}

enum Shortcuts {
    private static let key = Preferences.shortcuts

    static var overrides: [String: String] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    static func set(_ shortcut: Shortcut, for action: ShortcutAction) {
        var stored = overrides
        stored[action.rawValue] = shortcut == action.defaultShortcut ? nil : shortcut.stored
        UserDefaults.standard.set(stored, forKey: key)
    }

    static func resetAll() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func action(using shortcut: Shortcut) -> ShortcutAction? {
        guard !shortcut.isEmpty else { return nil }
        return ShortcutAction.allCases.first { $0.shortcut == shortcut }
    }

    /// Gives a menu item an action’s current shortcut.
    static func apply(_ action: ShortcutAction, to item: NSMenuItem) {
        let shortcut = action.shortcut
        item.identifier = action.identifier
        item.keyEquivalent = shortcut.key
        item.keyEquivalentModifierMask = shortcut.modifiers
    }

    /// Updates every tagged item in a menu tree after shortcuts change.
    static func refresh(_ menu: NSMenu) {
        for item in menu.items {
            if let id = item.identifier?.rawValue, id.hasPrefix("shortcut."),
               let action = ShortcutAction(rawValue: String(id.dropFirst(9))) {
                apply(action, to: item)
            }
            if let submenu = item.submenu { refresh(submenu) }
        }
    }

    /// The title of a fixed menu item that already uses this shortcut, such as Quit.
    static func reservedTitle(for shortcut: Shortcut, in menu: NSMenu?) -> String? {
        for item in menu?.items ?? [] {
            // Items with the fn modifier, such as Enter Full Screen, never clash with a recorded shortcut.
            if item.identifier?.rawValue.hasPrefix("shortcut.") != true, !item.keyEquivalent.isEmpty,
               !item.keyEquivalentModifierMask.contains(.function),
               Shortcut(key: item.keyEquivalent.lowercased(), modifiers: item.keyEquivalentModifierMask
                   .union(item.keyEquivalent != item.keyEquivalent.lowercased() ? .shift : [])) == shortcut {
                return item.title
            }
            if let found = reservedTitle(for: shortcut, in: item.submenu) { return found }
        }
        return nil
    }
}

/// A button that records the next key press as a shortcut.
final class ShortcutRecorder: NSButton {
    var shortcut = Shortcut.none {
        didSet { refreshTitle() }
    }
    var onRecord: ((Shortcut) -> Void)?
    private var recording = false {
        didSet { refreshTitle() }
    }

    init() {
        super.init(frame: .zero)
        bezelStyle = .push
        controlSize = .small
        font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        target = self
        action = #selector(startRecording)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 112).isActive = true
        refreshTitle()
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        recording = false
        return super.resignFirstResponder()
    }

    @objc private func startRecording() {
        recording = true
        window?.makeFirstResponder(self)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        record(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { return super.keyDown(with: event) }
        record(event)
    }

    private func record(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(Shortcut.allowedModifiers)
        recording = false
        if event.keyCode == 53, modifiers.isEmpty { return }
        guard let shortcut = Shortcut.from(event) else { return }
        onRecord?(shortcut)
    }

    private func refreshTitle() {
        title = recording ? "Type Shortcut" : (shortcut.isEmpty ? "None" : shortcut.display)
        contentTintColor = recording ? .controlAccentColor : (shortcut.isEmpty ? .tertiaryLabelColor : nil)
        setAccessibilityValue(shortcut.isEmpty ? "None" : shortcut.display)
    }
}
