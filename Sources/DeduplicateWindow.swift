import AppKit
import AVFoundation
import AVKit

// MARK: - Scan Request & Options Prompt

enum DedupTarget: Sendable {
    case folder(URL, recursive: Bool)
    case files([URL], label: String)

    var displayName: String {
        switch self {
        case .folder(let url, _): url.lastPathComponent
        case .files(_, let label): label
        }
    }

    var baseFolder: URL? {
        if case .folder(let url, _) = self { return url }
        return nil
    }
}

struct DedupRequest: Sendable {
    let target: DedupTarget
    let mode: DedupMode
}

@MainActor
enum DeduplicatePrompt {
    struct ScopeChoice {
        let title: String
        let target: DedupTarget
    }

    static func run(
        choices: [ScopeChoice],
        initialRecursive: Bool,
        initialMode: DedupMode
    ) -> DedupRequest? {
        guard !choices.isEmpty else { return nil }

        let alert = NSAlert()
        alert.messageText = "Find Duplicate Videos"
        alert.informativeText =
            "Flickli scans for duplicate videos and lets you review every match side-by-side before moving anything to the Trash."
        alert.addButton(withTitle: "Find Duplicates")
        alert.addButton(withTitle: "Cancel")

        let accessory = OptionsAccessoryView(
            choices: choices,
            initialRecursive: initialRecursive,
            initialMode: initialMode
        )
        alert.accessoryView = accessory
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return accessory.buildRequest()
    }

    private final class OptionsAccessoryView: NSView {
        private let choices: [ScopeChoice]
        private let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        private let strictRadio: NSButton
        private let exactRadio: NSButton
        private let subfoldersCheck = NSButton(checkboxWithTitle: "Include subfolders", target: nil, action: nil)
        private var selectedMode: DedupMode

        init(choices: [ScopeChoice], initialRecursive: Bool, initialMode: DedupMode) {
            self.choices = choices
            self.selectedMode = initialMode
            self.strictRadio = NSButton(radioButtonWithTitle: DedupMode.strict.title, target: nil, action: nil)
            self.exactRadio = NSButton(radioButtonWithTitle: DedupMode.exact.title, target: nil, action: nil)
            super.init(frame: NSRect(x: 0, y: 0, width: 372, height: 10))

            strictRadio.target = self
            strictRadio.action = #selector(modeChanged(_:))
            strictRadio.tag = 0
            exactRadio.target = self
            exactRadio.action = #selector(modeChanged(_:))
            exactRadio.tag = 1
            strictRadio.state = initialMode == .strict ? .on : .off
            exactRadio.state = initialMode == .exact ? .on : .off

            let strictHint = caption(DedupMode.strict.detail)
            let exactHint = caption(DedupMode.exact.detail)

            subfoldersCheck.state = initialRecursive ? .on : .off

            var rows: [NSView] = []

            if choices.count == 1 {
                let scopeLabel = NSTextField(labelWithString: "Scope: \(choices[0].title)")
                scopeLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
                scopeLabel.textColor = .secondaryLabelColor
                scopeLabel.lineBreakMode = .byTruncatingMiddle
                rows.append(scopeLabel)
            } else {
                let scopeTitle = NSTextField(labelWithString: "Scan:")
                scopeTitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                scopeTitle.setContentHuggingPriority(.required, for: .horizontal)
                for choice in choices { scopePopup.addItem(withTitle: choice.title) }
                scopePopup.target = self
                scopePopup.action = #selector(scopeChanged)
                let scopeRow = NSStackView(views: [scopeTitle, scopePopup])
                scopeRow.orientation = .horizontal
                scopeRow.spacing = 8
                scopeRow.alignment = .centerY
                rows.append(scopeRow)
            }

            let modeHeader = NSTextField(labelWithString: "Detection mode")
            modeHeader.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            modeHeader.textColor = .secondaryLabelColor
            rows.append(modeHeader)

            rows.append(strictRadio)
            rows.append(indented(strictHint))
            rows.append(exactRadio)
            rows.append(indented(exactHint))
            rows.append(subfoldersCheck)

            let stack = NSStackView(views: rows)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 4
            stack.setCustomSpacing(10, after: rows[0])
            stack.setCustomSpacing(6, after: modeHeader)
            stack.setCustomSpacing(8, after: rows[rows.count - 4])
            stack.setCustomSpacing(12, after: rows[rows.count - 2])
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
                widthAnchor.constraint(equalToConstant: 372),
            ])

            refreshScopeState()
            layoutSubtreeIfNeeded()
            frame.size = fittingSize
        }

        required init?(coder: NSCoder) { nil }

        @objc private func modeChanged(_ sender: NSButton) {
            selectedMode = sender.tag == 0 ? .strict : .exact
            strictRadio.state = selectedMode == .strict ? .on : .off
            exactRadio.state = selectedMode == .exact ? .on : .off
        }

        @objc private func scopeChanged() {
            refreshScopeState()
        }

        private func refreshScopeState() {
            let idx = choices.count == 1 ? 0 : max(0, scopePopup.indexOfSelectedItem)
            let target = choices[idx].target
            let isFolder: Bool
            if case .folder = target { isFolder = true } else { isFolder = false }
            subfoldersCheck.isEnabled = isFolder
            subfoldersCheck.isHidden = !isFolder
        }

        func buildRequest() -> DedupRequest {
            let idx = choices.count == 1 ? 0 : max(0, scopePopup.indexOfSelectedItem)
            let base = choices[idx].target
            let target: DedupTarget
            switch base {
            case .folder(let url, _):
                target = .folder(url, recursive: subfoldersCheck.state == .on)
            case .files(let urls, let label):
                target = .files(urls, label: label)
            }
            return DedupRequest(target: target, mode: selectedMode)
        }

        private func caption(_ text: String) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.preferredMaxLayoutWidth = 346
            return label
        }

        private func indented(_ view: NSView) -> NSView {
            let container = NSView()
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            return container
        }
    }
}

