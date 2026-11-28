// Runs the real controller, follows scripted steps, and saves PNGs of the window.
// Run with: ./scripts/snapshot.sh [steps...]
//
// Steps:
//   open:<path>[,<path>]   open like Finder’s Open With
//   drop:<path>[,<path>]   drop onto the window
//   menu:<Menu>/<Item>     choose a menu item; titles match by prefix
//   key:<key>[:cmd,opt,shift,ctrl]   send a key; names: space left right up down esc return
//   wait:<seconds>         let playback and disk work run
//   snap:<file.png>        save the frontmost window, sheet, or alert
//   click:<title>          press the button with this title in any open window or sheet
//   tab:<label>            switch the Settings window to this tab
//   size:<width>x<height>  resize the window content
//   grey                   grey video backdrop, since video frames do not render in snapshots
//   light                  use the light appearance
//   activate               bring the app forward, which full screen and some menu items need
//   status                 print visible text
//   player                 print playback rate, time, and volume
//   menus                  print the menu bar with shortcuts and states
//   frames:<class>         print frames of views whose class name contains this text
//   divider:<x>            move the sidebar divider to x, as dragging it does
//   tables                 print the size, column widths, and row count of each visible list
//   context:<title>        choose an item from the visible list’s context menu for the selected row
//   rightclick:<video|row number>   right-click the video or a queue row and print the menu that opens
//   volume:<0…1>[,muted]   set the player’s volume directly
//   hover                  move the pointer over the video so the playback bar appears
import AppKit
import AVKit

final class Drag: NSObject, NSDraggingInfo {
    private let pasteboard = NSPasteboard(name: NSPasteboard.Name("flickli-snapshot-\(UUID().uuidString)"))
    private let window: NSWindow?

    init(_ urls: [URL], window: NSWindow?) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        self.window = window
    }

    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingDestinationWindow: NSWindow? { window }

    var draggingSourceOperationMask: NSDragOperation { .every }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation { get { .default } set {} }
    var animatesToDestination: Bool { get { false } set {} }
    var numberOfValidItemsForDrop: Int { get { 1 } set {} }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

@MainActor func playerWindow() -> NSWindow? {
    NSApp.windows.first { $0.isVisible && $0.toolbar?.identifier == "Player" }
}

@MainActor func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
    guard let view else { return [] }
    return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
}

@MainActor func snap(_ path: String) {
    let front = NSApp.orderedWindows.first { $0.isVisible && $0.styleMask.contains(.titled) }
    guard let window = NSApp.modalWindow ?? front?.attachedSheet ?? front,
          let frame = window.contentView?.superview else { return print("no window to snap") }
    frame.layoutSubtreeIfNeeded()
    guard let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
    frame.cacheDisplay(in: frame.bounds, to: image)
    try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("saved \(path) (\(Int(window.frame.width))×\(Int(window.frame.height)))")
}

@MainActor func title(_ item: NSMenuItem) -> String { item.submenu?.title ?? item.title }

@MainActor func item(_ path: [String], in menu: NSMenu?) -> (NSMenu, Int)? {
    guard let menu, let head = path.first else { return nil }
    menu.update()
    for (index, entry) in menu.items.enumerated() where title(entry).hasPrefix(head) {
        if path.count == 1 { return (menu, index) }
        if let found = item(Array(path.dropFirst()), in: entry.submenu) { return found }
    }
    return nil
}

@MainActor func printMenu(_ menu: NSMenu, indent: String = "") {
    menu.update()
    for entry in menu.items {
        if entry.isSeparatorItem { print(indent + "—"); continue }
        let flags = entry.keyEquivalentModifierMask
        let names: [(NSEvent.ModifierFlags, String)] = [(.function, "fn "), (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let keys: [String: String] = [" ": "Space", "\r": "↩", "\u{8}": "⌫", "\u{F702}": "←", "\u{F703}": "→",
                                      "\u{F700}": "↑", "\u{F701}": "↓"]
        let key = entry.keyEquivalent.isEmpty ? ""
            : "  " + names.filter { flags.contains($0.0) }.map(\.1).joined() + (keys[entry.keyEquivalent] ?? entry.keyEquivalent.uppercased())
        let notes = (entry.state == .on ? "  ✓" : "") + (entry.isEnabled ? "" : "  (off)") + (entry.isHidden ? "  (hidden)" : "")
        print(indent + title(entry) + key + notes)
        if let submenu = entry.submenu { printMenu(submenu, indent: indent + "    ") }
    }
}

@MainActor func send(_ spec: String) {
    let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    let named = ["space": " ", "left": "\u{F702}", "right": "\u{F703}", "up": "\u{F700}", "down": "\u{F701}",
                 "esc": "\u{1B}", "return": "\r"]
    let characters = named[parts[0]] ?? parts[0]
    let modifiers = parts.count > 1 ? parts[1] : ""
    var flags: NSEvent.ModifierFlags = []
    for (name, flag) in [("cmd", NSEvent.ModifierFlags.command), ("opt", .option), ("shift", .shift), ("ctrl", .control)]
    where modifiers.contains(name) { flags.insert(flag) }
    // US key codes, so the shortcut recorder reads the right key.
    let codes: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "9": 25, "7": 26, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
        "j": 38, "k": 40, "n": 45, "m": 46, " ": 49, "\r": 36, "\u{1B}": 53, "\u{F702}": 123,
        "\u{F703}": 124, "\u{F701}": 125, "\u{F700}": 126,
    ]
    let window = NSApp.keyWindow ?? NSApp.modalWindow ?? playerWindow()
    for type in [NSEvent.EventType.keyDown, .keyUp] {
        if let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: codes[characters] ?? 0
        ) { NSApp.sendEvent(event) }
    }
}

