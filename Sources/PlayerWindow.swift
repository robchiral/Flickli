import AppKit
import AVKit
import AVFoundation

enum IdleState {
    case start, scanning, ended
}

enum PanelMode: Int {
    case queue, library
}

/// The main window, laid out like Finder: a glass sidebar on the leading edge and the video beside it.
@MainActor
final class PlayerWindow: NSObject, NSToolbarDelegate, NSWindowDelegate {
    let window: NSWindow
    let playerView = AVPlayerView()
    let playbackBar: PlaybackBar
    let table: NSTableView = FittingTableView()
    let rating = NSLevelIndicator()
    let openMenu = NSMenu(title: "Open")
    let moveMenu = NSMenu(title: "Move to")
    let ratingMenu = NSMenu(title: "Rating")
    let videoMenu = NSMenu(title: "Video")
    let openItem = NSMenuToolbarItem(itemIdentifier: .open)
    let moveItem = NSMenuToolbarItem(itemIdentifier: .move)
    let trashItem = NSToolbarItem(itemIdentifier: .trash)
    let browser = LibraryBrowser()
    let shuffleButton = NSButton()
    let repeatButton = NSButton()
    let openFolderButton = NSButton(title: "Open Folder…", target: nil, action: nil)
    let openVideosButton = NSButton(title: "Open Videos…", target: nil, action: nil)
    let playQueueButton = NSButton(title: "Play from Start", target: nil, action: nil)
    var onDrop: (([URL]) -> Bool)? {
        get { splitView.onDrop }
        set { splitView.onDrop = newValue }
    }
    var isSidebarVisible: Bool { !sidebarPane.isCollapsed }
    var panelMode: PanelMode { PanelMode(rawValue: panelSwitch.selectedSegment) ?? .queue }
    private let ratingItem = NSToolbarItem(itemIdentifier: .rating)
    private let split = NSSplitViewController()
    private let splitView = DropSplitView()
    private let sidebarPane: NSSplitViewItem
    private let stage = StageView()
    private let queueCount = NSTextField(labelWithString: "")
    private let emptyView: NSStackView
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptyDetail = NSTextField(wrappingLabelWithString: "")
    private let emptyButtons: NSStackView
    private let spinner = NSProgressIndicator()
    private let hud = HUDView()
    private let panelSwitch = NSSegmentedControl(
        labels: ["Queue", "Library"], trackingMode: .selectOne, target: nil, action: nil
    )
    private let queuePanel = NSView()
    private var displayedRepeatMode: RepeatMode?
    private var displayedShuffle: Bool?
    private var idle: IdleState?
    private var isPlayingVideo = false
    private var pointerInBar = false
    private var barVisible = false
    private var barHideTask: Task<Void, Never>?
    private var sidebarVisibleBeforeFullScreen: Bool?
    private var initialSidebarWidth = PlayerWindow.sidebarWidth
    private static let defaultSize = NSSize(width: 1040, height: 640)
    private static let sidebarWidth: CGFloat = 260

    var emptyMessage = "" {
        didSet { if emptyMessage != oldValue { refreshEmptyDetail() } }
    }

    init(player: AVPlayer) {
        window = VideoWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "Flickli"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 680, height: 380)

        playbackBar = PlaybackBar(player: player)