// MARK: - Progress Sheet

@MainActor
final class DeduplicateProgressSheet {
    let window: NSWindow
    private let titleLabel = NSTextField(labelWithString: "Finding Duplicate Videos…")
    private let detailLabel = NSTextField(labelWithString: "Preparing scan…")
    private let bar = NSProgressIndicator()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var onCancel: (() -> Void)?

    init(scopeName: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 124),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        titleLabel.stringValue = "Scanning “\(scopeName)” for Duplicates…"
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle

        detailLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail

        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)

        cancelButton.keyEquivalent = "\u{1B}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)

        let buttonRow = NSStackView(views: [NSView(), cancelButton])
        buttonRow.orientation = .horizontal

        let stack = NSStackView(views: [titleLabel, bar, detailLabel, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 124))
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        window.contentView = content
    }

    func update(_ progress: DedupProgress) {
        detailLabel.stringValue = progress.detail
        if progress.total > 0 {
            if bar.isIndeterminate {
                bar.stopAnimation(nil)
                bar.isIndeterminate = false
            }
            bar.minValue = 0
            bar.maxValue = Double(progress.total)
            bar.doubleValue = Double(progress.completed)
        } else if !bar.isIndeterminate {
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        }
    }

    func dismiss(from parent: NSWindow) {
        bar.stopAnimation(nil)
        onCancel = nil
        parent.endSheet(window)
        window.orderOut(nil)
    }

    @objc private func cancelPressed() {
        cancelButton.isEnabled = false
        detailLabel.stringValue = "Cancelling…"
        onCancel?()
    }
}

// MARK: - Interactive Review Window