@MainActor func run(_ steps: [String]) async {
    try? await Task.sleep(for: .milliseconds(300))
    for step in steps {
        let split = step.split(separator: ":", maxSplits: 1).map(String.init)
        let argument = split.count > 1 ? split[1] : ""
        let paths = argument.split(separator: ",").map { URL(fileURLWithPath: String($0)) }
        switch split[0] {
        case "wait": try? await Task.sleep(for: .milliseconds(Int((Double(argument) ?? 1) * 1000)))
        case "snap": snap(argument)
        case "open": controller.application(NSApp, open: paths)
        case "drop":
            guard let host = views(NSView.self, in: playerWindow()?.contentView)
                .first(where: { $0.registeredDraggedTypes.contains(.fileURL) }) else { print("no drop target"); continue }
            let drag = Drag(paths, window: playerWindow())
            print("drop accepted: \(host.draggingEntered(drag) != [] && host.performDragOperation(drag))")
        case "menu":
            guard let (menu, index) = item(argument.split(separator: "/").map(String.init), in: NSApp.mainMenu) else {
                print("no menu item \(argument)")
                continue
            }
            if menu.items[index].isEnabled { menu.performActionForItem(at: index) } else { print("disabled: \(argument)") }
        case "key": send(argument)
        case "click":
            let windows = NSApp.windows.filter(\.isVisible) + NSApp.windows.compactMap(\.attachedSheet)
            let buttons = windows.flatMap { views(NSButton.self, in: $0.contentView) }
            if let button = buttons.first(where: { $0.title == argument && $0.isEnabled }) {
                button.performClick(nil)
            } else {
                print("no enabled button \(argument)")
            }
        case "tab":
            let tabs = NSApp.windows.compactMap { $0.contentViewController as? NSTabViewController }.first
            if let index = tabs?.tabViewItems.firstIndex(where: { $0.label == argument }) {
                tabs?.selectedTabViewItemIndex = index
            }
        case "size":
            let size = argument.split(separator: "x").compactMap { Double($0) }
            if size.count == 2 { playerWindow()?.setContentSize(NSSize(width: size[0], height: size[1])) }
        case "grey":
            for view in views(NSView.self, in: playerWindow()?.contentView)
            where view.layer?.backgroundColor == NSColor.black.cgColor {
                view.layer?.backgroundColor = NSColor(white: 0.32, alpha: 1).cgColor
            }
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "activate":
            NSApp.activate(ignoringOtherApps: true)
            playerWindow()?.makeKeyAndOrderFront(nil)
        case "status":
            let window = playerWindow()
            print("title: \(window?.title ?? "-")\(window?.styleMask.contains(.fullScreen) == true ? " (full screen)" : "")")
            for label in views(NSTextField.self, in: playerWindow()?.contentView)
            where !label.stringValue.isEmpty && !label.isHiddenOrHasHiddenAncestor && label.alphaValue > 0 {
                print("  \(label.stringValue)")
            }
        case "player":
            let player = views(AVPlayerView.self, in: playerWindow()?.contentView).first?.player
            print(String(format: "rate %.1f, time %.2f s, volume %.2f%@",
                         player?.rate ?? 0, player?.currentTime().seconds ?? 0, player?.volume ?? 0,
                         player?.isMuted == true ? ", muted" : ""))
            if let bar = views(PlaybackBar.self, in: playerWindow()?.contentView).first {
                print(String(format: "playback bar alpha %.2f, volume slider %.2f, mute button %@, scrubber %.2f",
                             bar.alphaValue, bar.volumeSlider.doubleValue, bar.muteButton.toolTip ?? "-",
                             bar.scrubber.doubleValue))
            }
        case "hover":
            guard let window = playerWindow(),
                  let stage = views(AVPlayerView.self, in: window.contentView).first?.superview else { continue }
            let point = stage.convert(NSPoint(x: stage.bounds.midX, y: stage.bounds.midY), to: nil)
            if let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0
            ) {
                stage.mouseMoved(with: event)
            }
        case "volume":
            let player = views(AVPlayerView.self, in: playerWindow()?.contentView).first?.player
            player?.volume = Float(argument.split(separator: ",").first.flatMap { Double($0) } ?? 1)
            player?.isMuted = argument.hasSuffix(",muted")
        case "menus": if let menu = NSApp.mainMenu { printMenu(menu) }
        case "context":
            guard let list = views(NSTableView.self, in: playerWindow()?.contentView).first(where: { !$0.isHiddenOrHasHiddenAncestor }),
                  let menu = list.menu else { print("no visible list"); continue }
            menu.delegate?.menuNeedsUpdate?(menu)
            if let index = menu.items.firstIndex(where: { $0.title == argument }) {
                menu.performActionForItem(at: index)
            } else {
                print("no context item \(argument) in \(menu.items.map(\.title))")
            }
        case "rightclick":
            guard let window = playerWindow() else { continue }
            let target: NSView?
            let rect: NSRect
            if argument == "video" {
                target = views(AVPlayerView.self, in: window.contentView).first
                rect = target?.bounds ?? .zero
            } else {
                let table = views(NSTableView.self, in: window.contentView)
                    .first { !$0.isHiddenOrHasHiddenAncestor && !($0 is NSOutlineView) }
                target = table
                rect = table?.rect(ofRow: Int(argument) ?? 0) ?? .zero
            }
            guard let target else { print("nothing to right-click"); continue }
            // Finds the menu AppKit would show without opening it, which would block the run:
            // the view under the click, then each view above it, until one has a menu.
            let point = target.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            guard let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ), let frame = window.contentView?.superview else { continue }
            var view = frame.hitTest(frame.convert(point, from: nil))
            let base = class_getMethodImplementation(NSView.self, #selector(NSView.rightMouseDown(with:)))
            while let current = view {
                let own = class_getMethodImplementation(type(of: current), #selector(NSView.rightMouseDown(with:)))
                if let menu = current.menu(for: event) {
                    menu.delegate?.menuNeedsUpdate?(menu)
                    menu.update()
                    let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.isEnabled ? "" : " (off)") }
                    print("\(type(of: current)) menu: \(titles)")
                    break
                }
                if own != base { print("\(type(of: current)) handles right-clicks itself") }
                view = current.superview
            }
            if view == nil { print("no menu for a right-click on \(argument)") }
        case "frames":
            // Frames of views whose class name contains the argument, and of their subviews.
            for view in views(NSView.self, in: playerWindow()?.contentView) where String(describing: type(of: view)).contains(argument) {
                print("\(type(of: view)) \(view.frame) alpha \(view.alphaValue)")
                for child in views(NSView.self, in: view).dropFirst() { print("   \(type(of: child)) \(child.frame)") }
            }
        case "divider":
            // Moves the sidebar divider, as dragging it does.
            let split = views(NSSplitView.self, in: playerWindow()?.contentView).first
            split?.setPosition(CGFloat(Double(argument) ?? 260), ofDividerAt: 0)
            print("divider -> panes \(split?.arrangedSubviews.map { Int($0.frame.width) } ?? [])")
        case "layout":
            // Width constraints acting on the sidebar and on the player, for layout debugging.
            let split = views(NSSplitView.self, in: playerWindow()?.contentView).first
            for (index, pane) in (split?.arrangedSubviews ?? []).enumerated() {
                print("pane \(index) width \(Int(pane.frame.width))")
                for constraint in pane.constraintsAffectingLayout(for: .horizontal) {
                    print("   \(constraint.priority.rawValue) \(constraint)")
                }
            }
            if let player = views(AVPlayerView.self, in: playerWindow()?.contentView).first {
                print("player intrinsic \(player.intrinsicContentSize), compression \(player.contentCompressionResistancePriority(for: .horizontal).rawValue), hugging \(player.contentHuggingPriority(for: .horizontal).rawValue)")
            }
        case "tables":
            for table in views(NSTableView.self, in: playerWindow()?.contentView) where !table.isHiddenOrHasHiddenAncestor {
                print("\(type(of: table)): frame width \(Int(table.frame.width)), column widths \(table.tableColumns.map { Int($0.width) }), rows \(table.numberOfRows), selected \(table.selectedRow)")
            }
        default: print("unknown step \(step)")
        }
    }
    UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
    exit(0)
}

// Start from default settings so snapshots match between runs.
UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
let application = NSApplication.shared
let controller = FlickliController()
application.setActivationPolicy(.regular)
application.delegate = controller
let steps = Array(CommandLine.arguments.dropFirst())
Task { @MainActor in await run(steps) }
application.run()