        playerView.player = player
        playerView.controlsStyle = .none
        playerView.videoGravity = .resizeAspect
        playerView.updatesNowPlayingInfoCenter = false
        playerView.allowsPictureInPicturePlayback = false
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            playerView.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }

        // Toolbar symbols share one size and weight, as in Finder.
        Self.toolbarButton(openItem, "folder", "Open")
        Self.toolbarButton(moveItem, "arrow.forward.folder", "Move to")
        Self.toolbarButton(trashItem, "trash", "Move to Trash")
        openItem.menu = openMenu
        moveItem.menu = moveMenu

        rating.levelIndicatorStyle = .rating
        rating.minValue = 0
        rating.maxValue = Double(Rating.maximum)
        rating.isEditable = true
        rating.placeholderVisibility = .always
        rating.ratingImage = Self.glyph("star.fill", size: 10, color: .labelColor)
        rating.ratingPlaceholderImage = Self.glyph("circle.fill", size: 3, color: .tertiaryLabelColor, canvas: 10)
        rating.setAccessibilityLabel("Rating")
        rating.translatesAutoresizingMaskIntoConstraints = false
        let starSize = rating.ratingImage?.size ?? NSSize(width: 12, height: 12)
        NSLayoutConstraint.activate([
            rating.widthAnchor.constraint(equalToConstant: starSize.width * CGFloat(Rating.maximum)),
            rating.heightAnchor.constraint(equalToConstant: starSize.height + 2)
        ])
        ratingItem.view = rating
        ratingItem.label = "Rating"
        let ratingForm = NSMenuItem(title: "Rating", action: nil, keyEquivalent: "")
        ratingForm.submenu = ratingMenu
        ratingItem.menuFormRepresentation = ratingForm
        playerView.menu = videoMenu

        // Video stage. Without a video it shows the window background, like an empty Finder window.
        let emptyIcon = NSImageView()
        emptyIcon.image = NSImage(systemSymbolName: "film.stack", accessibilityDescription: nil)
        emptyIcon.symbolConfiguration = .init(pointSize: 40, weight: .ultraLight)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        emptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyTitle.textColor = .secondaryLabelColor
        emptyDetail.textColor = .tertiaryLabelColor
        emptyDetail.alignment = .center
        emptyDetail.preferredMaxLayoutWidth = 340
        Self.styleProminent(openFolderButton)
        Self.styleProminent(playQueueButton)
        if #available(macOS 26, *) { openVideosButton.bezelStyle = .glass }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        emptyButtons = Self.stack([openFolderButton, openVideosButton, playQueueButton], spacing: 8)
        emptyView = Self.stack([emptyIcon, emptyTitle, emptyDetail, spinner, emptyButtons], axis: .vertical, spacing: 6)
        emptyView.alignment = .centerX
        emptyView.setCustomSpacing(12, after: emptyIcon)
        emptyView.setCustomSpacing(18, after: emptyDetail)
        Self.pin(playerView, to: stage)
        emptyView.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(emptyView)
        playbackBar.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(playbackBar)
        hud.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(hud)
        let preferredBarWidth = playbackBar.widthAnchor.constraint(equalTo: stage.widthAnchor, constant: -28)
        preferredBarWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            emptyView.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            emptyView.centerYAnchor.constraint(equalTo: stage.centerYAnchor, constant: -10),
            emptyView.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -40),
            playbackBar.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            playbackBar.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -14),
            playbackBar.widthAnchor.constraint(lessThanOrEqualToConstant: PlaybackBar.maxWidth),
            playbackBar.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -28),
            preferredBarWidth,
            hud.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            hud.topAnchor.constraint(equalTo: stage.topAnchor, constant: 18),
            hud.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -40)
        ])
        let videoPane = VideoPane(stage: stage)

        // Sidebar: the queue, or the library as a folder tree, in Finder’s source list style.
        Self.inlineButton(shuffleButton, "shuffle", "Shuffle")
        Self.inlineButton(repeatButton, "repeat", RepeatMode.off.title)
        queueCount.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        queueCount.textColor = .secondaryLabelColor
        queueCount.lineBreakMode = .byTruncatingTail
        queueCount.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let queueColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Video"))
        queueColumn.resizingMask = .autoresizingMask
        table.addTableColumn(queueColumn)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .sourceList
        table.headerView = nil
        table.rowHeight = 28
        table.allowsMultipleSelection = true
        table.backgroundColor = .clear
        table.setAccessibilityLabel("Queue")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        let header = Self.stack([queueCount, NSView(), shuffleButton, repeatButton], spacing: 6)
        header.setCustomSpacing(10, after: shuffleButton)
        header.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 16)
        for child in [header, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            queuePanel.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: queuePanel.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: queuePanel.trailingAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: queuePanel.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 24),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: queuePanel.bottomAnchor)
        ])
        panelSwitch.segmentDistribution = .fillEqually
        // Stretch with the sidebar instead of pulling it to the control’s own width.
        panelSwitch.setContentHuggingPriority(.init(1), for: .horizontal)
        panelSwitch.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        panelSwitch.selectedSegment = UserDefaults.standard.integer(forKey: Preferences.sidebarPanel)
        panelSwitch.setAccessibilityLabel("Sidebar content")
        let sidebarView = NSView()
        for child in [panelSwitch, queuePanel, browser.view] {
            child.translatesAutoresizingMaskIntoConstraints = false
            sidebarView.addSubview(child)
        }
        NSLayoutConstraint.activate([
            panelSwitch.topAnchor.constraint(equalTo: sidebarView.safeAreaLayoutGuide.topAnchor, constant: 6),
            panelSwitch.leadingAnchor.constraint(equalTo: sidebarView.leadingAnchor, constant: 12),
            panelSwitch.trailingAnchor.constraint(equalTo: sidebarView.trailingAnchor, constant: -12)
        ])
        for panel in [queuePanel, browser.view] {
            NSLayoutConstraint.activate([
                panel.topAnchor.constraint(equalTo: panelSwitch.bottomAnchor, constant: 8),
                panel.leadingAnchor.constraint(equalTo: sidebarView.leadingAnchor),
                panel.trailingAnchor.constraint(equalTo: sidebarView.trailingAnchor),
                panel.bottomAnchor.constraint(equalTo: sidebarView.bottomAnchor)
            ])
        }

        let sidebarController = NSViewController()
        sidebarController.view = sidebarView
        let videoController = NSViewController()
        videoController.view = videoPane
        sidebarPane = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarPane.minimumThickness = 200
        sidebarPane.maximumThickness = 560
        sidebarPane.canCollapse = true
        let videoItem = NSSplitViewItem(viewController: videoController)
        videoItem.minimumThickness = 360
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        split.splitView = splitView
        split.addSplitViewItem(sidebarPane)
        split.addSplitViewItem(videoItem)
        super.init()

        stage.onMouseMove = { [weak self] point in self?.stagePointerMoved(to: point) }
        stage.onMouseExit = { [weak self] in self?.stagePointerExited() }
        playbackBar.onInteractionChanged = { [weak self] in self?.refreshPlaybackBarVisibility() }
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleStageDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        stage.addGestureRecognizer(doubleClick)

        let toolbar = NSToolbar(identifier: "Player")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.delegate = self
        // Sized first, the split view does not resize the window when attached.
        split.view.frame = NSRect(origin: .zero, size: Self.defaultSize)
        window.contentViewController = split
        window.center()
        _ = window.setFrameUsingName("Player")
        _ = window.setFrameAutosaveName("Player")
        panelSwitch.target = self
        panelSwitch.action = #selector(switchPanel)
        showPanelContent()
        setSidebarVisible(UserDefaults.standard.bool(forKey: Preferences.sidebarVisible))
        let restoredWidth = UserDefaults.standard.double(forKey: Preferences.sidebarWidth)
        initialSidebarWidth = restoredWidth > 0 ? CGFloat(restoredWidth) : Self.sidebarWidth
        // The fraction sets the width on first layout; windowDidAppear places the divider exactly.
        let contentWidth = max(window.contentLayoutRect.width, initialSidebarWidth + 1)
        sidebarPane.preferredThicknessFraction = initialSidebarWidth / contentWidth
        setIdle(.start)
        refreshShortcutTooltips()
    }

    /// Applies the starting sidebar width again once the window is on screen, where the split
    /// view controller would otherwise size the sidebar itself.
    func windowDidAppear() {
        if isSidebarVisible { setSidebarWidth(initialSidebarWidth) }
    }

    func showCurrent(_ file: URL?) {
        window.title = file?.deletingPathExtension().lastPathComponent ?? "Flickli"
        window.representedURL = file
        emptyView.isHidden = file != nil
        playerView.isHidden = file == nil
        playbackBar.isHidden = file == nil
        stage.showsVideo = file != nil
        if file == nil {
            barHideTask?.cancel()
            barHideTask = nil
            pointerInBar = false
            barVisible = false
            playbackBar.alphaValue = 0
            playbackBar.resetTimeline()
        } else {
            refreshPointerInBar()
            if keepBarVisible {
                setPlaybackBarVisible(true)
                barHideTask?.cancel()
                barHideTask = nil
            } else if barVisible {
                scheduleBarHide(delay: 2.5)
            }
        }
    }

    func showPlaying(_ playing: Bool) {
        isPlayingVideo = playing
        playbackBar.showPlaying(playing)
        guard stage.showsVideo else { return }
        if !playing {
            setPlaybackBarVisible(true)
            barHideTask?.cancel()
            barHideTask = nil
        } else {
            refreshPointerInBar()
            if barVisible, !keepBarVisible { scheduleBarHide(delay: 2.5) }
        }
    }

    private var keepBarVisible: Bool { !isPlayingVideo || pointerInBar || playbackBar.isInteracting }

    private func stagePointerMoved(to point: NSPoint) {
        guard stage.showsVideo else { return }
        pointerInBar = playbackBar.frame.insetBy(dx: -8, dy: -8).contains(point)
        setPlaybackBarVisible(true)
        if keepBarVisible {
            barHideTask?.cancel()
            barHideTask = nil
        } else {
            scheduleBarHide(delay: 2.5)
        }
    }

    private func stagePointerExited() {
        pointerInBar = false
        guard stage.showsVideo, barVisible, !keepBarVisible else { return }
        scheduleBarHide(delay: 0.35)
    }

    private func refreshPlaybackBarVisibility() {
        guard stage.showsVideo else { return }
        refreshPointerInBar()
        if keepBarVisible {
            setPlaybackBarVisible(true)
            barHideTask?.cancel()
            barHideTask = nil
        } else if barVisible {
            scheduleBarHide(delay: 2.5)
        }
    }

    private func refreshPointerInBar() {
        let point = stage.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        pointerInBar = stage.bounds.contains(point) && playbackBar.frame.insetBy(dx: -8, dy: -8).contains(point)
    }

    private func setPlaybackBarVisible(_ visible: Bool) {
        guard visible != barVisible else { return }
        barVisible = visible
        if visible { playbackBar.refreshDisplay() }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = visible ? 0.15 : 0.3
            playbackBar.animator().alphaValue = visible ? 1 : 0
        }
        if !visible, window.styleMask.contains(.fullScreen), NSApp.isActive {
            let point = stage.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if stage.bounds.contains(point) { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    @objc private func handleStageDoubleClick(_ recognizer: NSClickGestureRecognizer) {
        guard stage.showsVideo else { return }
        let point = recognizer.location(in: stage)
        if barVisible, playbackBar.frame.contains(point) { return }
        window.toggleFullScreen(nil)
    }

    func refreshShortcutTooltips() {
        trashItem.toolTip = ShortcutAction.moveToTrash.tooltip("Move to Trash")
        let shuffleLabel = displayedShuffle == true ? "Shuffle on" : "Shuffle off"
        shuffleButton.toolTip = ShortcutAction.shuffle.tooltip(shuffleLabel)
        playbackBar.refreshTooltips()
        refreshEmptyDetail()
    }

    private func scheduleBarHide(delay: Double) {
        barHideTask?.cancel()
        barHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.stage.showsVideo, !self.keepBarVisible else { return }
            self.setPlaybackBarVisible(false)
        }
    }

    func setIdle(_ state: IdleState) {
        guard state != idle else { return }
        idle = state
        switch state {
        case .start: emptyTitle.stringValue = "No Videos Queued"
        case .scanning: emptyTitle.stringValue = "Looking for Videos…"
        case .ended: emptyTitle.stringValue = "End of Queue"
        }
        openFolderButton.isHidden = state != .start
        openVideosButton.isHidden = state != .start
        playQueueButton.isHidden = state != .ended
        emptyButtons.isHidden = state == .scanning
        if state == .scanning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        refreshEmptyDetail()
    }

    func setQueueCount(_ text: String) {
        if queueCount.stringValue != text { queueCount.stringValue = text }
    }

    /// Shows brief feedback over the video, including in full screen.
    func flash(_ text: String, symbol: String? = nil) {
        hud.show(NSAttributedString(string: text), symbol: symbol, announcement: text)
    }

    func flashRating(_ rating: Rating) {
        let stars = NSMutableAttributedString()
        for place in 1...Rating.maximum {
            let filled = place <= Int(rating.rawValue)
            stars.append(NSAttributedString(string: "★", attributes: [
                .foregroundColor: NSColor.labelColor.withAlphaComponent(filled ? 1 : 0.3), .kern: 2
            ]))
        }
        hud.show(stars, symbol: nil, announcement: rating.spokenName)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        setSidebarVisible(!isSidebarVisible, animated: true)
    }

    /// Shows the sidebar with the queue or the library in it.
    func showPanel(_ mode: PanelMode) {
        panelSwitch.selectedSegment = mode.rawValue
        showPanelContent()
        if !isSidebarVisible { setSidebarVisible(true, animated: true) }
    }

    @objc private func switchPanel() {
        showPanelContent()
    }

    private func showPanelContent() {
        let mode = panelMode
        queuePanel.isHidden = mode != .queue
        browser.view.isHidden = mode != .library
        if mode == .library, isSidebarVisible { browser.refreshIfNeeded() }
        UserDefaults.standard.set(mode.rawValue, forKey: Preferences.sidebarPanel)
        window.makeFirstResponder(mode == .queue ? table : browser.outline)
    }

    /// Saves the sidebar’s visibility as it was outside full screen, and its width.
    func saveLayout() {
        let visible = sidebarVisibleBeforeFullScreen ?? isSidebarVisible
        UserDefaults.standard.set(visible, forKey: Preferences.sidebarVisible)
        if isSidebarVisible, let width = splitView.arrangedSubviews.first?.frame.width, width > 0 {
            UserDefaults.standard.set(Double(width), forKey: Preferences.sidebarWidth)
        }
    }

    func resetLayout() {
        showPanel(.queue)
        setSidebarVisible(true)
        guard !window.styleMask.contains(.fullScreen) else { return }
        window.setContentSize(Self.defaultSize)
        setSidebarWidth(Self.sidebarWidth)
        window.center()
    }

    func showShuffle(_ enabled: Bool) {
        guard displayedShuffle != enabled else { return }
        displayedShuffle = enabled
        shuffleButton.contentTintColor = enabled ? .controlAccentColor : .secondaryLabelColor
        shuffleButton.toolTip = ShortcutAction.shuffle.tooltip(enabled ? "Shuffle on" : "Shuffle off")
        shuffleButton.setAccessibilityValue(enabled ? "On" : "Off")
    }

    func showVolume(_ volume: Float, muted: Bool) {
        playbackBar.showVolume(volume, muted: muted)
    }

    static func volumeSymbol(_ volume: Float, muted: Bool) -> String {
        PlaybackBar.volumeSymbol(volume, muted: muted)
    }

    func showRepeat(_ mode: RepeatMode) {
        guard displayedRepeatMode != mode else { return }
        displayedRepeatMode = mode
        Self.inlineButton(repeatButton, mode == .one ? "repeat.1" : "repeat", mode.title)
        repeatButton.contentTintColor = mode == .off ? .secondaryLabelColor : .controlAccentColor
    }

    /// Native sidebars size themselves from a fraction of the window when first shown, so set
    /// that fraction as well as the divider.
    private func setSidebarWidth(_ width: CGFloat) {
        window.layoutIfNeeded()
        let clamped = min(max(width, sidebarPane.minimumThickness), sidebarPane.maximumThickness)
        sidebarPane.preferredThicknessFraction = clamped / max(splitView.bounds.width, clamped + 1)
        splitView.setPosition(clamped, ofDividerAt: 0)
    }

    private func setSidebarVisible(_ visible: Bool, animated: Bool = false) {
        (animated ? sidebarPane.animator() : sidebarPane).isCollapsed = !visible
        if visible, panelMode == .library { browser.refreshIfNeeded() }
    }

    private func refreshEmptyDetail() {
        let hint: String
        switch idle {
        case .start:
            hint = "Open a folder, or drop videos here."
        case .ended:
            let nextKey = ShortcutAction.nextVideo.shortcut.display
            hint = nextKey.isEmpty ? "Click Play from Start to play the queue again."
                : "Press \(nextKey) to play the queue again."
        default:
            hint = ""
        }
        emptyDetail.stringValue = emptyMessage.isEmpty ? hint : emptyMessage
        emptyDetail.isHidden = emptyDetail.stringValue.isEmpty
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, .open, .space,
         .rating, .move, .trash]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        [openItem, ratingItem, moveItem, trashItem]
            .first { $0.itemIdentifier == identifier }
    }

    // MARK: Window

    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        proposedOptions.union(.autoHideToolbar)
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        sidebarVisibleBeforeFullScreen = isSidebarVisible
        setSidebarVisible(false)
        playbackBar.showFullScreen(true)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        if let visible = sidebarVisibleBeforeFullScreen { setSidebarVisible(visible) }
        sidebarVisibleBeforeFullScreen = nil
        playbackBar.showFullScreen(false)
    }

    // MARK: Helpers

    /// A symbol drawn in a system color, resolved for the appearance it is drawn in.
    private static func glyph(_ symbol: String, size: CGFloat, color: NSColor, canvas: CGFloat? = nil) -> NSImage? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium)) else { return nil }
        let side = canvas ?? max(base.size.width, base.size.height)
        return NSImage(size: NSSize(width: side + 2, height: side), flipped: false) { rect in
            let frame = NSRect(x: (rect.width - base.size.width) / 2, y: (rect.height - base.size.height) / 2,
                               width: base.size.width, height: base.size.height)
            base.draw(in: frame)
            color.set()
            frame.fill(using: .sourceAtop)
            return true
        }
    }

    private static func toolbarButton(_ item: NSToolbarItem, _ symbol: String, _ label: String, size: CGFloat = 13) {
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        item.label = label
        item.toolTip = label
        item.isBordered = true
        item.autovalidates = false
    }

    private static func styleProminent(_ button: NSButton) {
        if #available(macOS 26, *) {
            button.bezelStyle = .glass
            button.tintProminence = .primary
        }
        button.bezelColor = .controlAccentColor
    }

    private static func inlineButton(_ button: NSButton, _ symbol: String, _ description: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        button.contentTintColor = button.contentTintColor ?? .secondaryLabelColor
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }

    private static func pin(_ child: NSView, to parent: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }

    private static func stack(
        _ views: [NSView], axis: NSUserInterfaceLayoutOrientation = .horizontal, spacing: CGFloat
    ) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = axis
        stack.spacing = spacing
        stack.distribution = .fill
        stack.alignment = axis == .horizontal ? .centerY : .leading
        return stack
    }
}