@MainActor
final class DeduplicateReviewWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private enum FilterMode: Int {
        case all = 0
        case exact = 1
        case nearIdentical = 2
    }

    private enum PreviewMode: Int {
        case sideBySide = 0
        case diff = 1
        case play = 2
    }

    let window: NSWindow
    private let report: DedupReport
    private let baseFolder: URL?
    private var onComplete: (([URL]) -> Void)?
    private var completed = false

    // Selection state: markedForTrash[groupID] contains URLs selected for Trash.
    private var markedForTrash: [Int: Set<URL>] = [:]
    private var visibleGroups: [DedupGroup] = []
    private var selectedGroupIndex = 0
    private var selectedFileIndex = 1
    private var filterMode: FilterMode = .all
    private var previewMode: PreviewMode = .sideBySide
    private var previewFraction: Double = 0.50

    // Header & footer controls
    private let summaryLabel = NSTextField(labelWithString: "")
    private let filterSwitch = NSSegmentedControl(
        labels: ["All", "Exact", "Near-identical"], trackingMode: .selectOne, target: nil, action: nil
    )
    private let keepAllButton = NSButton(title: "Keep All", target: nil, action: nil)
    private let recommendedButton = NSButton(title: "Select Recommended", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let trashButton = NSButton(title: "Move to Trash", target: nil, action: nil)

    // Tables
    private let groupsTable = NSTableView()
    private let filesTable = NSTableView()

    // Preview controls & views
    private let previewSwitch = NSSegmentedControl(
        labels: ["Side-by-Side", "Diff (×4)", "Play Clips"], trackingMode: .selectOne, target: nil, action: nil
    )
    private let frameLabel = NSTextField(labelWithString: "Frame:")
    private let frameSlider = NSSlider(value: 0.5, minValue: 0.05, maxValue: 0.95, target: nil, action: nil)
    private let frameTimeLabel = NSTextField(labelWithString: "50%")
    private let playToggleButton = NSButton(title: "Pause", target: nil, action: nil)
    private let muteToggleButton = NSButton(title: "Muted", target: nil, action: nil)

    private let sideBySideContainer = NSStackView()
    private let leftImageView = NSImageView()
    private let rightImageView = NSImageView()
    private let leftBadge = NSTextField(labelWithString: "KEEP")
    private let rightBadge = NSTextField(labelWithString: "TRASH")
    private let leftCaption = NSTextField(labelWithString: "")
    private let rightCaption = NSTextField(labelWithString: "")

    private let diffContainer = NSView()
    private let diffImageView = NSImageView()
    private let diffMetricsLabel = NSTextField(labelWithString: "")

    private let playContainer = NSStackView()
    private let leftPlayerView = AVPlayerView()
    private let rightPlayerView = AVPlayerView()
    private let leftPlayCaption = NSTextField(labelWithString: "")
    private let rightPlayCaption = NSTextField(labelWithString: "")
    private var leftPlayer: AVPlayer?
    private var rightPlayer: AVPlayer?
    private var playerObservers: [NSObjectProtocol] = []
    private var clipsPlaying = true
    private var clipsMuted = true

    // Per-group file buttons
    private let keepOnlySelectedButton = NSButton(title: "Keep Only Selected", target: nil, action: nil)
    private let keepGroupButton = NSButton(title: "Keep All in Group", target: nil, action: nil)
    private let revealButton = NSButton(title: "Show in Finder", target: nil, action: nil)

    // Async preview & thumbnail tasks
    private var previewTask: Task<Void, Never>?
    private var thumbnailTasks: [URL: Task<Void, Never>] = [:]
    private var thumbnailCache: [URL: NSImage] = [:]

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    init(report: DedupReport, baseFolder: URL?, onComplete: @escaping ([URL]) -> Void) {
        self.report = report
        self.baseFolder = baseFolder
        self.onComplete = onComplete

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Review Duplicate Videos"
        window.minSize = NSSize(width: 860, height: 540)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed

        super.init()
        window.delegate = self

        resetToRecommendedSelections()
        setupUI()
        rebuildVisibleGroups(preserveGroupID: nil)
        window.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    func closeWithoutTrashing() {
        finish(with: [])
    }

    // MARK: UI Setup

    private func setupUI() {
        let root = NSView()

        // Top summary & filter bar
        summaryLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hasExact = report.groups.contains { $0.isExactOnly }
        let hasNear = report.groups.contains { $0.hasNearIdentical }
        filterSwitch.selectedSegment = 0
        filterSwitch.target = self
        filterSwitch.action = #selector(filterChanged)
        filterSwitch.isHidden = !(hasExact && hasNear)

        let topBar = NSStackView(views: [summaryLabel, NSView(), filterSwitch])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)

        let topDivider = NSBox()
        topDivider.boxType = .separator

        // Left pane: groups list
        let groupCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Group"))
        groupCol.resizingMask = .autoresizingMask
        groupsTable.addTableColumn(groupCol)
        groupsTable.headerView = nil
        groupsTable.style = .sourceList
        groupsTable.rowHeight = 56
        groupsTable.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        groupsTable.dataSource = self
        groupsTable.delegate = self
        groupsTable.setAccessibilityLabel("Duplicate Groups")

        let groupsScroll = NSScrollView()
        groupsScroll.documentView = groupsTable
        groupsScroll.hasVerticalScroller = true
        groupsScroll.autohidesScrollers = true
        groupsScroll.borderType = .noBorder

        // Right pane: preview + files table
        let rightPane = buildRightPane()

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(groupsScroll)
        split.addArrangedSubview(rightPane)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        groupsScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true
        groupsScroll.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        rightPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 560).isActive = true

        // Bottom footer bar
        let bottomDivider = NSBox()
        bottomDivider.boxType = .separator

        keepAllButton.target = self
        keepAllButton.action = #selector(keepAllPressed)
        recommendedButton.target = self
        recommendedButton.action = #selector(recommendedPressed)
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.keyEquivalent = "\u{1B}"
        trashButton.target = self
        trashButton.action = #selector(trashPressed)
        trashButton.keyEquivalent = "\r"
        trashButton.bezelStyle = .push
        trashButton.hasDestructiveAction = true
        trashButton.contentTintColor = .systemRed

        let footer = NSStackView(views: [keepAllButton, recommendedButton, NSView(), cancelButton, trashButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 12, right: 16)

        for view in [topBar, topDivider, split, bottomDivider, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topDivider.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            split.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            bottomDivider.topAnchor.constraint(equalTo: split.bottomAnchor),
            footer.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        window.contentView = root
        root.layoutSubtreeIfNeeded()
        split.setPosition(272, ofDividerAt: 0)
    }

    private func buildRightPane() -> NSView {
        let pane = NSView()

        // Preview toolbar
        previewSwitch.selectedSegment = 0
        previewSwitch.target = self
        previewSwitch.action = #selector(previewModeChanged)

        frameLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        frameLabel.textColor = .secondaryLabelColor
        frameSlider.target = self
        frameSlider.action = #selector(frameSliderChanged)
        frameSlider.isContinuous = true
        frameSlider.widthAnchor.constraint(equalToConstant: 150).isActive = true

        frameTimeLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        frameTimeLabel.textColor = .secondaryLabelColor
        frameTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 68).isActive = true

        playToggleButton.bezelStyle = .rounded
        playToggleButton.controlSize = .small
        playToggleButton.target = self
        playToggleButton.action = #selector(toggleClipPlayback)
        playToggleButton.isHidden = true

        muteToggleButton.bezelStyle = .rounded
        muteToggleButton.controlSize = .small
        muteToggleButton.target = self
        muteToggleButton.action = #selector(toggleClipMute)
        muteToggleButton.isHidden = true

        let previewBar = NSStackView(views: [
            previewSwitch, NSView(), frameLabel, frameSlider, frameTimeLabel, playToggleButton, muteToggleButton
        ])
        previewBar.orientation = .horizontal
        previewBar.alignment = .centerY
        previewBar.spacing = 8
        previewBar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 6, right: 12)

        // Preview stage container
        let stage = NSView()
        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor(white: 0.11, alpha: 1).cgColor
        stage.layer?.cornerRadius = 8
        stage.layer?.masksToBounds = true

        // 1) Side-by-side image view
        let leftPane = makeImagePane(imageView: leftImageView, badge: leftBadge, caption: leftCaption, badgeColor: .systemGreen)
        let rightPane = makeImagePane(imageView: rightImageView, badge: rightBadge, caption: rightCaption, badgeColor: .systemRed)
        sideBySideContainer.orientation = .horizontal
        sideBySideContainer.distribution = .fillEqually
        sideBySideContainer.spacing = 8
        sideBySideContainer.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        sideBySideContainer.addArrangedSubview(leftPane)
        sideBySideContainer.addArrangedSubview(rightPane)

        // 2) Amplified diff view
        diffImageView.imageScaling = .scaleProportionallyUpOrDown
        diffImageView.imageAlignment = .alignCenter
        diffMetricsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        diffMetricsLabel.textColor = NSColor(white: 0.85, alpha: 1)
        diffMetricsLabel.alignment = .center
        diffMetricsLabel.lineBreakMode = .byTruncatingMiddle
        for v in [diffImageView, diffMetricsLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            diffContainer.addSubview(v)
        }
        NSLayoutConstraint.activate([
            diffImageView.leadingAnchor.constraint(equalTo: diffContainer.leadingAnchor, constant: 10),
            diffImageView.trailingAnchor.constraint(equalTo: diffContainer.trailingAnchor, constant: -10),
            diffImageView.topAnchor.constraint(equalTo: diffContainer.topAnchor, constant: 10),
            diffImageView.bottomAnchor.constraint(equalTo: diffMetricsLabel.topAnchor, constant: -8),
            diffMetricsLabel.leadingAnchor.constraint(equalTo: diffContainer.leadingAnchor, constant: 12),
            diffMetricsLabel.trailingAnchor.constraint(equalTo: diffContainer.trailingAnchor, constant: -12),
            diffMetricsLabel.bottomAnchor.constraint(equalTo: diffContainer.bottomAnchor, constant: -8),
        ])
        diffContainer.isHidden = true

        // 3) Side-by-side live video player view
        let leftVideoBox = makePlayerPane(playerView: leftPlayerView, caption: leftPlayCaption)
        let rightVideoBox = makePlayerPane(playerView: rightPlayerView, caption: rightPlayCaption)
        playContainer.orientation = .horizontal
        playContainer.distribution = .fillEqually
        playContainer.spacing = 8
        playContainer.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        playContainer.addArrangedSubview(leftVideoBox)
        playContainer.addArrangedSubview(rightVideoBox)
        playContainer.isHidden = true

        for child in [sideBySideContainer, diffContainer, playContainer] {
            child.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                child.topAnchor.constraint(equalTo: stage.topAnchor),
                child.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            ])
        }

        let stageWrapper = NSView()
        stage.translatesAutoresizingMaskIntoConstraints = false
        stageWrapper.addSubview(stage)
        NSLayoutConstraint.activate([
            stage.leadingAnchor.constraint(equalTo: stageWrapper.leadingAnchor, constant: 12),
            stage.trailingAnchor.constraint(equalTo: stageWrapper.trailingAnchor, constant: -12),
            stage.topAnchor.constraint(equalTo: stageWrapper.topAnchor),
            stage.bottomAnchor.constraint(equalTo: stageWrapper.bottomAnchor, constant: -8),
            stage.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])

        // Bottom: files table + group actions
        setupFilesTable()
        let filesScroll = NSScrollView()
        filesScroll.documentView = filesTable
        filesScroll.hasVerticalScroller = true
        filesScroll.hasHorizontalScroller = true
        filesScroll.autohidesScrollers = true
        filesScroll.borderType = .bezelBorder

        keepOnlySelectedButton.controlSize = .small
        keepOnlySelectedButton.target = self
        keepOnlySelectedButton.action = #selector(keepOnlySelectedPressed)

        keepGroupButton.controlSize = .small
        keepGroupButton.target = self
        keepGroupButton.action = #selector(keepAllInGroupPressed)

        revealButton.controlSize = .small
        revealButton.target = self
        revealButton.action = #selector(revealSelectedPressed)

        let groupActionBar = NSStackView(views: [keepOnlySelectedButton, keepGroupButton, NSView(), revealButton])
        groupActionBar.orientation = .horizontal
        groupActionBar.alignment = .centerY
        groupActionBar.spacing = 8
        groupActionBar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 8, right: 12)

        let lowerPane = NSView()
        for child in [filesScroll, groupActionBar] {
            child.translatesAutoresizingMaskIntoConstraints = false
            lowerPane.addSubview(child)
        }
        NSLayoutConstraint.activate([
            filesScroll.leadingAnchor.constraint(equalTo: lowerPane.leadingAnchor, constant: 12),
            filesScroll.trailingAnchor.constraint(equalTo: lowerPane.trailingAnchor, constant: -12),
            filesScroll.topAnchor.constraint(equalTo: lowerPane.topAnchor, constant: 4),
            filesScroll.bottomAnchor.constraint(equalTo: groupActionBar.topAnchor),
            filesScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
            groupActionBar.leadingAnchor.constraint(equalTo: lowerPane.leadingAnchor),
            groupActionBar.trailingAnchor.constraint(equalTo: lowerPane.trailingAnchor),
            groupActionBar.bottomAnchor.constraint(equalTo: lowerPane.bottomAnchor),
        ])

        let topSection = NSView()
        for child in [previewBar, stageWrapper] {
            child.translatesAutoresizingMaskIntoConstraints = false
            topSection.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: topSection.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: topSection.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            previewBar.topAnchor.constraint(equalTo: topSection.topAnchor),
            stageWrapper.topAnchor.constraint(equalTo: previewBar.bottomAnchor),
            stageWrapper.bottomAnchor.constraint(equalTo: topSection.bottomAnchor),
        ])

        let verticalSplit = NSSplitView()
        verticalSplit.isVertical = false
        verticalSplit.dividerStyle = .thin
        verticalSplit.addArrangedSubview(topSection)
        verticalSplit.addArrangedSubview(lowerPane)
        verticalSplit.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        verticalSplit.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        verticalSplit.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(verticalSplit)
        NSLayoutConstraint.activate([
            verticalSplit.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            verticalSplit.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            verticalSplit.topAnchor.constraint(equalTo: pane.topAnchor),
            verticalSplit.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])

        return pane
    }

    private func makeImagePane(
        imageView: NSImageView,
        badge: NSTextField,
        caption: NSTextField,
        badgeColor: NSColor
    ) -> NSView {
        let box = NSView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter

        badge.font = .systemFont(ofSize: 10, weight: .bold)
        badge.textColor = .white
        badge.backgroundColor = badgeColor.withAlphaComponent(0.85)
        badge.drawsBackground = true
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3
        badge.layer?.masksToBounds = true
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)

        caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        caption.textColor = NSColor(white: 0.88, alpha: 1)
        caption.lineBreakMode = .byTruncatingMiddle
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let captionBar = NSStackView(views: [badge, caption])
        captionBar.orientation = .horizontal
        captionBar.spacing = 6
        captionBar.alignment = .centerY

        for v in [imageView, captionBar] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
        }
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            imageView.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: box.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: captionBar.topAnchor, constant: -6),
            captionBar.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2),
            captionBar.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
            captionBar.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func makePlayerPane(playerView: AVPlayerView, caption: NSTextField) -> NSView {
        let box = NSView()
        playerView.controlsStyle = .none
        playerView.videoGravity = .resizeAspect
        playerView.updatesNowPlayingInfoCenter = false
        playerView.allowsPictureInPicturePlayback = false

        caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        caption.textColor = NSColor(white: 0.88, alpha: 1)
        caption.lineBreakMode = .byTruncatingMiddle
        caption.alignment = .center

        for v in [playerView, caption] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
        }
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: box.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: caption.topAnchor, constant: -6),
            caption.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2),
            caption.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
            caption.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func setupFilesTable() {
        let specs: [(String, String, CGFloat, CGFloat)] = [
            ("trash", "Trash", 44, 44),
            ("file", "File", 220, 120),
            ("resolution", "Resolution", 86, 70),
            ("duration", "Duration", 62, 52),
            ("format", "Format", 156, 100),
            ("size", "Size", 74, 62),
            ("rating", "Rating", 56, 44),
            ("note", "Note", 180, 110),
        ]
        for (id, title, width, minWidth) in specs {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = minWidth
            col.resizingMask = id == "trash" ? [] : .userResizingMask
            filesTable.addTableColumn(col)
        }
        filesTable.rowHeight = 26
        filesTable.usesAlternatingRowBackgroundColors = true
        filesTable.allowsMultipleSelection = false
        filesTable.allowsEmptySelection = false
        filesTable.dataSource = self
        filesTable.delegate = self
        filesTable.target = self
        filesTable.doubleAction = #selector(fileRowDoubleClicked)
        filesTable.setAccessibilityLabel("Duplicate Group Files")
    }

    // MARK: State Helpers

    private var currentGroup: DedupGroup? {
        guard visibleGroups.indices.contains(selectedGroupIndex) else { return nil }
        return visibleGroups[selectedGroupIndex]
    }

    private func resetToRecommendedSelections() {
        markedForTrash.removeAll()
        for group in report.groups {
            markedForTrash[group.id] = Set(group.duplicates.map(\.info.url))
        }
    }

    private func rebuildVisibleGroups(preserveGroupID: Int?) {
        visibleGroups = report.groups.filter { group in
            switch filterMode {
            case .all: true
            case .exact: group.isExactOnly
            case .nearIdentical: group.hasNearIdentical
            }
        }
        groupsTable.reloadData()
        if let preserveGroupID,
           let idx = visibleGroups.firstIndex(where: { $0.id == preserveGroupID }) {
            selectedGroupIndex = idx
        } else {
            selectedGroupIndex = 0
        }
        if !visibleGroups.isEmpty {
            groupsTable.selectRowIndexes(IndexSet(integer: selectedGroupIndex), byExtendingSelection: false)
            selectDefaultCandidateForCurrentGroup()
        } else {
            filesTable.reloadData()
            clearPreview()
        }
        refreshSummaryAndButtons()
    }

    private func selectDefaultCandidateForCurrentGroup() {
        guard let group = currentGroup else { return }
        selectedFileIndex = group.files.count > 1 ? 1 : 0
        filesTable.reloadData()
        if group.files.indices.contains(selectedFileIndex) {
            filesTable.selectRowIndexes(IndexSet(integer: selectedFileIndex), byExtendingSelection: false)
        }
        refreshGroupActionButtons()
        refreshPreview()
    }

    private func allMarkedURLs() -> [URL] {
        var result: [URL] = []
        for group in report.groups {
            let marked = markedForTrash[group.id] ?? []
            // Safety guard: never return every file of any group.
            if marked.count >= group.files.count { continue }
            for entry in group.files where marked.contains(entry.info.url) {
                result.append(entry.info.url)
            }
        }
        return result
    }

    private func refreshSummaryAndButtons() {
        let totalGroups = report.groups.count
        var markedFiles = 0
        var markedBytes: UInt64 = 0
        for group in report.groups {
            let marked = markedForTrash[group.id] ?? []
            for entry in group.files where marked.contains(entry.info.url) {
                markedFiles += 1
                markedBytes &+= entry.info.fileSize
            }
        }
        let sizeText = Self.byteFormatter.string(fromByteCount: Int64(markedBytes))
        let groupWord = totalGroups == 1 ? "group" : "groups"
        let fileWord = markedFiles == 1 ? "video" : "videos"
        summaryLabel.stringValue =
            "\(totalGroups) duplicate \(groupWord) · \(markedFiles) \(fileWord) marked for Trash (\(sizeText) recoverable)"
        trashButton.title = markedFiles == 0
            ? "Move to Trash"
            : "Move \(markedFiles) Duplicate\(markedFiles == 1 ? "" : "s") to Trash"
        trashButton.isEnabled = markedFiles > 0
        refreshGroupActionButtons()
    }

    private func refreshGroupActionButtons() {
        guard let group = currentGroup else {
            keepOnlySelectedButton.isEnabled = false
            keepGroupButton.isEnabled = false
            revealButton.isEnabled = false
            return
        }
        let marked = markedForTrash[group.id] ?? []
        let hasValidSelection = group.files.indices.contains(selectedFileIndex)
        keepOnlySelectedButton.isEnabled = hasValidSelection
        keepGroupButton.isEnabled = !marked.isEmpty
        revealButton.isEnabled = hasValidSelection
    }

    private func relativeDisplayPath(_ url: URL) -> String {
        if let baseFolder, let rel = MediaFiles.relativePath(url, inside: baseFolder) {
            return rel
        }
        return url.lastPathComponent
    }

    // MARK: Preview Rendering & Live Playback

    private func comparisonPair() -> (keeper: DedupFileEntry, candidate: DedupFileEntry)? {
        guard let group = currentGroup, group.files.count >= 2 else { return nil }
        let marked = markedForTrash[group.id] ?? []
        let keeperEntry = group.files.first(where: { !marked.contains($0.info.url) }) ?? group.files[0]
        let candidateEntry: DedupFileEntry
        if group.files.indices.contains(selectedFileIndex),
           group.files[selectedFileIndex].info.url != keeperEntry.info.url {
            candidateEntry = group.files[selectedFileIndex]
        } else {
            candidateEntry = group.files.first(where: { $0.info.url != keeperEntry.info.url }) ?? group.files[1]
        }
        return (keeperEntry, candidateEntry)
    }

    private func clearPreview() {
        previewTask?.cancel()
        previewTask = nil
        stopLivePlayers()
        leftImageView.image = nil
        rightImageView.image = nil
        diffImageView.image = nil
        leftCaption.stringValue = ""
        rightCaption.stringValue = ""
        diffMetricsLabel.stringValue = ""
    }

    private func refreshPreview() {
        previewTask?.cancel()
        previewTask = nil

        let isPlay = previewMode == .play
        sideBySideContainer.isHidden = previewMode != .sideBySide
        diffContainer.isHidden = previewMode != .diff
        playContainer.isHidden = !isPlay
        frameLabel.isHidden = isPlay
        frameSlider.isHidden = isPlay
        frameTimeLabel.isHidden = isPlay
        playToggleButton.isHidden = !isPlay
        muteToggleButton.isHidden = !isPlay

        guard let pair = comparisonPair(), let group = currentGroup else {
            clearPreview()
            return
        }

        let marked = markedForTrash[group.id] ?? []
        let leftMarked = marked.contains(pair.keeper.info.url)
        let rightMarked = marked.contains(pair.candidate.info.url)
        updateBadge(leftBadge, marked: leftMarked)
        updateBadge(rightBadge, marked: rightMarked)

        let leftDesc = "\(pair.keeper.info.url.lastPathComponent) — \(pair.keeper.info.resolutionText) · \(pair.keeper.info.formatSummary)"
        let rightDesc = "\(pair.candidate.info.url.lastPathComponent) — \(pair.candidate.info.resolutionText) · \(pair.candidate.info.formatSummary)"
        leftCaption.stringValue = leftDesc
        rightCaption.stringValue = rightDesc
        leftPlayCaption.stringValue = (leftMarked ? "TRASH · " : "KEEP · ") + leftDesc
        rightPlayCaption.stringValue = (rightMarked ? "TRASH · " : "KEEP · ") + rightDesc

        let pct = Int((previewFraction * 100).rounded())
        let sec = pair.keeper.info.duration * previewFraction
        let m = Int(sec) / 60
        let s = Int(sec) % 60
        frameTimeLabel.stringValue = pair.keeper.info.duration > 0 ? String(format: "%d%% (%d:%02d)", pct, m, s) : "\(pct)%"

        if isPlay {
            startLivePlayers(leftURL: pair.keeper.info.url, rightURL: pair.candidate.info.url)
            return
        }

        stopLivePlayers()

        let keeperURL = pair.keeper.info.url
        let candURL = pair.candidate.info.url
        let fraction = previewFraction
        let mode = previewMode
        let matchKind = pair.candidate.matchKind

        switch matchKind {
        case .exact:
            diffMetricsLabel.stringValue = "Byte-for-byte identical files (zero pixel difference)"
        case .nearIdentical(let metrics):
            diffMetricsLabel.stringValue = "Amplified ×4 difference · \(metrics.summaryText)"
        }

        previewTask = Task { [weak self] in
            async let frameA = VideoDeduplicator.previewFrame(for: keeperURL, fraction: fraction, maxEdge: 720)
            async let frameB = VideoDeduplicator.previewFrame(for: candURL, fraction: fraction, maxEdge: 720)
            let (cgA, cgB) = await (frameA, frameB)
            guard let self, !Task.isCancelled else { return }

            if mode == .sideBySide {
                self.leftImageView.image = cgA.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                self.rightImageView.image = cgB.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            } else if mode == .diff {
                if let cgA, let cgB {
                    let diffCG = await Task.detached(priority: .userInitiated) {
                        VideoDeduplicator.amplifiedDiffImage(keeper: cgA, candidate: cgB, gain: 4, maxEdge: 720)
                    }.value
                    guard !Task.isCancelled else { return }
                    self.diffImageView.image = diffCG.map {
                        NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
                    }
                } else {
                    self.diffImageView.image = nil
                }
            }
        }
    }

    private func updateBadge(_ badge: NSTextField, marked: Bool) {
        badge.stringValue = marked ? "TRASH" : "KEEP"
        badge.backgroundColor = (marked ? NSColor.systemRed : NSColor.systemGreen).withAlphaComponent(0.85)
    }

    private func startLivePlayers(leftURL: URL, rightURL: URL) {
        stopLivePlayers()
        let pLeft = AVPlayer(url: leftURL)
        let pRight = AVPlayer(url: rightURL)
        pLeft.isMuted = clipsMuted
        pRight.isMuted = true
        leftPlayer = pLeft
        rightPlayer = pRight
        leftPlayerView.player = pLeft
        rightPlayerView.player = pRight

        // Loop both players cleanly from start when the keeper finishes.
        if let item = pLeft.currentItem {
            let obs = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.previewMode == .play else { return }
                    self.leftPlayer?.seek(to: .zero)
                    self.rightPlayer?.seek(to: .zero)
                    if self.clipsPlaying {
                        self.leftPlayer?.play()
                        self.rightPlayer?.play()
                    }
                }
            }
            playerObservers.append(obs)
        }

        if clipsPlaying {
            pLeft.play()
            pRight.play()
        }
        playToggleButton.title = clipsPlaying ? "Pause" : "Play"
        muteToggleButton.title = clipsMuted ? "Muted" : "Sound On"
    }

    private func stopLivePlayers() {
        for obs in playerObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        playerObservers.removeAll()
        leftPlayer?.pause()
        rightPlayer?.pause()
        leftPlayerView.player = nil
        rightPlayerView.player = nil
        leftPlayer = nil
        rightPlayer = nil
    }

    private func requestThumbnail(for url: URL) {
        guard thumbnailCache[url] == nil, thumbnailTasks[url] == nil else { return }
        thumbnailTasks[url] = Task { [weak self] in
            let cg = await VideoDeduplicator.previewFrame(for: url, fraction: 0.25, maxEdge: 160)
            guard let self, !Task.isCancelled else { return }
            self.thumbnailTasks.removeValue(forKey: url)
            if let cg {
                self.thumbnailCache[url] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                if let idx = self.visibleGroups.firstIndex(where: { $0.keeper.info.url == url }) {
                    self.groupsTable.reloadData(forRowIndexes: IndexSet(integer: idx), columnIndexes: IndexSet(integer: 0))
                }
            }
        }
    }

    // MARK: Actions

    @objc private func filterChanged() {
        let preserve = currentGroup?.id
        filterMode = FilterMode(rawValue: filterSwitch.selectedSegment) ?? .all
        rebuildVisibleGroups(preserveGroupID: preserve)
    }

    @objc private func previewModeChanged() {
        previewMode = PreviewMode(rawValue: previewSwitch.selectedSegment) ?? .sideBySide
        refreshPreview()
    }

    @objc private func frameSliderChanged() {
        previewFraction = frameSlider.doubleValue
        refreshPreview()
    }

    @objc private func toggleClipPlayback() {
        clipsPlaying.toggle()
        if clipsPlaying {
            leftPlayer?.play()
            rightPlayer?.play()
        } else {
            leftPlayer?.pause()
            rightPlayer?.pause()
        }
        playToggleButton.title = clipsPlaying ? "Pause" : "Play"
    }

    @objc private func toggleClipMute() {
        clipsMuted.toggle()
        leftPlayer?.isMuted = clipsMuted
        muteToggleButton.title = clipsMuted ? "Muted" : "Sound On"
    }

    private func refreshAfterSelectionChange(reloadAllGroups: Bool = false) {
        if reloadAllGroups {
            groupsTable.reloadData()
            if visibleGroups.indices.contains(selectedGroupIndex) {
                groupsTable.selectRowIndexes(IndexSet(integer: selectedGroupIndex), byExtendingSelection: false)
            }
        } else if visibleGroups.indices.contains(selectedGroupIndex) {
            groupsTable.reloadData(forRowIndexes: IndexSet(integer: selectedGroupIndex), columnIndexes: IndexSet(integer: 0))
        }
        filesTable.reloadData()
        if let group = currentGroup, group.files.indices.contains(selectedFileIndex) {
            filesTable.selectRowIndexes(IndexSet(integer: selectedFileIndex), byExtendingSelection: false)
        }
        refreshSummaryAndButtons()
        refreshPreview()
    }

    @objc private func toggleTrashCheckbox(_ sender: NSButton) {
        let row = sender.tag
        guard let group = currentGroup, group.files.indices.contains(row) else { return }
        let url = group.files[row].info.url
        var marked = markedForTrash[group.id] ?? []

        if sender.state == .on {
            if group.files.count == 2 {
                // Smooth 1-click swap in a 2-file group.
                marked = [url]
            } else if marked.count + 1 >= group.files.count {
                // Never allow trashing every copy in a group.
                NSSound.beep()
                sender.state = .off
                return
            } else {
                marked.insert(url)
            }
        } else {
            marked.remove(url)
        }

        markedForTrash[group.id] = marked
        refreshAfterSelectionChange()
    }

    @objc private func keepOnlySelectedPressed() {
        guard let group = currentGroup, group.files.indices.contains(selectedFileIndex) else { return }
        let keepURL = group.files[selectedFileIndex].info.url
        markedForTrash[group.id] = Set(group.files.map(\.info.url).filter { $0 != keepURL })
        refreshAfterSelectionChange()
    }

    @objc private func keepAllInGroupPressed() {
        guard let group = currentGroup else { return }
        markedForTrash[group.id] = []
        refreshAfterSelectionChange()
    }

    @objc private func revealSelectedPressed() {
        guard let group = currentGroup, group.files.indices.contains(selectedFileIndex) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([group.files[selectedFileIndex].info.url])
    }

    @objc private func fileRowDoubleClicked() {
        let row = filesTable.clickedRow
        guard let group = currentGroup, group.files.indices.contains(row) else { return }
        selectedFileIndex = row
        refreshGroupActionButtons()
        refreshPreview()
    }

    @objc private func keepAllPressed() {
        for group in report.groups {
            markedForTrash[group.id] = []
        }
        refreshAfterSelectionChange(reloadAllGroups: true)
    }

    @objc private func recommendedPressed() {
        resetToRecommendedSelections()
        refreshAfterSelectionChange(reloadAllGroups: true)
    }

    @objc private func cancelPressed() {
        finish(with: [])
    }

    @objc private func trashPressed() {
        finish(with: allMarkedURLs())
    }

    private func finish(with urls: [URL]) {
        guard !completed else { return }
        completed = true

        withExtendedLifetime(self) {
            previewTask?.cancel()
            previewTask = nil
            for task in thumbnailTasks.values { task.cancel() }
            thumbnailTasks.removeAll()
            stopLivePlayers()

            groupsTable.dataSource = nil
            groupsTable.delegate = nil
            filesTable.dataSource = nil
            filesTable.delegate = nil
            window.delegate = nil
            window.close()

            let callback = onComplete
            onComplete = nil
            callback?(urls)
        }
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        finish(with: [])
    }

    // MARK: NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === groupsTable {
            return visibleGroups.count
        }
        return currentGroup?.files.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === groupsTable {
            return makeGroupRowView(row: row)
        }
        return makeFileCellView(column: tableColumn, row: row)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView else { return }
        if table === groupsTable {
            let row = groupsTable.selectedRow
            guard visibleGroups.indices.contains(row) else { return }
            selectedGroupIndex = row
            selectDefaultCandidateForCurrentGroup()
        } else if table === filesTable {
            let row = filesTable.selectedRow
            guard let group = currentGroup, group.files.indices.contains(row) else { return }
            selectedFileIndex = row
            refreshGroupActionButtons()
            refreshPreview()
        }
    }

    private func makeGroupRowView(row: Int) -> NSView? {
        guard visibleGroups.indices.contains(row) else { return nil }
        let group = visibleGroups[row]
        let id = NSUserInterfaceItemIdentifier("DedupGroupCell")
        let cell = (groupsTable.makeView(withIdentifier: id, owner: nil) as? DedupGroupCell) ?? DedupGroupCell()
        cell.identifier = id

        let marked = markedForTrash[group.id] ?? []
        let trashCount = marked.count
        let trashBytes = group.files.filter { marked.contains($0.info.url) }.reduce(UInt64(0)) { $0 &+ $1.info.fileSize }
        let kindText = group.isExactOnly ? "Exact" : "Near-identical"
        let sizeText = Self.byteFormatter.string(fromByteCount: Int64(trashBytes > 0 ? trashBytes : group.recoverableBytes))
        let subtitle = "\(group.files.count) copies · \(kindText) · \(sizeText)"
        let status = trashCount == 0 ? "Keeping all" : "\(trashCount) to Trash"

        let thumb = thumbnailCache[group.keeper.info.url]
        if thumb == nil { requestThumbnail(for: group.keeper.info.url) }
        cell.configure(
            title: group.keeper.info.url.lastPathComponent,
            subtitle: subtitle,
            status: status,
            dimmedStatus: trashCount == 0,
            thumbnail: thumb
        )
        return cell
    }

    private func makeFileCellView(column: NSTableColumn?, row: Int) -> NSView? {
        guard let group = currentGroup, group.files.indices.contains(row), let colID = column?.identifier.rawValue else {
            return nil
        }
        let entry = group.files[row]
        let marked = markedForTrash[group.id] ?? []
        let isTrashed = marked.contains(entry.info.url)

        if colID == "trash" {
            let id = NSUserInterfaceItemIdentifier("DedupTrashCheck")
            let wrapper = (filesTable.makeView(withIdentifier: id, owner: nil) as? CheckCell) ?? CheckCell()
            wrapper.identifier = id
            wrapper.button.state = isTrashed ? .on : .off
            wrapper.button.tag = row
            wrapper.button.target = self
            wrapper.button.action = #selector(toggleTrashCheckbox(_:))
            wrapper.button.toolTip = isTrashed ? "Marked for Trash" : "Keeping this copy"
            return wrapper
        }

        let id = NSUserInterfaceItemIdentifier("DedupTextCell.\(colID)")
        let cell = (filesTable.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? {
            let v = NSTableCellView()
            v.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            tf.lineBreakMode = colID == "file" ? .byTruncatingMiddle : .byTruncatingTail
            if colID == "size" || colID == "duration" {
                tf.alignment = .right
                tf.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            }
            tf.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(tf)
            v.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ])
            return v
        }()

        let text: String
        switch colID {
        case "file":
            let rel = relativeDisplayPath(entry.info.url)
            text = entry.isKeeper ? "\(rel)  (Best)" : rel
            cell.textField?.font = .systemFont(
                ofSize: NSFont.smallSystemFontSize,
                weight: entry.isKeeper ? .semibold : .regular
            )
            cell.toolTip = entry.info.url.path
        case "resolution":
            text = entry.info.resolutionText
        case "duration":
            text = entry.info.durationText
        case "format":
            text = entry.info.formatSummary
        case "size":
            text = Self.byteFormatter.string(fromByteCount: Int64(entry.info.fileSize))
        case "rating":
            text = entry.info.ratingText
        case "note":
            text = entry.reason
            cell.toolTip = entry.reason
        default:
            text = ""
        }
        cell.textField?.stringValue = text
        cell.textField?.textColor = isTrashed ? .secondaryLabelColor : .labelColor
        return cell
    }
}

// MARK: - Helper Table Cells

private final class CheckCell: NSTableCellView {
    let button = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: centerXAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }
}

private final class DedupGroupCell: NSTableCellView {
    private static let placeholderIcon = NSImage(systemSymbolName: "film", accessibilityDescription: nil)
    private let thumbView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 4
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        thumbView.imageScaling = .scaleProportionallyUpOrDown

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.font = .systemFont(ofSize: 10.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = .systemFont(ofSize: 10.5, weight: .medium)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel, statusLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        for view in [thumbView, textStack] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            thumbView.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbView.widthAnchor.constraint(equalToConstant: 56),
            thumbView.heightAnchor.constraint(equalToConstant: 36),
            textStack.leadingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(title: String, subtitle: String, status: String, dimmedStatus: Bool, thumbnail: NSImage?) {
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        statusLabel.stringValue = status
        statusLabel.textColor = dimmedStatus ? .tertiaryLabelColor : .systemRed
        thumbView.image = thumbnail ?? Self.placeholderIcon
    }
}
