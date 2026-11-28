import AppKit
import AVKit

/// Floating playback bar over the bottom of the video: transport, scrubber, volume, speed, AirPlay, and full screen.
@MainActor
final class PlaybackBar: NSView, AVRoutePickerViewDelegate {
    enum ScrubPhase {
        case began, changed, ended
    }

    static let height: CGFloat = 38
    static let maxWidth: CGFloat = 780
    private static let speeds: [Float] = [0.5, 1.0, 1.25, 1.5, 2.0]

    let previousButton: NSButton = BarButton()
    let skipBackButton: NSButton = BarButton()
    let playPauseButton: NSButton = BarButton()
    let skipForwardButton: NSButton = BarButton()
    let nextButton: NSButton = BarButton()
    let muteButton: NSButton = BarButton()
    let volumeSlider: NSSlider = TrackingSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    let scrubber: NSSlider = TrackingSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    let fullScreenButton: NSButton = BarButton()

    var onScrub: ((ScrubPhase, Double) -> Void)?
    var onVolumeChange: ((Float) -> Void)?
    var onSelectSpeed: ((Float) -> Void)?
    var onInteractionChanged: (() -> Void)?

    var isInteracting: Bool { scrubbing || slidingVolume || menuOpen }

    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "--:--")
    private let speedButton: NSButton = BarButton()
    private let routePicker = AVRoutePickerView()
    private let volumeStack: NSStackView
    private let contentStack: NSStackView
    private let volumeWidth: NSLayoutConstraint

    private var duration: Double = 0
    private var elapsed: Double = 0
    private var showRemaining = false
    private var scrubbing = false
    private var slidingVolume = false
    private var menuOpen = false
    private var displayedPlaying: Bool?
    private var displayedVolumeSymbol: String?
    private var displayedSkip: Int?
    private var displayedSpeed: Float?
    private var displayedFullScreen: Bool?
    private var isMutedState = false
    private var volumeLevel: Float = 1
    private var layoutTier = -1

    init(player: AVPlayer) {
        volumeWidth = volumeSlider.widthAnchor.constraint(equalToConstant: 68)
        volumeStack = Self.group([muteButton, volumeSlider], spacing: 2)
        contentStack = NSStackView()
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        alphaValue = 0

        Self.styleButton(previousButton, "backward.end.fill", "Previous Video", size: 12, weight: .medium, width: 24)
        Self.styleButton(skipBackButton, "gobackward.5", "Skip Back", size: 13, weight: .regular, width: 24)
        Self.styleButton(playPauseButton, "play.fill", "Play", size: 15, weight: .medium, width: 26)
        Self.styleButton(skipForwardButton, "goforward.5", "Skip Forward", size: 13, weight: .regular, width: 24)
        Self.styleButton(nextButton, "forward.end.fill", "Next Video", size: 12, weight: .medium, width: 24)
        Self.styleButton(muteButton, "speaker.wave.3.fill", "Mute", size: 12, weight: .regular, width: 22)
        Self.styleButton(speedButton, "gauge.with.needle", "Playback Speed", size: 13, weight: .regular, width: nil)
        Self.styleButton(fullScreenButton, "arrow.up.left.and.arrow.down.right", "Enter Full Screen",
                         size: 12, weight: .medium, width: 24)

        speedButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        speedButton.setContentHuggingPriority(.required, for: .horizontal)
        speedButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        speedButton.target = self
        speedButton.action = #selector(openSpeedMenu)

        for label in [elapsedLabel, durationLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byClipping
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        }
        elapsedLabel.alignment = .right
        durationLabel.alignment = .left
        let toggleRemaining = NSClickGestureRecognizer(target: self, action: #selector(toggleRemainingTime))
        durationLabel.addGestureRecognizer(toggleRemaining)
        durationLabel.toolTip = "Toggle Remaining Time"

        scrubber.controlSize = .small
        scrubber.isContinuous = true
        scrubber.isEnabled = false
        scrubber.refusesFirstResponder = true
        scrubber.target = self
        scrubber.action = #selector(scrubberChanged)
        scrubber.setAccessibilityLabel("Timeline")
        scrubber.setContentHuggingPriority(.init(1), for: .horizontal)
        scrubber.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        (scrubber as? TrackingSlider)?.onTrackingChanged = { [weak self] active in
            self?.scrubberTrackingChanged(active)
        }

        volumeSlider.controlSize = .small
        volumeSlider.isContinuous = true
        volumeSlider.refusesFirstResponder = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged)
        volumeSlider.setAccessibilityLabel("Volume")
        volumeWidth.isActive = true
        (volumeSlider as? TrackingSlider)?.onTrackingChanged = { [weak self] active in
            self?.volumeTrackingChanged(active)
        }

        routePicker.player = player
        routePicker.isRoutePickerButtonBordered = false
        routePicker.setRoutePickerButtonColor(.labelColor, for: .normal)
        routePicker.setRoutePickerButtonColor(.labelColor.withAlphaComponent(0.65), for: .normalHighlighted)
        routePicker.setRoutePickerButtonColor(.controlAccentColor, for: .active)
        routePicker.setRoutePickerButtonColor(.controlAccentColor, for: .activeHighlighted)
        routePicker.delegate = self
        routePicker.toolTip = "AirPlay"
        routePicker.setAccessibilityLabel("AirPlay")
        routePicker.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            routePicker.widthAnchor.constraint(equalToConstant: 20),
            routePicker.heightAnchor.constraint(equalToConstant: 20),
        ])

        let transportStack = Self.group([previousButton, skipBackButton, playPauseButton, skipForwardButton, nextButton],
                                        spacing: 2)
        let timelineStack = Self.group([elapsedLabel, scrubber, durationLabel], spacing: 6)
        timelineStack.setContentHuggingPriority(.init(1), for: .horizontal)
        timelineStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let auxStack = Self.group([speedButton, routePicker, fullScreenButton], spacing: 2)

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.distribution = .fill
        contentStack.spacing = 12
        contentStack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        for group in [transportStack, timelineStack, volumeStack, auxStack] {
            contentStack.addArrangedSubview(group)
        }

        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.appearance = NSAppearance(named: .darkAqua)
            glass.cornerRadius = Self.height / 2
            glass.contentView = contentStack
            Self.fill(self, with: glass)
            contentStack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
                contentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
                contentStack.topAnchor.constraint(equalTo: topAnchor),
                contentStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        } else {
            let effect = NSVisualEffectView()
            effect.material = .hudWindow
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.maskImage = Self.capsule(radius: Self.height / 2)
            Self.fill(effect, with: contentStack)
            Self.fill(self, with: effect)
        }

        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        showPlaying(false)
        showSkipInterval(Int(Preferences.skip))
        showSpeed(1)
        showFullScreen(false)
        refreshTooltips()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue >= 0.05, !isHidden else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let volumeRect = volumeStack.convert(volumeStack.bounds, to: self).insetBy(dx: -4, dy: -6)
        guard volumeRect.contains(point) else { return }
        let raw = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            ? event.scrollingDeltaY : event.scrollingDeltaX
        guard raw != 0 else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.004 : 0.05
        let base: Float = isMutedState ? 0 : volumeLevel
        let next = min(max(base + Float(raw * scale), 0), 1)
        onVolumeChange?(next)
    }

    override func layout() {
        super.layout()
        if updateResponsiveLayout() { super.layout() }
    }

    /// Progressively hides lower-priority controls in narrow windows so previous, play/pause,
    /// next, scrubbing, volume, and full screen always remain usable.
    @discardableResult
    private func updateResponsiveLayout() -> Bool {
        let width = bounds.width
        guard width > 0 else { return false }
        let tier = width >= 540 ? 0 : width >= 455 ? 1 : width >= 375 ? 2 : 3
        guard tier != layoutTier else { return false }
        layoutTier = tier
        let hideSkips = tier >= 1
        skipBackButton.isHidden = hideSkips
        skipForwardButton.isHidden = hideSkips
        routePicker.isHidden = tier >= 1
        elapsedLabel.isHidden = tier >= 2
        durationLabel.isHidden = tier >= 2
        speedButton.isHidden = tier >= 3
        volumeWidth.constant = tier == 0 ? 68 : tier == 1 ? 62 : tier == 2 ? 52 : 44
        contentStack.spacing = tier >= 2 ? 8 : 12
        return true
    }

    func refreshTooltips() {
        previousButton.toolTip = ShortcutAction.previousVideo.tooltip("Previous Video")
        nextButton.toolTip = ShortcutAction.nextVideo.tooltip("Next Video")
        let playing = displayedPlaying ?? false
        playPauseButton.toolTip = ShortcutAction.playPause.tooltip(playing ? "Pause" : "Play")
        let skip = displayedSkip ?? Int(Preferences.skip)
        skipBackButton.toolTip = ShortcutAction.skipBack.tooltip("Skip Back \(skip) Seconds")
        skipForwardButton.toolTip = ShortcutAction.skipForward.tooltip("Skip Forward \(skip) Seconds")
        let muteLabel = isMutedState || volumeLevel == 0 ? "Unmute" : "Mute"
        muteButton.toolTip = ShortcutAction.mute.tooltip(muteLabel)
    }

    func showPlaying(_ playing: Bool) {
        guard displayedPlaying != playing else { return }
        displayedPlaying = playing
        let symbol = playing ? "pause.fill" : "play.fill"
        let label = playing ? "Pause" : "Play"
        playPauseButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        playPauseButton.toolTip = ShortcutAction.playPause.tooltip(label)
        playPauseButton.setAccessibilityLabel(label)
    }

    func showSkipInterval(_ seconds: Int) {
        guard displayedSkip != seconds else { return }
        displayedSkip = seconds
        let backLabel = "Skip Back \(seconds) Seconds"
        let forwardLabel = "Skip Forward \(seconds) Seconds"
        skipBackButton.image = NSImage(systemSymbolName: "gobackward.\(seconds)", accessibilityDescription: backLabel)
            ?? NSImage(systemSymbolName: "gobackward", accessibilityDescription: backLabel)
        skipBackButton.toolTip = ShortcutAction.skipBack.tooltip(backLabel)
        skipBackButton.setAccessibilityLabel(backLabel)
        skipForwardButton.image = NSImage(systemSymbolName: "goforward.\(seconds)", accessibilityDescription: forwardLabel)
            ?? NSImage(systemSymbolName: "goforward", accessibilityDescription: forwardLabel)
        skipForwardButton.toolTip = ShortcutAction.skipForward.tooltip(forwardLabel)
        skipForwardButton.setAccessibilityLabel(forwardLabel)
    }

    func showTime(elapsed: Double, duration: Double) {
        guard !scrubbing else { return }
        let validDuration = duration.isFinite && duration > 0 ? duration : 0
        let clamped = validDuration > 0 ? min(max(elapsed.isFinite ? elapsed : 0, 0), validDuration) : 0
        self.duration = validDuration
        self.elapsed = clamped
        guard !isHidden, alphaValue >= 0.01 else { return }
        syncTimelineUI()
    }

    /// Flushes stored playback position to the scrubber and labels right before the bar fades in.
    func refreshDisplay() {
        syncTimelineUI()
    }

    func resetTimeline() {
        let wasInteracting = isInteracting
        scrubbing = false
        duration = 0
        elapsed = 0
        scrubber.isEnabled = false
        scrubber.doubleValue = 0
        elapsedLabel.stringValue = "0:00"
        durationLabel.stringValue = "--:--"
        if wasInteracting { onInteractionChanged?() }
    }

    func showVolume(_ volume: Float, muted: Bool) {
        volumeLevel = volume
        isMutedState = muted
        if !slidingVolume, volumeSlider.floatValue != volume { volumeSlider.floatValue = volume }
        volumeSlider.alphaValue = muted ? 0.5 : 1
        let percent = Int((volume * 100).rounded())
        volumeSlider.setAccessibilityValue("\(percent)%")
        volumeSlider.toolTip = muted ? "Volume (Muted)" : "Volume (\(percent)%)"
        let symbol = Self.volumeSymbol(volume, muted: muted)
        guard symbol != displayedVolumeSymbol else { return }
        displayedVolumeSymbol = symbol
        let label = muted || volume == 0 ? "Unmute" : "Mute"
        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        muteButton.toolTip = ShortcutAction.mute.tooltip(label)
        muteButton.setAccessibilityLabel(label)
    }

    func showSpeed(_ rate: Float) {
        let normalized = rate > 0 ? rate : 1
        guard displayedSpeed != normalized else { return }
        displayedSpeed = normalized
        let label = Self.speedLabel(normalized)
        if abs(normalized - 1) < 0.01 {
            speedButton.title = ""
            speedButton.image = NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: "Playback Speed")
            speedButton.imagePosition = .imageOnly
            speedButton.contentTintColor = .labelColor
            speedButton.toolTip = "Playback Speed"
        } else {
            speedButton.image = nil
            speedButton.title = label
            speedButton.imagePosition = .noImage
            speedButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            speedButton.contentTintColor = .controlAccentColor
            speedButton.toolTip = "Playback Speed (\(label))"
        }
        speedButton.setAccessibilityLabel("Playback Speed")
        speedButton.setAccessibilityValue(label)
    }

    func showFullScreen(_ fullScreen: Bool) {
        guard displayedFullScreen != fullScreen else { return }
        displayedFullScreen = fullScreen
        let symbol = fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        let label = fullScreen ? "Exit Full Screen" : "Enter Full Screen"
        fullScreenButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        fullScreenButton.toolTip = label
        fullScreenButton.setAccessibilityLabel(label)
    }

    static func volumeSymbol(_ volume: Float, muted: Bool) -> String {
        switch volume {
        case _ where muted || volume == 0: "speaker.slash.fill"
        case ..<0.34: "speaker.wave.1.fill"
        case ..<0.67: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }

    static func formatTime(_ seconds: Double, rounding: FloatingPointRoundingRule = .down) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds.rounded(rounding))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }

    private func syncTimelineUI() {
        let enabled = duration > 0
        if scrubber.isEnabled != enabled { scrubber.isEnabled = enabled }
        if !scrubbing {
            let fraction = enabled ? elapsed / duration : 0
            if abs(scrubber.doubleValue - fraction) > 0.0005 || fraction == 0 || fraction == 1 {
                scrubber.doubleValue = fraction
            }
        }
        refreshTimeLabels()
    }

    private func refreshTimeLabels() {
        let elapsedText = Self.formatTime(elapsed)
        if elapsedLabel.stringValue != elapsedText { elapsedLabel.stringValue = elapsedText }
        let durationText: String
        if duration > 0 {
            if showRemaining {
                durationText = "-\(Self.formatTime(max(0, duration - elapsed), rounding: .up))"
            } else {
                durationText = Self.formatTime(duration, rounding: .toNearestOrAwayFromZero)
            }
        } else {
            durationText = "--:--"
        }
        if durationLabel.stringValue != durationText { durationLabel.stringValue = durationText }
    }

    @objc private func toggleRemainingTime() {
        guard duration > 0 else { return }
        showRemaining.toggle()
        refreshTimeLabels()
    }

    private func scrubberTrackingChanged(_ active: Bool) {
        if active {
            guard duration > 0 else { return }
            scrubbing = true
            onInteractionChanged?()
            onScrub?(.began, elapsed)
        } else {
            guard scrubbing else { return }
            scrubbing = false
            let target = min(max(scrubber.doubleValue, 0), 1) * duration
            elapsed = target
            refreshTimeLabels()
            onScrub?(.ended, target)
            onInteractionChanged?()
        }
    }

    @objc private func scrubberChanged() {
        guard duration > 0 else { return }
        let target = min(max(scrubber.doubleValue, 0), 1) * duration
        elapsed = target
        refreshTimeLabels()
        onScrub?(scrubbing ? .changed : .ended, target)
    }

    private func volumeTrackingChanged(_ active: Bool) {
        guard slidingVolume != active else { return }
        slidingVolume = active
        onInteractionChanged?()
    }

    @objc private func volumeChanged() {
        onVolumeChange?(volumeSlider.floatValue)
    }

    @objc private func openSpeedMenu() {
        let menu = NSMenu(title: "Playback Speed")
        let current = displayedSpeed ?? 1
        for rate in Self.speeds {
            let item = NSMenuItem(title: Self.speedLabel(rate), action: #selector(pickSpeed(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = rate
            item.state = abs(current - rate) < 0.01 ? .on : .off
            menu.addItem(item)
        }
        menuOpen = true
        onInteractionChanged?()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: speedButton.bounds.height + 6), in: speedButton)
        menuOpen = false
        onInteractionChanged?()
    }

    @objc private func pickSpeed(_ item: NSMenuItem) {
        guard let rate = item.representedObject as? Float else { return }
        onSelectSpeed?(rate)
    }

    // MARK: AVRoutePickerViewDelegate

    nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        Task { @MainActor [weak self] in
            self?.menuOpen = true
            self?.onInteractionChanged?()
        }
    }

    nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        Task { @MainActor [weak self] in
            self?.menuOpen = false
            self?.onInteractionChanged?()
        }
    }

    // MARK: Helpers

    private static func speedLabel(_ rate: Float) -> String {
        if rate == Float(Int(rate)) { return "\(Int(rate))×" }
        let formatted = String(format: "%.2f", rate)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
        return "\(formatted)×"
    }

    private static func styleButton(
        _ button: NSButton, _ symbol: String, _ description: String, size: CGFloat, weight: NSFont.Weight,
        width: CGFloat?
    ) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: size, weight: weight)
        button.imageScaling = .scaleNone
        button.contentTintColor = .labelColor
        button.toolTip = description
        button.setAccessibilityLabel(description)
        button.refusesFirstResponder = true
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        if let width { button.widthAnchor.constraint(equalToConstant: width).isActive = true }
    }

    private static func group(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = spacing
        return stack
    }

    private static func fill(_ parent: NSView, with child: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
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

/// Reports exact mouse-tracking start and end around AppKit’s synchronous slider tracking loop.
private final class TrackingSlider: NSSlider {
    var onTrackingChanged: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onTrackingChanged?(true)
        super.mouseDown(with: event)
        onTrackingChanged?(false)
    }
}

/// Borderless icon button with a subtle hover pill inside the glass playback bar.
private final class BarButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false {
        didSet { if hovered != oldValue { updateHoverFill() } }
    }

    override var isEnabled: Bool {
        didSet { if !isEnabled { hovered = false } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled { hovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hovered = false
    }

    private func updateHoverFill() {
        layer?.backgroundColor = hovered ? NSColor.white.withAlphaComponent(0.14).cgColor : nil
    }
}