extension NSToolbarItem.Identifier {
    static let open = Self("open")
    static let rating = Self("rating")
    static let move = Self("move")
    static let trash = Self("trash")
}

/// Frames the stage below the toolbar in windowed mode and full-bleed in full screen.
private final class VideoPane: NSView {
    private let stage: NSView

    init(stage: NSView) {
        self.stage = stage
        super.init(frame: .zero)
        stage.translatesAutoresizingMaskIntoConstraints = true
        stage.autoresizingMask = []
        addSubview(stage)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        stage.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - safeAreaInsets.top))
    }
}

/// Black behind a video; the window background otherwise. Tracks pointer movement to show and hide the playback bar.
private final class StageView: NSView {
    var onMouseMove: ((NSPoint) -> Void)?
    var onMouseExit: (() -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    var showsVideo = false {
        didSet { if showsVideo != oldValue { needsDisplay = true } }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = (showsVideo ? NSColor.black : NSColor.windowBackgroundColor).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseMove?(convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onMouseMove?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseExit?()
    }
}

/// One queue row in Finder’s sidebar style: a tinted symbol, the name, and the rating.
final class QueueCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("QueueCell")
    private static let playImage = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Playing")
    private static let videoImage = NSImage(systemSymbolName: "film", accessibilityDescription: nil)
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let stars = NSTextField(labelWithString: "")
    private var playing: Bool?

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        name.lineBreakMode = .byTruncatingMiddle
        name.maximumNumberOfLines = 1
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

    func configure(_ file: URL, playing: Bool, rating: Rating?, tip: String) {
        let title = file.deletingPathExtension().lastPathComponent
        if name.stringValue != title { name.stringValue = title }
        if self.playing != playing {
            self.playing = playing
            name.font = .systemFont(ofSize: NSFont.systemFontSize, weight: playing ? .semibold : .regular)
            icon.image = playing ? Self.playImage : Self.videoImage
        }
        let ratingText = rating?.stars ?? ""
        if stars.stringValue != ratingText { stars.stringValue = ratingText }
        stars.setAccessibilityLabel(rating.map(\.spokenName))
        toolTip = tip
    }
}

/// Keeps the one column as wide as the list, even after being laid out while hidden.
private final class FittingTableView: NSTableView {
    private var fitting = false

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !fitting else { return }
        fitting = true
        sizeLastColumnToFit()
        fitting = false
    }
}

/// The video window closes full screen with Escape, as most players do.
private final class VideoWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        if styleMask.contains(.fullScreen) { toggleFullScreen(nil) }
    }
}

/// Accepts dropped videos and folders anywhere in the window.
private final class DropSplitView: NSSplitView {
    var onDrop: (([URL]) -> Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }

    /// A layer border draws above sublayers, so it outlines the video too.
    private func highlight(_ on: Bool) {
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.borderWidth = on ? 3 : 0
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepted = onDrop != nil && !files(sender).isEmpty
        highlight(accepted)
        return accepted ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlight(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlight(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlight(false)
        let dropped = files(sender)
        return !dropped.isEmpty && onDrop?(dropped) == true
    }
}

/// A short-lived capsule over the video: Liquid Glass on macOS 26 and later.
private final class HUDView: NSView {
    private static let height: CGFloat = 28
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var hideTask: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        alphaValue = 0
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        // The pill’s maximum width is required, so long messages still truncate in narrow windows.
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        icon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        icon.contentTintColor = .labelColor
        let content = NSStackView(views: [icon, label])
        content.spacing = 5
        content.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 13)
        let background: NSView
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = Self.height / 2
            glass.contentView = content
            background = glass
            // The glass does not size itself to its content, so the content sets the capsule’s width.
            content.translatesAutoresizingMaskIntoConstraints = false
            Self.fill(self, with: glass)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: leadingAnchor),
                content.trailingAnchor.constraint(equalTo: trailingAnchor),
                content.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        } else {
            let effect = NSVisualEffectView()
            effect.material = .hudWindow
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.maskImage = Self.capsule(radius: Self.height / 2)
            Self.fill(effect, with: content)
            background = effect
            Self.fill(self, with: background)
        }
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: NSAttributedString, symbol: String?, announcement: String) {
        let styled = NSMutableAttributedString(attributedString: text)
        let whole = NSRange(location: 0, length: styled.length)
        styled.addAttribute(.font, value: label.font as Any, range: whole)
        styled.enumerateAttribute(.foregroundColor, in: whole) { value, range, _ in
            if value == nil { styled.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range) }
        }
        label.attributedStringValue = styled
        icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        icon.isHidden = icon.image == nil
        hideTask?.cancel()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            animator().alphaValue = 1
        }
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
        let delay = max(1.2, Double(text.length) * 0.05)
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.3
                self.animator().alphaValue = 0
            }, completionHandler: nil)
        }
    }

    private static func fill(_ parent: NSView, with child: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }

    private static func capsule(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
