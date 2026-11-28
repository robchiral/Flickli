import AppKit
import AVFoundation
import UniformTypeIdentifiers

@MainActor
final class FlickliController: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSMenuItemValidation, NSMenuDelegate {
    private struct Move {
        let from: URL
        let to: URL
        /// The queue row the video had, or nil when it was not queued.
        let row: Int?
        let queueID: UUID
        let destinationWasExcluded: Bool
        let wasCurrent: Bool
        let trashed: Bool
    }

    /// Move to lists at most this many folders.
    private static let moveFolderLimit = 200

    private enum Symbol {
        static let warning = "exclamationmark.triangle.fill"
    }

    private let player = AVPlayer()
    private lazy var view = PlayerWindow(player: player)
    private var queue = PlaybackQueue()
    private var current: URL?
    private var currentRating: Rating?
    private var repeatMode: RepeatMode = .off
    private var moveFolder: URL?
    private var moveTargets: [URL] = []
    private var moveListTask: Task<Void, Never>?
    private var settings: SettingsWindow?
    private var moves: [[Move]] = []
    private var excluded: Set<URL> = []
    private var grants: [URL] = []
    private var volumes: Set<String> = []
    private var root: URL?
    private var scope: URL?
    private var library = LibraryFile()
    private var libraryWritable = false
    private var sessionID = UUID()
    private var queueID = UUID()
    private var scanTask: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    private var operationTask: Task<Void, Never>?
    private var dedupTask: Task<Void, Never>?
    private var dedupProgress: DeduplicateProgressSheet?
    private var dedupReview: DeduplicateReviewWindow?
    private var ratingTask: Task<Void, Never>?
    private var statusObservation: NSKeyValueObservation?
    private var durationObservation: NSKeyValueObservation?
    private var playbackObservations: [NSKeyValueObservation] = []
    private var timeObserver: Any?
    private var preloaded: (url: URL, asset: AVURLAsset)?
    private var preloadTask: Task<Void, Never>?
    private var ratings: [URL: Rating] = [:]
    private var pendingRatings: Set<URL> = []
    private var ratingLoader: Task<Void, Never>?
    private var seekTarget: CMTime?
    private var reachedEnd = false
    private var isScrubbing = false
    private var wasPlayingBeforeScrub = false
    private var scrubSeekInFlight = false
    private var resumeAfterScrubSeek = false
    private var pendingScrubTarget: CMTime?
    private var playbackStarted = false
    private var waitingForScan = false
    /// A video to start with once a scan finds it, after playing it from the library.
    private var pendingStart: URL?
    private var deferredPlaybackEnd = false
    private var scannedSubfolders = true
    private let moveMenu = NSMenu(title: "Move to")
    private let playlistsMenu = NSMenu(title: "Saved Playlists")
    private let queueMenu = NSMenu(title: "Queue")
    private var busy: Bool { operationTask != nil || dedupTask != nil || dedupReview != nil }

    // MARK: - App life cycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        Preferences.register()
        let defaults = UserDefaults.standard
        player.volume = min(max(defaults.float(forKey: Preferences.volume), 0), 1)
        player.isMuted = defaults.bool(forKey: Preferences.muted)
        setupMenus()
        connect(view.openFolderButton, #selector(openFolder))
        connect(view.openVideosButton, #selector(openFiles))
        connect(view.playQueueButton, #selector(next))
        connect(view.shuffleButton, #selector(toggleShuffle))
        connect(view.repeatButton, #selector(cycleRepeat))
        connect(view.rating, #selector(rateFromToolbar(_:)))
        connect(view.trashItem, #selector(moveCurrentToTrash))
        view.browser.delegate = self
        connect(view.playbackBar.previousButton, #selector(previous))
        connect(view.playbackBar.skipBackButton, #selector(skipBackward))
        connect(view.playbackBar.playPauseButton, #selector(togglePlayback))
        connect(view.playbackBar.skipForwardButton, #selector(skipForward))
        connect(view.playbackBar.nextButton, #selector(next))
        connect(view.playbackBar.muteButton, #selector(toggleMute))
        connect(view.playbackBar.fullScreenButton, #selector(toggleFullScreen))
        view.playbackBar.onVolumeChange = { [weak self] value in self?.setVolumeFromSlider(value) }
        view.playbackBar.onScrub = { [weak self] phase, seconds in self?.handleScrub(phase: phase, seconds: seconds) }
        view.playbackBar.onSelectSpeed = { [weak self] rate in self?.setPlaybackSpeed(rate) }
        playbackObservations = [
            player.observe(\.volume) { [weak self] _, _ in Task { @MainActor in self?.refreshVolume() } },
            player.observe(\.isMuted) { [weak self] _, _ in Task { @MainActor in self?.refreshVolume() } },
            player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshPlaybackState() }
            },
            player.observe(\.defaultRate, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshPlaybackSpeed() }
            },
        ]
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.refreshTimeline(time: time) }
        }
        refreshVolume()
        view.onDrop = { [weak self] urls in self?.openDropped(urls) ?? false }
        moveMenu.delegate = self
        view.moveMenu.delegate = self
        view.table.dataSource = self
        view.table.delegate = self
        view.table.target = self
        view.table.doubleAction = #selector(playSelected)
        view.table.menu = queueMenu
        queueMenu.delegate = self
        view.videoMenu.delegate = self

        NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            let identity = ObjectIdentifier(item)
            MainActor.assumeIsolated {
                guard let self, let current = self.player.currentItem,
                      ObjectIdentifier(current) == identity else { return }
                self.finishedPlaying()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                self?.driveRemoved(volume)
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshMoveTargets()
                if self.libraryShowing {
                    self.view.browser.refreshLoaded()
                } else {
                    self.view.browser.markNeedsRefresh()
                }
            }
        }

        refreshMoveMenus()
        refreshPlaylistsMenu()
        view.showCurrent(current)
        view.table.reloadData()
        selectCurrent()
        refreshControls()
        view.window.makeKeyAndOrderFront(nil)
        view.windowDidAppear()
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        UserDefaults.standard.set(player.volume, forKey: Preferences.volume)
        UserDefaults.standard.set(player.isMuted, forKey: Preferences.muted)
        view.saveLayout()
        clearSession()
    }

    // MARK: - Opening

    /// Finder’s Open With and drops. A folder inside the open library is queued and videos
    /// inside it are added, so the library keeps one .flickli.json. Anything else opens anew.
    func application(_ application: NSApplication, open urls: [URL]) {
        if busy || queueInLibrary(urls) {
            urls.forEach { $0.stopAccessingSecurityScopedResource() }
            return
        }
        if urls.count == 1, let folder = urls.first, Self.isFolder(folder) {
            openLibrary(folder)
        } else {
            openStandalone(urls)
        }
    }

    /// Returns false when nothing lies inside the open library.
    private func queueInLibrary(_ urls: [URL]) -> Bool {
        guard let root else { return false }
        if urls.count == 1, let selected = urls.first, Self.isFolder(selected) {
            guard let folder = MediaFiles.canonical(selected, directory: true),
                  folder.path == root.path || containsInLibrary(folder) else { return false }
            startScan(folder)
            return true
        }
        return addFromLibrary(urls)
    }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private func chooseFolders(_ title: String, at directory: URL? = nil, message: String? = nil) -> [URL] {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message ?? ""
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        panel.resolvesAliases = false
        return panel.runModal() == .OK ? panel.urls : []
    }

    @objc private func openFolder() {
        guard !busy, let selected = chooseFolders("Open video folder").first else { return }
        openLibrary(selected)
    }

    private func openLibrary(_ selected: URL) {
        guard let folder = MediaFiles.canonical(selected, directory: true) else {
            selected.stopAccessingSecurityScopedResource()
            message("The selected folder is unavailable.", symbol: Symbol.warning)
            return
        }
        clearSession()
        grants = [selected]
        rememberVolume(for: folder)
        root = folder
        view.browser.setRoot(folder)
        setMoveFolder(folder)
        startScan(folder)
        loadLibrary(folder)
    }

    @objc private func queueFolder() {
        guard !busy, let root else { return }
        let before = sessionID
        guard let selected = chooseFolders("Choose a folder within the open library", at: scope ?? root).first else {
            return
        }
        defer { selected.stopAccessingSecurityScopedResource() }
        guard before == sessionID else { return }
        guard let folder = MediaFiles.canonical(selected, directory: true),
              folder.path == root.path || containsInLibrary(folder) else {
            message("Choose a folder inside the open library.", symbol: Symbol.warning)
            return
        }
        startScan(folder)
    }

    @objc private func openFiles() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "Open videos"
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        if let m4v = UTType(filenameExtension: "m4v") { panel.allowedContentTypes.append(m4v) }
        panel.directoryURL = scope ?? root
        let before = sessionID
        guard panel.runModal() == .OK else { return }
        let selected = panel.urls
        guard before == sessionID else {
            selected.forEach { $0.stopAccessingSecurityScopedResource() }
            return
        }
        guard root != nil else {
            openStandalone(selected)
            return
        }
        defer { selected.forEach { $0.stopAccessingSecurityScopedResource() } }
        if !addFromLibrary(selected) {
            message("Choose videos inside the open library.", symbol: Symbol.warning)
        }
    }

    /// Queues the videos that lie inside the open library. Returns false when none do.
    private func addFromLibrary(_ selected: [URL]) -> Bool {
        let files = selected.compactMap { MediaFiles.canonical($0) }.filter {
            containsInLibrary($0) && MediaFiles.isRegularVideo($0)
        }
        guard !files.isEmpty else { return false }
        let before = queue.files.count
        let wasPlaying = current != nil
        excluded.subtract(files)
        append(files)
        let added = queue.files.count - before
        if wasPlaying {
            message(added == 0 ? "Already in the queue" : "Added \(added) video\(added == 1 ? "" : "s") to the queue",
                    symbol: "text.badge.plus")
        }
        return true
    }

    private func openDropped(_ urls: [URL]) -> Bool {
        guard !busy, NSApp.modalWindow == nil else { return false }
        application(NSApp, open: urls)
        return true
    }

    private func openStandalone(_ selected: [URL]) {
        let entries = selected.compactMap { grant -> (URL, URL)? in
            guard let file = MediaFiles.canonical(grant), MediaFiles.isRegularVideo(file) else { return nil }
            return (grant, file)
        }
        let accepted = Set(entries.map { $0.0 })
        selected.filter { !accepted.contains($0) }.forEach { $0.stopAccessingSecurityScopedResource() }
        guard !entries.isEmpty else {
            message("Choose an MP4, MOV, or M4V video.", symbol: Symbol.warning)
            return
        }
        clearSession()
        grants = entries.map { $0.0 }
        entries.forEach { rememberVolume(for: $0.1) }
        append(entries.map { $0.1 })
    }

    private func rememberVolume(for url: URL) {
        if let volume = MediaFiles.volume(of: url) { volumes.insert(volume.path) }
    }

    private func containsInLibrary(_ url: URL) -> Bool {
        guard let root, MediaFiles.relativePath(url, inside: root) != nil,
              let volume = MediaFiles.volume(of: url) else { return false }
        return volumes.contains(volume.path)
    }

    // MARK: - Session

    private func clearSession() {
        sessionID = UUID()
        dedupTask?.cancel()
        dedupTask = nil
        if let progress = dedupProgress {
            dedupProgress = nil
            progress.dismiss(from: view.window)
        }
        if let review = dedupReview {
            dedupReview = nil
            review.closeWithoutTrashing()
        }
        libraryTask?.cancel()
        libraryTask = nil
        operationTask?.cancel()
        operationTask = nil
        ratingLoader?.cancel()
        ratingLoader = nil
        pendingRatings.removeAll()
        ratings.removeAll()
        resetQueue()
        moveListTask?.cancel()
        moveListTask = nil
        moveFolder = nil
        moveTargets.removeAll()
        moves.removeAll()
        volumes.removeAll()
        root = nil
        library = LibraryFile()
        libraryWritable = false
        grants.forEach { $0.stopAccessingSecurityScopedResource() }
        grants.removeAll()
        view.browser.setRoot(nil)
        refreshMoveMenus()
        refreshPlaylistsMenu()
        message("")
        refreshControls()
    }

    private func resetQueue() {
        queueID = UUID()
        scanTask?.cancel()
        scanTask = nil
        clearPreload()
        scope = nil
        waitingForScan = false
        pendingStart = nil
        excluded.removeAll()
        queue = PlaybackQueue()
        view.table.reloadData()
        playbackStarted = false
        show(nil)
    }

    private func clearPreload() {
        preloadTask?.cancel()
        preloadTask = nil
        preloaded = nil
    }

    /// Preloads container metadata and rating for the next clip in playback order so advancing feels instant.
    private func preloadNext() {
        preloadTask?.cancel()
        preloadTask = nil
        guard !busy, let nextURL = queue.adjacent(to: current, step: 1, wrap: repeatMode == .all),
              nextURL != current else {
            preloaded = nil
            return
        }
        if preloaded?.url == nextURL { return }
        preloaded = nil
        let id = sessionID
        let asset = AVURLAsset(url: nextURL)
        let needsRating = ratings[nextURL] == nil
        preloadTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            _ = try? await asset.load(.tracks, .duration, .isPlayable)
            let rating: Rating? = needsRating
                ? (try? await Self.diskWork(.utility) { try MediaFiles.rating(for: nextURL) }.get())
                : nil
            guard let self, !Task.isCancelled, self.sessionID == id,
                  self.queue.adjacent(to: self.current, step: 1, wrap: self.repeatMode == .all) == nextURL else { return }
            self.preloaded = (nextURL, asset)
            if let rating, self.ratings[nextURL] == nil {
                self.ratings[nextURL] = rating
                if rating != .unrated { self.reloadRows([nextURL]) }
            }
        }
    }

    private func driveRemoved(_ volume: URL?) {
        guard let volume, volumes.contains(volume.standardizedFileURL.path) else { return }
        clearSession()
        message("Drive disconnected.")
    }

    // MARK: - Queue and playback

    private func startScan(_ folder: URL, startingAt start: URL? = nil) {
        let shuffle = queue.shuffle
        resetQueue()
        queue.setShuffle(shuffle, current: nil)
        scope = folder
        pendingStart = start
        message("")
        scannedSubfolders = Preferences.subfolders
        let stream = MediaFiles.scan(folder, recursive: scannedSubfolders)
        let id = queueID
        scanTask = Task { [weak self] in
            var unreadable = false
            for await batch in stream {
                guard let self, !Task.isCancelled, self.queueID == id else { return }
                unreadable = unreadable || batch.skippedUnreadableItems
                self.append(batch.files)
            }
            guard let self, !Task.isCancelled, self.queueID == id else { return }
            self.scanTask = nil
            if self.pendingStart != nil {
                self.pendingStart = nil
                if !self.playbackStarted, !self.busy { self.advance(step: 1) }
            }
            if self.waitingForScan {
                self.waitingForScan = false
                if self.repeatMode == .all { self.advance(step: 1) }
            }
            self.refreshControls()
            if self.queue.files.isEmpty {
                self.message(unreadable ? "The folder could not be read." : "No MP4, MOV, or M4V videos found.")
            } else if unreadable {
                self.message("Some folder items could not be read.", symbol: Symbol.warning)
            }
        }
        refreshControls()
    }

    private func append(_ urls: [URL]) {
        let available = excluded.isEmpty ? urls : urls.filter { !excluded.contains($0) }
        let range = queue.append(available, current: current)
        guard !range.isEmpty else { return }
        view.table.noteNumberOfRowsChanged()
        if !busy, !playbackStarted || waitingForScan {
            if let start = pendingStart {
                if queue.contains(start) {
                    pendingStart = nil
                    jump(to: start)
                }
            } else {
                waitingForScan = false
                advance(step: 1)
            }
        }
        refreshCount()
        preloadNext()
    }

    private func show(_ url: URL?) {
        waitingForScan = false
        deferredPlaybackEnd = false
        reachedEnd = false
        seekTarget = nil
        isScrubbing = false
        wasPlayingBeforeScrub = false
        scrubSeekInFlight = false
        resumeAfterScrubSeek = false
        pendingScrubTarget = nil
        ratingTask?.cancel()
        ratingTask = nil
        statusObservation = nil
        durationObservation = nil
        let previous = current
        current = url
        currentRating = url.flatMap { ratings[$0] }
        view.playbackBar.resetTimeline()
        view.showCurrent(url)
        reloadRows([previous, url])
        view.browser.redraw([previous, url])
        if let url {
            playbackStarted = true
            queue.markPlayed(url)
            view.emptyMessage = ""
            selectCurrent()
            let item: AVPlayerItem
            if let cached = preloaded, cached.url == url {
                item = AVPlayerItem(asset: cached.asset)
                preloaded = nil
            } else {
                item = AVPlayerItem(url: url)
            }
            player.replaceCurrentItem(with: item)
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.player.currentItem === item else { return }
                    if item.status == .failed {
                        self.message("This video could not be played.", symbol: Symbol.warning)
                    } else if item.status == .readyToPlay {
                        self.refreshTimeline()
                    }
                }
            }
            durationObservation = item.observe(\.duration, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.player.currentItem === item else { return }
                    self.refreshTimeline()
                }
            }
            player.play()
            readRating(url)
            preloadNext()
        } else {
            clearPreload()
            player.pause()
            player.replaceCurrentItem(with: nil)
            view.table.deselectAll(nil)
        }
        refreshControls()
    }

    private func selectCurrent() {
        if let current, let row = queue.index(of: current) {
            view.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            view.table.scrollRowToVisible(row)
        }
    }

    private func finishedPlaying() {
        guard current != nil else { return }
        if busy {
            deferredPlaybackEnd = true
            return
        }
        if repeatMode == .one {
            replay()
        } else if let next = queue.adjacent(to: current, step: 1, wrap: false) {
            show(next)
        } else if scanTask != nil {
            waitingForScan = true
        } else if repeatMode == .all {
            advance(step: 1)
        } else {
            reachedEnd = true
        }
    }

    private func advance(step: Int) {
        guard !busy, let target = neighbor(of: current, step: step, wrap: repeatMode == .all) else { return }
        message("")
        if target == current { replay() } else { show(target) }
    }

    private func neighbor(of file: URL?, step: Int, wrap: Bool) -> URL? {
        step > 0 ? queue.next(after: file, wrap: wrap) : queue.adjacent(to: file, step: step, wrap: wrap)
    }

    /// Plays a video picked from a list. While shuffled it plays next, so the rest of the pass still follows.
    private func jump(to file: URL) {
        queue.playNext(file, after: current)
        show(file)
    }

    private func handleDeferredEnd() {
        if deferredPlaybackEnd {
            deferredPlaybackEnd = false
            finishedPlaying()
        } else if waitingForScan,
                  queue.adjacent(to: current, step: 1, wrap: scanTask == nil && repeatMode == .all) != nil {
            waitingForScan = false
            advance(step: 1)
        }
    }

    @objc private func previous() { advance(step: -1) }
    @objc private func next() { advance(step: 1) }

    @objc private func replay() {
        guard !busy, current != nil else { return }
        waitingForScan = false
        reachedEnd = false
        player.seek(to: .zero)
        if let duration = player.currentItem?.duration, duration.isNumeric {
            view.playbackBar.showTime(elapsed: 0, duration: duration.seconds)
        }
        player.play()
    }

    private var libraryShowing: Bool { view.panelMode == .library && view.isSidebarVisible }

    private var canGoPrevious: Bool {
        !busy && current != nil && queue.adjacent(to: current, step: -1, wrap: repeatMode == .all) != nil
    }

    private var canGoNext: Bool {
        !busy && !queue.files.isEmpty
            && (current == nil || queue.adjacent(to: current, step: 1, wrap: repeatMode == .all) != nil)
    }

    @objc private func playSelected() {
        guard !busy else { return }
        if libraryShowing {
            view.browser.openSelection()
            return
        }
        let row = view.table.clickedRow >= 0 ? view.table.clickedRow : view.table.selectedRow
        guard queue.files.indices.contains(row) else { return }
        message("")
        jump(to: queue.files[row])
    }

    @objc private func togglePlayback() {
        guard !busy, let item = player.currentItem else { return }
        if player.timeControlStatus != .paused {
            player.pause()
            return
        }
        let atEnd = reachedEnd || (item.duration.isNumeric && CMTimeCompare(
            item.currentTime(), CMTimeSubtract(item.duration, CMTime(seconds: 0.05, preferredTimescale: 600))
        ) >= 0)
        if atEnd {
            reachedEnd = false
            player.seek(to: .zero)
            if item.duration.isNumeric {
                view.playbackBar.showTime(elapsed: 0, duration: item.duration.seconds)
            }
        }
        player.play()
    }

    @objc private func skipForward() { skip(by: Preferences.skip) }
    @objc private func skipBackward() { skip(by: -Preferences.skip) }

    /// Repeated presses build on the pending target, so holding a key keeps moving.
    private func skip(by seconds: Double) {
        guard !busy, let item = player.currentItem, item.status == .readyToPlay else { return }
        reachedEnd = false
        let requested = CMTimeMaximum(.zero, CMTimeAdd(seekTarget ?? player.currentTime(),
                                                       CMTime(seconds: seconds, preferredTimescale: 600)))
        let target = item.duration.isNumeric ? CMTimeMinimum(requested, item.duration) : requested
        seekTarget = target
        if item.duration.isNumeric {
            view.playbackBar.showTime(elapsed: target.seconds, duration: item.duration.seconds)
        }
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                if self?.seekTarget == target { self?.seekTarget = nil }
            }
        }
    }

    private func handleScrub(phase: PlaybackBar.ScrubPhase, seconds: Double) {
        guard !busy, let item = player.currentItem, item.duration.isNumeric else { return }
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 0 else { return }
        let clamped = min(max(seconds, 0), duration)
        reachedEnd = clamped >= duration - 0.05
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        switch phase {
        case .began:
            wasPlayingBeforeScrub = player.timeControlStatus != .paused
            isScrubbing = true
            if wasPlayingBeforeScrub { player.pause() }
            seekScrub(to: target, resumeWhenDone: false)
        case .changed:
            seekScrub(to: target, resumeWhenDone: false)
        case .ended:
            let shouldResume = wasPlayingBeforeScrub && clamped < duration - 0.05
            isScrubbing = false
            wasPlayingBeforeScrub = false
            seekScrub(to: target, resumeWhenDone: shouldResume)
        }
    }

    private func seekScrub(to target: CMTime, resumeWhenDone: Bool) {
        pendingScrubTarget = target
        guard !scrubSeekInFlight else {
            if resumeWhenDone { resumeAfterScrubSeek = true }
            return
        }
        resumeAfterScrubSeek = resumeWhenDone
        performNextScrubSeek()
    }

    private func performNextScrubSeek() {
        guard let target = pendingScrubTarget else {
            scrubSeekInFlight = false
            if resumeAfterScrubSeek {
                resumeAfterScrubSeek = false
                if !isScrubbing, !busy, player.currentItem != nil { player.play() }
            }
            return
        }
        pendingScrubTarget = nil
        scrubSeekInFlight = true
        let item = player.currentItem
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else {
                    self?.scrubSeekInFlight = false
                    self?.resumeAfterScrubSeek = false
                    self?.pendingScrubTarget = nil
                    return
                }
                self.performNextScrubSeek()
            }
        }
    }

    private func setPlaybackSpeed(_ rate: Float) {
        player.defaultRate = rate
        if player.timeControlStatus != .paused { player.rate = rate }
        refreshPlaybackSpeed()
    }

    private func refreshPlaybackState() {
        view.showPlaying(player.timeControlStatus != .paused)
    }

    private func refreshPlaybackSpeed() {
        view.playbackBar.showSpeed(player.defaultRate)
    }

    private func refreshTimeline(time: CMTime? = nil) {
        guard !isScrubbing, let item = player.currentItem else { return }
        let duration = item.duration.isNumeric ? item.duration.seconds : 0
        let elapsed = (time ?? player.currentTime()).seconds
        view.playbackBar.showTime(elapsed: elapsed, duration: duration)
    }

    @objc private func toggleFullScreen() {
        view.window.toggleFullScreen(nil)
    }

    // MARK: - Volume

    @objc private func volumeUp() { changeVolume(by: 0.1) }
    @objc private func volumeDown() { changeVolume(by: -0.1) }

    /// Steps in tenths, so a level set with the slider lands back on the steps.
    private func changeVolume(by step: Float) {
        player.isMuted = false
        player.volume = min(max(((player.volume + step) * 10).rounded() / 10, 0), 1)
        flashVolume()
    }

    /// Unmuting at zero volume brings the sound back at half volume.
    @objc private func toggleMute() {
        if player.isMuted || player.volume == 0 {
            player.isMuted = false
            if player.volume == 0 { player.volume = 0.5 }
        } else {
            player.isMuted = true
        }
        flashVolume()
    }

    private func setVolumeFromSlider(_ value: Float) {
        player.isMuted = false
        player.volume = value
    }

    private func refreshVolume() {
        view.showVolume(player.volume, muted: player.isMuted)
    }

    private func flashVolume() {
        refreshVolume()
        let silent = player.isMuted || player.volume == 0
        feedback(silent ? "Muted" : "Volume \(Int((player.volume * 100).rounded()))%",
                 symbol: PlayerWindow.volumeSymbol(player.volume, muted: player.isMuted))
    }

    // MARK: - Ratings

    private func readRating(_ url: URL) {
        ratingTask = Task { [weak self] in
            let rating = await Self.diskWork(.utility) { try MediaFiles.rating(for: url) }
            guard let self, !Task.isCancelled, self.current == url else { return }
            self.currentRating = try? rating.get()
            if let read = self.currentRating, self.ratings[url] != read {
                self.ratings[url] = read
                self.reloadRows([url])
            }
            self.refreshRatingControl()
        }
    }

    /// Returns the cached rating, or nil while it is read in the background with other visible rows.
    private func cachedRating(_ url: URL) -> Rating? {
        if let rating = ratings[url] { return rating }
        if pendingRatings.insert(url).inserted, ratingLoader == nil {
            let id = sessionID
            ratingLoader = Task { [weak self] in await self?.loadPendingRatings(session: id) }
        }
        return nil
    }

    private func loadPendingRatings(session: UUID) async {
        while !pendingRatings.isEmpty {
            let batch = Array(pendingRatings)
            let result = await Self.diskWork(.utility) {
                batch.map { (try? MediaFiles.rating(for: $0)) ?? .unrated }
            }
            guard !Task.isCancelled, sessionID == session else { return }
            var rows = IndexSet()
            for (url, rating) in zip(batch, (try? result.get()) ?? []) {
                guard ratings[url] == nil else { continue }
                ratings[url] = rating
                if rating != .unrated, let row = queue.index(of: url) { rows.insert(row) }
            }
            pendingRatings.subtract(batch)
            if !rows.isEmpty { view.table.reloadData(forRowIndexes: rows, columnIndexes: [0]) }
            view.browser.redraw(batch)
        }
        ratingLoader = nil
    }

    private func reloadRows(_ files: [URL?]) {
        let rows = IndexSet(files.compactMap { $0.flatMap(queue.index(of:)) })
        if !rows.isEmpty { view.table.reloadData(forRowIndexes: rows, columnIndexes: [0]) }
    }

    @objc private func setRating(_ item: NSMenuItem) {
        guard let raw = UInt8(exactly: item.tag), let rating = Rating(rawValue: raw) else { return }
        applyRating(rating)
    }

    /// Clicking the star that matches the current rating clears it.
    @objc private func rateFromToolbar(_ sender: NSLevelIndicator) {
        let value = UInt8(clamping: sender.integerValue)
        let same = value > 0 && currentRating?.rawValue == value
        applyRating(same ? .unrated : Rating(rawValue: value) ?? .unrated)
    }

    private func applyRating(_ rating: Rating) {
        guard !busy, NSApp.modalWindow == nil, let current else {
            refreshRatingControl()
            return
        }
        ratingTask?.cancel()
        let id = sessionID
        operationTask = Task { [weak self] in
            let result = await Self.diskWork(.userInitiated) { try MediaFiles.setRating(rating, for: current) }
            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil
            var advanceNext = false
            switch result {
            case .success:
                if self.current == current { self.currentRating = rating }
                self.ratings[current] = rating
                self.reloadRows([current])
                self.view.browser.redraw([current])
                if self.current != nil { self.view.flashRating(rating) }
                advanceNext = Preferences.advancesAfterRating && rating != .unrated && self.current == current
            case .failure(let error):
                self.message(Self.failureText(error, action: "Rating"), symbol: Symbol.warning)
            }
            self.handleDeferredEnd()
            self.refreshControls()
            if advanceNext, self.current == current { self.advance(step: 1) }
        }
        refreshControls()
    }

    // MARK: - Queue order and editing

    @objc private func toggleShuffle() {
        queue.setShuffle(!queue.shuffle, current: current)
        preloadNext()
        refreshControls()
        feedback(queue.shuffle ? "Shuffle on" : "Shuffle off", symbol: "shuffle")
    }

    @objc private func cycleRepeat() {
        changeRepeat(RepeatMode(rawValue: (repeatMode.rawValue + 1) % RepeatMode.allCases.count) ?? .off)
    }

    @objc private func setRepeat(_ item: NSMenuItem) {
        guard let mode = RepeatMode(rawValue: item.tag) else { return }
        changeRepeat(mode)
    }

    private func changeRepeat(_ mode: RepeatMode) {
        repeatMode = mode
        preloadNext()
        refreshControls()
        feedback(mode.title, symbol: mode == .one ? "repeat.1" : "repeat")
    }

    @objc private func removeSelected() {
        removeFromQueue(Set(view.table.selectedRowIndexes.compactMap { index in
            queue.files.indices.contains(index) ? queue.files[index] : nil
        }))
    }

    private func removeFromQueue(_ removed: Set<URL>) {
        guard !busy, !removed.isEmpty else { return }
        let wasCurrent = current.map { removed.contains($0) } ?? false
        let successor = wasCurrent ? nextOutside(removed) : nil
        excluded.formUnion(removed)
        view.table.removeRows(at: queue.remove(removed), withAnimation: .slideUp)
        if wasCurrent {
            playbackStarted = false
            show(successor)
        } else {
            selectCurrent()
            preloadNext()
        }
        refreshControls()
    }

    private func nextOutside(_ removed: Set<URL>) -> URL? {
        var candidate = current
        for _ in 0..<queue.files.count {
            guard let next = queue.next(after: candidate, wrap: repeatMode == .all) else { return nil }
            if !removed.contains(next) { return next }
            candidate = next
        }
        return nil
    }

    // MARK: - Moving and trashing

    /// Move to lists the subfolders of one folder in the library, the library folder unless chosen.
    @objc private func chooseMoveFolder() {
        guard !busy, libraryTask == nil, let root else { return }
        let id = sessionID
        guard let selected = chooseFolders(
            "Choose Move Folder", at: moveFolder ?? root,
            message: "Move to lists the folders inside the folder you choose."
        ).first else { return }
        defer { selected.stopAccessingSecurityScopedResource() }
        guard id == sessionID else { return }
        guard let folder = MediaFiles.canonical(selected, directory: true),
              folder.path == root.path || containsInLibrary(folder) else {
            message("Choose a folder inside the open library.", symbol: Symbol.warning)
            return
        }
        useMoveFolder(folder)
    }

    /// Lists this folder’s subfolders in Move to and saves the choice in the library.
    private func useMoveFolder(_ folder: URL) {
        guard !busy, let root, folder.path == root.path || containsInLibrary(folder) else { return }
        setMoveFolder(folder)
        feedback("Move to lists folders in “\(folder.lastPathComponent)”", symbol: "arrow.forward.folder")
        guard libraryWritable else { return }
        var updated = library
        updated.moveFolder = MediaFiles.relativePath(folder, inside: root)
        saveLibrary(updated, in: root, message: nil)
    }

    private func setMoveFolder(_ folder: URL) {
        guard folder != moveFolder else { return refreshMoveTargets() }
        moveFolder = folder
        moveTargets = []
        refreshMoveMenus()
        refreshMoveTargets()
    }

    private func refreshMoveTargets() {
        guard let folder = moveFolder else { return }
        let id = sessionID
        moveListTask?.cancel()
        moveListTask = Task { [weak self] in
            let result = await Self.diskWork(.userInitiated) {
                try MediaFiles.subfolders(of: folder)
            }
            guard let self, !Task.isCancelled, self.sessionID == id, self.moveFolder == folder else { return }
            self.moveListTask = nil
            let folders = Array(((try? result.get()) ?? []).prefix(Self.moveFolderLimit))
            if folders != self.moveTargets {
                self.moveTargets = folders
                self.refreshMoveMenus()
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === moveMenu || menu === view.moveMenu { refreshMoveTargets() }
    }

    @objc private func moveTo(_ item: NSMenuItem) {
        guard !busy, NSApp.modalWindow == nil, let source = current,
              moveTargets.indices.contains(item.tag) else { return }
        let directory = moveTargets[item.tag]
        performMove(source) { try MediaFiles.move(source, into: directory) }
    }

    @objc private func moveCurrentToTrash() {
        if let current { trash(current) }
    }

    private func trash(_ file: URL) {
        guard !busy, NSApp.modalWindow == nil else { return }
        performMove(file, trashed: true) { try MediaFiles.trash(file) }
    }

    @objc private func undoMove() {
        guard !busy, let batch = moves.last, !batch.isEmpty else { return }
        if batch.count == 1, let move = batch.first {
            performMove(move.to, undoing: move) {
                try MediaFiles.rename(move.to, to: move.from)
                return move.from
            }
        } else {
            undoBatchMove(batch)
        }
    }

    /// Moves or trashes a video, or undoes that. Only the playing video pauses while it moves.
    private func performMove(
        _ source: URL, undoing undone: Move? = nil, trashed: Bool = false,
        work: @escaping @Sendable () throws -> URL
    ) {
        let root = self.root
        let id = sessionID
        let originalLibrary = library
        let updateSaved = libraryWritable
        let pausing = undone == nil && source == current
        let restorePlayback = pausing && player.rate != 0
        if preloaded?.url == source { clearPreload() }
        if pausing { player.pause() }
        operationTask = Task { [weak self] in
            let outcome = await Self.diskWork(.userInitiated) {
                let target = try work()
                var saved = originalLibrary
                var saveFailed = false
                if !Task.isCancelled, updateSaved, let root,
                   let oldRelative = MediaFiles.relativePath(source, inside: root),
                   let newRelative = MediaFiles.relativePath(target, inside: root),
                   saved.relocate(oldRelative, to: newRelative) {
                    do { try saved.save(in: root) } catch { saveFailed = true }
                }
                return (target, saved, saveFailed)
            }
            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil
            switch outcome {
            case .success(let (target, saved, saveFailed)):
                self.library = saved
                self.finishMove(from: source, to: target, undoing: undone, trashed: trashed)
                if saveFailed {
                    self.message("Video moved. Saved playlists could not be updated on the drive.",
                                 symbol: Symbol.warning)
                }
            case .failure(let error):
                if restorePlayback { self.player.play() }
                if undone?.trashed == true, (error as? POSIXError)?.code != .EEXIST {
                    // The sandbox may not reach the Trash; Finder can put the video back.
                    self.moves.removeLast()
                    self.message("Use Put Back in the Finder Trash to restore the video.", symbol: Symbol.warning)
                } else {
                    let action = undone != nil ? "Undo" : trashed ? "Move to Trash" : "Move"
                    self.message(Self.failureText(error, action: action), symbol: Symbol.warning)
                }
                self.refreshMoveTargets()
                self.view.browser.invalidate([source.deletingLastPathComponent()])
            }
            self.handleDeferredEnd()
            self.refreshControls()
        }
        refreshControls()
    }

    private func finishMove(from source: URL, to target: URL, undoing undone: Move?, trashed: Bool) {
        if let rating = ratings.removeValue(forKey: source) { ratings[target] = rating }
        view.browser.invalidate([source.deletingLastPathComponent(), target.deletingLastPathComponent()])
        if let move = undone {
            moves.removeLast()
            excluded.remove(target)
            if !move.destinationWasExcluded { excluded.remove(source) }
            let belongs = scope.map { folder in
                scannedSubfolders ? MediaFiles.relativePath(target, inside: folder) != nil
                    : target.deletingLastPathComponent().path == folder.path
            } ?? false
            let wasCurrent = current == source
            let successor = wasCurrent ? nextOutside([source]) : current
            queue.remove([source])
            if let row = move.row, belongs || queueID == move.queueID {
                queue.restore(target, at: row, before: move.wasCurrent ? successor : nil)
            }
            view.table.reloadData()
            if move.wasCurrent, queue.contains(target) {
                show(target)
            } else if wasCurrent {
                show(successor)
            } else {
                selectCurrent()
                preloadNext()
            }
            message("Move undone", symbol: "arrow.uturn.backward")
        } else {
            let skipped: Set<URL> = [source, target]
            let wasCurrent = current == source
            let successor = wasCurrent ? nextOutside(skipped) : nil
            moves.append([Move(from: source, to: target, row: queue.index(of: source), queueID: queueID,
                               destinationWasExcluded: excluded.contains(target), wasCurrent: wasCurrent,
                               trashed: trashed)])
            excluded.formUnion(skipped)
            view.table.removeRows(at: queue.remove(skipped), withAnimation: .slideUp)
            if wasCurrent {
                playbackStarted = false
                show(successor)
                if successor == nil, scanTask != nil {
                    waitingForScan = true
                    refreshControls()
                }
            } else {
                selectCurrent()
                refreshCount()
                preloadNext()
            }
            if trashed {
                message("Moved to Trash", symbol: "trash")
            } else {
                let folder = target.deletingLastPathComponent().lastPathComponent
                message("Moved to \(folder)", symbol: "arrow.forward.folder")
            }
        }
    }

    // MARK: - Duplicate detection

    @objc private func findDuplicates() {
        startFindDuplicates(initialFolder: nil)
    }

    private func startFindDuplicates(initialFolder: URL?) {
        guard !busy, NSApp.modalWindow == nil else { return }
        var choices: [DeduplicatePrompt.ScopeChoice] = []
        if let initialFolder {
            choices.append(.init(
                title: "Folder “\(initialFolder.lastPathComponent)”",
                target: .folder(initialFolder, recursive: Preferences.subfolders)
            ))
        } else if let root {
            if let scope, scope.path != root.path {
                choices.append(.init(
                    title: "Current folder “\(scope.lastPathComponent)”",
                    target: .folder(scope, recursive: Preferences.subfolders)
                ))
                choices.append(.init(
                    title: "Entire library “\(root.lastPathComponent)”",
                    target: .folder(root, recursive: true)
                ))
            } else {
                choices.append(.init(
                    title: "Library “\(root.lastPathComponent)”",
                    target: .folder(root, recursive: Preferences.subfolders)
                ))
            }
        } else if queue.files.count >= 2 {
            let count = queue.files.count
            choices.append(.init(
                title: "Open queue (\(count) videos)",
                target: .files(queue.files, label: "Open queue")
            ))
        }
        guard !choices.isEmpty else { return }

        let session = sessionID
        guard let request = DeduplicatePrompt.run(
            choices: choices,
            initialRecursive: Preferences.subfolders,
            initialMode: Preferences.savedDedupMode
        ), sessionID == session else { return }

        Preferences.savedDedupMode = request.mode
        let scopeName = request.target.displayName
        let baseFolder = request.target.baseFolder ?? root

        let sheet = DeduplicateProgressSheet(scopeName: scopeName) { [weak self] in
            self?.dedupTask?.cancel()
        }
        dedupProgress = sheet
        view.window.beginSheet(sheet.window)

        dedupTask = Task { [weak self, weak sheet] in
            let reportProgress: @Sendable (DedupProgress) -> Void = { [weak sheet] progress in
                Task { @MainActor in
                    sheet?.update(progress)
                }
            }
            let worker = Task.detached(priority: .userInitiated) { () -> Result<DedupReport, Error> in
                do {
                    let report: DedupReport
                    switch request.target {
                    case .folder(let folder, let recursive):
                        report = try await VideoDeduplicator.findDuplicates(
                            in: folder, recursive: recursive, mode: request.mode, onProgress: reportProgress
                        )
                    case .files(let files, _):
                        report = try await VideoDeduplicator.findDuplicates(
                            files: files, mode: request.mode, onProgress: reportProgress
                        )
                    }
                    return .success(report)
                } catch {
                    return .failure(error)
                }
            }

            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, self.sessionID == session else { return }
            if let progress = self.dedupProgress {
                self.dedupProgress = nil
                progress.dismiss(from: self.view.window)
            }
            self.dedupTask = nil

            switch outcome {
            case .failure(is CancellationError):
                self.refreshControls()
                self.message("Duplicate scan cancelled")
            case .failure:
                self.refreshControls()
                self.message("Duplicate scan could not be completed.", symbol: Symbol.warning)
            case .success(let report):
                if report.groups.isEmpty {
                    self.refreshControls()
                    let alert = NSAlert()
                    alert.messageText = "No Duplicate Videos Found"
                    var info = "Scanned \(report.scannedFiles) video\(report.scannedFiles == 1 ? "" : "s") in “\(scopeName)”."
                    if report.unreadableFiles > 0 {
                        info += " \(report.unreadableFiles) unreadable file\(report.unreadableFiles == 1 ? "" : "s") could not be inspected."
                    }
                    alert.informativeText = info
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                } else {
                    self.player.pause()
                    let review = DeduplicateReviewWindow(report: report, baseFolder: baseFolder) { [weak self] urls in
                        guard let self else { return }
                        self.dedupReview = nil
                        self.refreshControls()
                        if !urls.isEmpty {
                            self.trashDuplicates(urls)
                        }
                    }
                    self.dedupReview = review
                    self.refreshControls()
                    review.show()
                }
            }
        }
        refreshControls()
    }

    private func trashDuplicates(_ files: [URL]) {
        guard !busy, !files.isEmpty else { return }
        let id = sessionID
        let targetSet = Set(files)
        let pausing = current.map { targetSet.contains($0) } ?? false
        let restorePlayback = pausing && player.rate != 0
        if let preloaded, targetSet.contains(preloaded.url) { clearPreload() }
        if pausing { player.pause() }

        let snapshotByURL = Dictionary(uniqueKeysWithValues: files.map { url in
            (url, (row: queue.index(of: url), wasCurrent: url == current))
        })

        operationTask = Task { [weak self] in
            let outcome = await Self.diskWork(.userInitiated) { () -> (moved: [(URL, URL)], failed: Int) in
                var moved: [(URL, URL)] = []
                var failed = 0
                for file in files {
                    if Task.isCancelled { break }
                    do {
                        let trashedURL = try MediaFiles.trash(file)
                        moved.append((file, trashedURL))
                    } catch {
                        failed += 1
                    }
                }
                return (moved, failed)
            }

            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil

            let result = (try? outcome.get()) ?? (moved: [], failed: files.count)
            guard !result.moved.isEmpty else {
                if restorePlayback { self.player.play() }
                self.message("Could not move the selected duplicates to Trash.", symbol: Symbol.warning)
                self.handleDeferredEnd()
                self.refreshControls()
                return
            }

            var batch: [Move] = []
            var removedSet = Set<URL>()
            var invalidatedFolders = Set<URL>()
            var currentWasRemoved = false

            for (source, target) in result.moved {
                if let rating = self.ratings.removeValue(forKey: source) {
                    self.ratings[target] = rating
                }
                let snap = snapshotByURL[source]
                if snap?.wasCurrent == true { currentWasRemoved = true }
                batch.append(Move(
                    from: source,
                    to: target,
                    row: snap?.row,
                    queueID: self.queueID,
                    destinationWasExcluded: self.excluded.contains(target),
                    wasCurrent: snap?.wasCurrent ?? false,
                    trashed: true
                ))
                removedSet.insert(source)
                removedSet.insert(target)
                invalidatedFolders.insert(source.deletingLastPathComponent())
            }

            let successor = currentWasRemoved ? self.nextOutside(removedSet) : nil
            self.moves.append(batch)
            self.excluded.formUnion(removedSet)
            self.view.table.removeRows(at: self.queue.remove(removedSet), withAnimation: .slideUp)
            self.view.browser.invalidate(Array(invalidatedFolders))

            if currentWasRemoved {
                self.playbackStarted = false
                self.show(successor)
                if successor == nil, self.scanTask != nil {
                    self.waitingForScan = true
                }
            } else {
                self.selectCurrent()
                self.refreshCount()
                self.preloadNext()
            }

            let count = result.moved.count
            if result.failed > 0 {
                self.message(
                    "Moved \(count) duplicate\(count == 1 ? "" : "s") to Trash (\(result.failed) failed).",
                    symbol: Symbol.warning
                )
            } else {
                self.message("Moved \(count) duplicate\(count == 1 ? "" : "s") to Trash", symbol: "trash")
            }
            self.handleDeferredEnd()
            self.refreshControls()
        }
        refreshControls()
    }

    private func undoBatchMove(_ batch: [Move]) {
        let id = sessionID
        operationTask = Task { [weak self] in
            let outcome = await Self.diskWork(.userInitiated) { () -> (restored: [Move], failed: Int, hitEEXIST: Bool) in
                var restored: [Move] = []
                var failed = 0
                var hitEEXIST = false
                for move in batch.reversed() {
                    if Task.isCancelled { break }
                    do {
                        try MediaFiles.rename(move.to, to: move.from)
                        restored.append(move)
                    } catch {
                        failed += 1
                        if (error as? POSIXError)?.code == .EEXIST { hitEEXIST = true }
                    }
                }
                return (restored, failed, hitEEXIST)
            }

            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil
            let result = (try? outcome.get()) ?? (restored: [], failed: batch.count, hitEEXIST: false)

            if result.restored.isEmpty {
                if batch.allSatisfy(\.trashed), !result.hitEEXIST {
                    self.moves.removeLast()
                    self.message("Use Put Back in the Finder Trash to restore the videos.", symbol: Symbol.warning)
                } else {
                    self.message("Undo could not be completed.", symbol: Symbol.warning)
                }
                self.handleDeferredEnd()
                self.refreshControls()
                return
            }

            self.moves.removeLast()
            var invalidatedFolders = Set<URL>()
            var restoredCurrent: URL?
            for move in result.restored.sorted(by: { ($0.row ?? Int.max) < ($1.row ?? Int.max) }) {
                if let rating = self.ratings.removeValue(forKey: move.to) {
                    self.ratings[move.from] = rating
                }
                self.excluded.remove(move.from)
                if !move.destinationWasExcluded { self.excluded.remove(move.to) }
                invalidatedFolders.insert(move.from.deletingLastPathComponent())

                let belongs = self.scope.map { folder in
                    self.scannedSubfolders ? MediaFiles.relativePath(move.from, inside: folder) != nil
                        : move.from.deletingLastPathComponent().path == folder.path
                } ?? false
                if let row = move.row, belongs || self.queueID == move.queueID {
                    self.queue.restore(move.from, at: row, before: move.wasCurrent ? self.current : nil)
                }
                if move.wasCurrent { restoredCurrent = move.from }
            }

            self.view.browser.invalidate(Array(invalidatedFolders))
            self.view.table.reloadData()
            if let restoredCurrent, self.queue.contains(restoredCurrent) {
                self.show(restoredCurrent)
            } else {
                self.selectCurrent()
                self.preloadNext()
            }

            let count = result.restored.count
            if result.failed > 0 {
                self.message(
                    "Restored \(count) video\(count == 1 ? "" : "s") (\(result.failed) could not be restored).",
                    symbol: Symbol.warning
                )
            } else {
                self.message("Restored \(count) video\(count == 1 ? "" : "s")", symbol: "arrow.uturn.backward")
            }
            self.handleDeferredEnd()
            self.refreshControls()
        }
        refreshControls()
    }

    // MARK: - Library file and playlists

    private func loadLibrary(_ root: URL) {
        let id = sessionID
        libraryTask = Task { [weak self] in
            let result = await Self.diskWork(.utility) { try LibraryFile.load(from: root) }
            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.libraryTask = nil
            switch result {
            case .success(let file):
                self.library = file
                self.libraryWritable = true
                let saved = file.moveFolder.flatMap { relative -> URL? in
                    guard let url = MediaFiles.resolve(relative, inside: root),
                          let folder = MediaFiles.canonical(url, directory: true), folder.path == url.path,
                          self.containsInLibrary(folder),
                          (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                        return nil
                    }
                    return folder
                }
                self.setMoveFolder(saved ?? root)
                self.refreshPlaylistsMenu()
            case .failure:
                self.message("Saved library settings could not be read.", symbol: Symbol.warning)
            }
            self.refreshControls()
        }
    }

    @objc private func savePlaylist() {
        guard !busy, scanTask == nil, libraryWritable, let root, !queue.files.isEmpty else { return }
        let id = sessionID
        let alert = NSAlert()
        alert.messageText = "Save Playlist on This Drive"
        alert.informativeText = "Flickli saves the queue in the open library folder."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        name.placeholderString = "Name"
        alert.accessoryView = name
        alert.window.initialFirstResponder = name
        guard alert.runModal() == .alertFirstButtonReturn, sessionID == id else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let paths = queue.files.compactMap { MediaFiles.relativePath($0, inside: root) }
        var updated = library
        if let index = updated.playlists.firstIndex(where: { $0.name == title }) {
            let replacement = NSAlert()
            replacement.messageText = "Replace “\(title)”?"
            replacement.informativeText = "A playlist with this name is already saved on the drive."
            replacement.addButton(withTitle: "Replace")
            replacement.addButton(withTitle: "Cancel")
            guard replacement.runModal() == .alertFirstButtonReturn, sessionID == id else { return }
            updated.playlists[index].files = paths
        } else {
            updated.playlists.append(.init(name: title, files: paths))
        }
        saveLibrary(updated, in: root, message: "Playlist saved on the drive.")
    }

    private func saveLibrary(_ updated: LibraryFile, in root: URL, message: String?) {
        let id = sessionID
        operationTask = Task { [weak self] in
            let result = await Self.diskWork(.userInitiated) { try updated.save(in: root) }
            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil
            switch result {
            case .success:
                self.library = updated
                self.refreshPlaylistsMenu()
                if let message { self.message(message, symbol: "checkmark.circle.fill") }
            case .failure:
                self.message("Could not save to the open library folder.", symbol: Symbol.warning)
            }
            self.handleDeferredEnd()
            self.refreshControls()
        }
        refreshControls()
    }

    @objc private func loadPlaylist(_ item: NSMenuItem) {
        guard !busy, let root, library.playlists.indices.contains(item.tag) else { return }
        let paths = library.playlists[item.tag].files
        let shuffle = queue.shuffle
        resetQueue()
        queue.setShuffle(shuffle, current: nil)
        message("Loading playlist…")
        let id = queueID
        scanTask = Task { [weak self] in
            let result = await Self.diskWork(.utility) {
                let volume = MediaFiles.volume(of: root)
                return paths.compactMap { relative -> URL? in
                    guard !Task.isCancelled, let url = MediaFiles.resolve(relative, inside: root),
                          MediaFiles.canonical(url)?.path == url.path,
                          MediaFiles.isRegularVideo(url),
                          let volume, MediaFiles.volume(of: url) == volume else { return nil }
                    return url
                }
            }
            guard let self, !Task.isCancelled, self.queueID == id else { return }
            let files = (try? result.get()) ?? []
            self.scanTask = nil
            self.message(files.isEmpty ? "The playlist has no available videos." : "")
            self.append(files)
            self.refreshControls()
        }
        refreshControls()
    }

    @objc private func closeLibrary() {
        guard !busy else { return }
        clearSession()
    }

    // MARK: - Window, sidebar, and settings

    @objc private func revealInFinder() {
        guard let current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([current])
    }

    // MARK: - Context menus

    /// The queue’s menu acts on the clicked row, or on the selection when the click is inside it.
    /// The video’s menu acts on the playing video.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === queueMenu || menu === view.videoMenu else { return }
        menu.removeAllItems()
        let files: [URL]
        if menu === queueMenu {
            let table = view.table, clicked = table.clickedRow
            let rows = clicked < 0 || table.selectedRowIndexes.contains(clicked)
                ? table.selectedRowIndexes : IndexSet(integer: clicked)
            files = rows.compactMap { queue.files.indices.contains($0) ? queue.files[$0] : nil }
        } else {
            files = current.map { [$0] } ?? []
        }
        guard !files.isEmpty else { return }
        func add(_ title: String, _ action: Selector) {
            let item = menuItem(title, action)
            item.representedObject = files
            menu.addItem(item)
        }
        if menu === queueMenu, files.count == 1 { add("Play", #selector(playClicked(_:))) }
        add("Show in Finder", #selector(revealClicked(_:)))
        menu.addItem(.separator())
        if menu === queueMenu { add("Remove from Queue", #selector(removeClicked(_:))) }
        if files.count == 1 { add("Move to Trash", #selector(trashClicked(_:))) }
    }

    private func clickedFiles(_ item: NSMenuItem) -> [URL] { item.representedObject as? [URL] ?? [] }

    @objc private func playClicked(_ item: NSMenuItem) {
        guard !busy, let file = clickedFiles(item).first, queue.contains(file) else { return }
        message("")
        jump(to: file)
    }

    @objc private func revealClicked(_ item: NSMenuItem) {
        NSWorkspace.shared.activateFileViewerSelecting(clickedFiles(item))
    }

    @objc private func removeClicked(_ item: NSMenuItem) {
        removeFromQueue(Set(clickedFiles(item)))
    }

    @objc private func trashClicked(_ item: NSMenuItem) {
        if let file = clickedFiles(item).first { trash(file) }
    }

    @objc private func toggleSidebar() { view.toggleSidebar(nil) }
    @objc private func showQueuePanel() { view.showPanel(.queue) }
    @objc private func showLibraryPanel() { view.showPanel(.library) }

    @objc private func showSettings() {
        let window = settings ?? SettingsWindow()
        window.delegate = self
        settings = window
        window.show()
    }

    // MARK: - Queue list

    func numberOfRows(in tableView: NSTableView) -> Int { queue.files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard queue.files.indices.contains(row) else { return nil }
        let file = queue.files[row]
        let cell = tableView.makeView(withIdentifier: QueueCell.identifier, owner: nil) as? QueueCell ?? QueueCell()
        let tip = root.flatMap { MediaFiles.relativePath(file, inside: $0) } ?? file.lastPathComponent
        cell.configure(file, playing: file == current, rating: cachedRating(file), tip: tip)
        return cell
    }

    // MARK: - Status and controls

    private func refreshCount() {
        let total = queue.files.count
        let more = scanTask == nil ? "" : "…"
        if let current, let place = queue.playPosition(of: current) {
            view.setQueueCount("\(place) of \(total)\(more)")
        } else if total > 0 || scanTask != nil {
            view.setQueueCount("\(total)\(more) video\(total == 1 && more.isEmpty ? "" : "s")")
        } else {
            view.setQueueCount("")
        }
    }

    private func refreshControls() {
        refreshCount()
        for control in [view.openFolderButton, view.openVideosButton, view.playQueueButton] {
            control.isEnabled = !busy
        }
        view.openItem.isEnabled = !busy
        let hasVideo = current != nil && !busy
        view.playbackBar.previousButton.isEnabled = canGoPrevious
        view.playbackBar.skipBackButton.isEnabled = hasVideo
        view.playbackBar.playPauseButton.isEnabled = hasVideo
        view.playbackBar.skipForwardButton.isEnabled = hasVideo
        view.playbackBar.nextButton.isEnabled = canGoNext
        view.playbackBar.showSkipInterval(Int(Preferences.skip))
        view.moveItem.isEnabled = root != nil && !busy
        view.showShuffle(queue.shuffle)
        view.showRepeat(repeatMode)
        let searching = scanTask != nil && (queue.files.isEmpty || waitingForScan)
        view.setIdle(searching ? .scanning : queue.files.isEmpty ? .start : .ended)
        refreshRatingControl()
        if settings?.window.isVisible == true { settings?.refresh() }
    }

    private func refreshRatingControl() {
        let value = currentRating.map { Int($0.rawValue) } ?? 0
        if view.rating.integerValue != value { view.rating.integerValue = value }
        view.rating.isEnabled = current != nil && !busy
        view.rating.toolTip = current == nil ? "Rating" : (currentRating ?? .unrated).spokenName
    }

    /// Shows a status over the video while one plays, otherwise in the empty player.
    private func message(_ text: String, symbol: String? = nil) {
        if current == nil || text.isEmpty {
            view.emptyMessage = text
        } else {
            view.flash(text, symbol: symbol)
        }
    }

    /// Confirms a setting change over the video. Without a video the controls already show it.
    private func feedback(_ text: String, symbol: String) {
        if current != nil { view.flash(text, symbol: symbol) }
    }

    // MARK: - Menus

    private func setupMenus() {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        func standard(_ title: String, _ action: Selector, key: String = "",
                      modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }

        let app = submenu("Flickli")
        app.addItem(standard("About Flickli", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        app.addItem(.separator())
        app.addItem(menuItem("Settings…", #selector(showSettings), key: ","))
        app.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        app.addItem(services)
        app.addItem(.separator())
        app.addItem(standard("Hide Flickli", #selector(NSApplication.hide(_:)), key: "h"))
        app.addItem(standard("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), key: "h",
                             modifiers: [.command, .option]))
        app.addItem(standard("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        app.addItem(.separator())
        app.addItem(standard("Quit Flickli", #selector(NSApplication.terminate(_:)), key: "q"))

        let file = submenu("File")
        file.addItem(menuItem("Open Videos…", #selector(openFiles), shortcut: .openVideos))
        file.addItem(menuItem("Open Folder…", #selector(openFolder), shortcut: .openFolder))
        file.addItem(menuItem("Queue Folder…", #selector(queueFolder), shortcut: .queueFolder))
        file.addItem(.separator())
        file.addItem(menuItem("Find Duplicates…", #selector(findDuplicates), shortcut: .findDuplicates))
        file.addItem(.separator())
        file.addItem(menuItem("Show in Finder", #selector(revealInFinder), shortcut: .revealInFinder))
        file.addItem(menuItem("Move to Trash", #selector(moveCurrentToTrash), shortcut: .moveToTrash))
        file.addItem(.separator())
        file.addItem(menuItem("Save Playlist on Drive…", #selector(savePlaylist), shortcut: .savePlaylist))
        let saved = NSMenuItem(title: "Saved Playlists", action: nil, keyEquivalent: "")
        saved.submenu = playlistsMenu
        file.addItem(saved)
        file.addItem(.separator())
        file.addItem(menuItem("Clear Session", #selector(closeLibrary)))
        file.addItem(standard("Close Window", #selector(NSWindow.performClose(_:)), key: "w"))

        let edit = submenu("Edit")
        edit.addItem(menuItem("Undo Move", #selector(undoMove), shortcut: .undoMove))
        edit.addItem(.separator())
        edit.addItem(standard("Cut", #selector(NSText.cut(_:)), key: "x"))
        edit.addItem(standard("Copy", #selector(NSText.copy(_:)), key: "c"))
        edit.addItem(standard("Paste", #selector(NSText.paste(_:)), key: "v"))
        edit.addItem(standard("Select All", #selector(NSResponder.selectAll(_:)), key: "a"))
        edit.addItem(.separator())
        edit.addItem(menuItem("Remove from Queue", #selector(removeSelected), shortcut: .removeFromQueue))

        let openMenu = view.openMenu
        openMenu.addItem(menuItem("Open Folder…", #selector(openFolder), shortcut: .openFolder))
        openMenu.addItem(menuItem("Open Videos…", #selector(openFiles), shortcut: .openVideos))
        openMenu.addItem(.separator())
        openMenu.addItem(menuItem("Queue Folder…", #selector(queueFolder), shortcut: .queueFolder))

        let viewMenu = submenu("View")
        viewMenu.addItem(menuItem("Queue", #selector(showQueuePanel), shortcut: .showQueue))
        viewMenu.addItem(menuItem("Library", #selector(showLibraryPanel), shortcut: .showLibrary))
        viewMenu.addItem(.separator())
        viewMenu.addItem(menuItem("Hide Sidebar", #selector(toggleSidebar), shortcut: .toggleSidebar))
        viewMenu.addItem(.separator())
        // AppKit adds its own full screen item next to any other, so match its fn-F shortcut
        // and keep Control-Command-F as a hidden alternate.
        for (modifiers, hidden) in [(NSEvent.ModifierFlags.function, false), ([.control, .command], true)] {
            let item = standard("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), key: "f",
                                modifiers: modifiers)
            item.isHidden = hidden
            item.allowsKeyEquivalentWhenHidden = true
            viewMenu.addItem(item)
        }

        let playback = submenu("Playback")
        playback.addItem(menuItem("Play", #selector(togglePlayback), shortcut: .playPause))
        playback.addItem(menuItem("Skip Back", #selector(skipBackward), shortcut: .skipBack))
        playback.addItem(menuItem("Skip Forward", #selector(skipForward), shortcut: .skipForward))
        playback.addItem(.separator())
        playback.addItem(menuItem("Volume Up", #selector(volumeUp), shortcut: .volumeUp))
        playback.addItem(menuItem("Volume Down", #selector(volumeDown), shortcut: .volumeDown))
        playback.addItem(menuItem("Mute", #selector(toggleMute), shortcut: .mute))
        playback.addItem(.separator())
        playback.addItem(menuItem("Previous Video", #selector(previous), shortcut: .previousVideo))
        playback.addItem(menuItem("Next Video", #selector(next), shortcut: .nextVideo))
        playback.addItem(menuItem("Replay Video", #selector(replay), shortcut: .replay))
        playback.addItem(menuItem("Play Selected Item", #selector(playSelected), shortcut: .playSelected))
        playback.addItem(.separator())
        playback.addItem(menuItem("Shuffle", #selector(toggleShuffle), shortcut: .shuffle))
        for mode in RepeatMode.allCases {
            playback.addItem(menuItem(mode.title, #selector(setRepeat(_:)), tag: mode.rawValue))
        }

        let rating = submenu("Rating")
        for score in Rating.allCases {
            let tag = Int(score.rawValue)
            let item = menuItem(score.menuTitle, #selector(setRating(_:)), shortcut: .rate(score), tag: tag)
            item.setAccessibilityLabel(score.spokenName)
            rating.addItem(item)
            let overflow = menuItem(score.menuTitle, #selector(setRating(_:)), tag: tag)
            overflow.setAccessibilityLabel(score.spokenName)
            view.ratingMenu.addItem(overflow)
        }
        let move = NSMenuItem()
        move.submenu = moveMenu
        main.addItem(move)

        let window = submenu("Window")
        window.addItem(standard("Minimize", #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        window.addItem(standard("Zoom", #selector(NSWindow.performZoom(_:))))
        window.addItem(.separator())
        window.addItem(standard("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        NSApp.windowsMenu = window

        NSApp.helpMenu = submenu("Help")
        NSApp.mainMenu = main
    }

    private func menuItem(
        _ title: String, _ action: Selector?, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
        tag: Int = 0
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = action == nil ? nil : self
        item.keyEquivalentModifierMask = modifiers
        item.tag = tag
        return item
    }

    private func menuItem(_ title: String, _ action: Selector, shortcut: ShortcutAction, tag: Int = 0) -> NSMenuItem {
        let item = menuItem(title, action, tag: tag)
        Shortcuts.apply(shortcut, to: item)
        return item
    }

    private func refreshMoveMenus() {
        for menu in [moveMenu, view.moveMenu] {
            menu.removeAllItems()
            if let moveFolder {
                menu.addItem(.sectionHeader(title: moveFolder.lastPathComponent))
                if moveTargets.isEmpty { menu.addItem(menuItem("No Folders", nil)) }
                for (index, folder) in moveTargets.enumerated() {
                    let item = menuItem(folder.lastPathComponent, #selector(moveTo(_:)), tag: index)
                    if let action = ShortcutAction.move(index) { Shortcuts.apply(action, to: item) }
                    item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                    menu.addItem(item)
                }
                menu.addItem(.separator())
            }
            menu.addItem(menuItem("Choose Move Folder…", #selector(chooseMoveFolder)))
        }
        view.moveItem.toolTip = moveFolder.map { "Move to a folder in “\($0.lastPathComponent)”" } ?? "Move to"
    }

    private func refreshPlaylistsMenu() {
        playlistsMenu.removeAllItems()
        for (index, playlist) in library.playlists.enumerated() {
            playlistsMenu.addItem(menuItem(playlist.name, #selector(loadPlaylist(_:)), tag: index))
        }
        if library.playlists.isEmpty {
            playlistsMenu.addItem(menuItem("No Saved Playlists", nil))
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleShuffle):
            item.state = queue.shuffle ? .on : .off
        case #selector(setRepeat(_:)):
            item.state = repeatMode.rawValue == item.tag ? .on : .off
        case #selector(setRating(_:)):
            item.state = currentRating.map { Int($0.rawValue) == item.tag } == true ? .on : .off
            return current != nil && !busy
        case #selector(moveTo(_:)):
            let here = moveTargets.indices.contains(item.tag)
                && current?.deletingLastPathComponent().path == moveTargets[item.tag].path
            item.state = here ? .on : .off
            return current != nil && !busy && !here
        case #selector(togglePlayback):
            item.title = player.timeControlStatus == .paused ? "Play" : "Pause"
            return current != nil && !busy
        case #selector(skipBackward), #selector(skipForward):
            let direction = item.action == #selector(skipBackward) ? "Back" : "Forward"
            item.title = "Skip \(direction) \(Int(Preferences.skip)) Seconds"
            return current != nil && !busy
        case #selector(previous):
            return canGoPrevious
        case #selector(replay):
            return current != nil && !busy
        case #selector(revealInFinder):
            return current != nil
        case #selector(volumeUp), #selector(volumeDown):
            return true
        case #selector(toggleMute):
            item.state = player.isMuted ? .on : .off
            return true
        case #selector(revealClicked(_:)):
            return true
        case #selector(moveCurrentToTrash):
            return current != nil && !busy
        case #selector(toggleSidebar):
            item.title = view.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar"
            return true
        case #selector(showQueuePanel), #selector(showLibraryPanel):
            let mode: PanelMode = item.action == #selector(showQueuePanel) ? .queue : .library
            item.state = view.isSidebarVisible && view.panelMode == mode ? .on : .off
            return true
        case #selector(showSettings):
            return true
        case #selector(next):
            return canGoNext
        case #selector(queueFolder):
            return root != nil && !busy
        case #selector(findDuplicates):
            return !busy && (root != nil || queue.files.count >= 2)
        case #selector(chooseMoveFolder):
            return root != nil && libraryTask == nil && !busy
        case #selector(savePlaylist):
            return libraryWritable && !queue.files.isEmpty && scanTask == nil && !busy
        case #selector(undoMove):
            return !moves.isEmpty && !busy
        case #selector(playSelected):
            let selected = libraryShowing ? view.browser.outline.selectedRow : view.table.selectedRow
            return selected >= 0 && !busy
        case #selector(removeSelected):
            return !libraryShowing && view.table.selectedRow >= 0 && !busy
        case #selector(closeLibrary):
            return !grants.isEmpty && !busy
        default: break
        }
        return !busy
    }

    // MARK: - Helpers

    private nonisolated static func diskWork<Value: Sendable>(
        _ priority: TaskPriority, _ work: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, Error> {
        let worker = Task.detached(priority: priority) {
            Result {
                try Task.checkCancellation()
                return try work()
            }
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func failureText(_ error: Error, action: String) -> String {
        if (error as? FileIssue) == .alreadyInDestination { return "Video is already in that folder." }
        switch (error as? POSIXError)?.code {
        case .EXDEV: return "Choose a destination on the same drive."
        case .EEXIST: return "A file already exists at the original location."
        case .EROFS, .ENOTSUP: return "\(action) is unavailable on this drive."
        case .EPERM, .EACCES: return "\(action) needs write access to the selected folder or video."
        case .ENOENT: return "The selected file or folder is no longer available."
        default: return "\(action) could not be completed."
        }
    }

    private func connect(_ control: NSControl, _ action: Selector) {
        control.target = self
        control.action = action
    }

    private func connect(_ item: NSToolbarItem, _ action: Selector) {
        item.target = self
        item.action = action
    }
}

extension FlickliController: SettingsDelegate {
    var libraryName: String? { root?.lastPathComponent }
    var canChangeLibraryData: Bool { root != nil && libraryTask == nil && !busy }

    func shortcutsDidChange() {
        if let menu = NSApp.mainMenu { Shortcuts.refresh(menu) }
        Shortcuts.refresh(view.openMenu)
        refreshMoveMenus()
        view.refreshShortcutTooltips()
    }

    func preferencesDidChange() {
        view.playbackBar.showSkipInterval(Int(Preferences.skip))
        if let scope, root != nil, !busy, scannedSubfolders != Preferences.subfolders { startScan(scope) }
    }

    func removeLibraryFile() {
        guard canChangeLibraryData, let root else { return }
        let id = sessionID
        settings?.showStatus("Removing…", working: true)
        operationTask = Task { [weak self] in
            let result = await Self.diskWork(.userInitiated) { try LibraryFile.delete(in: root) }
            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil
            switch result {
            case .success:
                self.library = LibraryFile()
                self.libraryWritable = true
                self.refreshPlaylistsMenu()
                self.setMoveFolder(root)
                self.reportData("Removed saved playlists and the move folder.")
            case .failure(let error):
                self.reportData(Self.failureText(error, action: "Removing library data"), failed: true)
            }
            self.handleDeferredEnd()
            self.refreshControls()
        }
        refreshControls()
    }

    func clearRatings() {
        guard canChangeLibraryData, let root else { return }
        let id = sessionID
        let stream = MediaFiles.scan(root, recursive: true)
        settings?.showStatus("Clearing ratings…", working: true)
        operationTask = Task { [weak self] in
            var cleared = 0
            var failed = 0
            for await batch in stream {
                let files = batch.files
                let counts = await Self.diskWork(.userInitiated) {
                    files.reduce(into: (cleared: 0, failed: 0)) { counts, file in
                        do {
                            if try MediaFiles.clearRating(for: file) { counts.cleared += 1 }
                        } catch {
                            counts.failed += 1
                        }
                    }
                }
                guard let self, !Task.isCancelled, self.sessionID == id else { return }
                if case .success(let batchCounts) = counts {
                    cleared += batchCounts.cleared
                    failed += batchCounts.failed
                }
                self.settings?.showStatus("Clearing ratings… \(cleared)", working: true)
            }
            guard let self, !Task.isCancelled, self.sessionID == id else { return }
            self.operationTask = nil
            self.ratingLoader?.cancel()
            self.ratingLoader = nil
            self.pendingRatings.removeAll()
            self.ratings.removeAll()
            if self.current != nil { self.currentRating = .unrated }
            self.view.table.reloadData()
            self.view.browser.refreshLoaded()
            self.selectCurrent()
            var text = cleared == 1 ? "Cleared 1 rating." : "Cleared \(cleared) ratings."
            if failed > 0 { text += " \(failed) video\(failed == 1 ? "" : "s") could not be changed." }
            self.reportData(text, failed: failed > 0)
            self.handleDeferredEnd()
            self.refreshControls()
        }
        refreshControls()
    }

    func resetSettings() {
        UserDefaults.standard.removePersistentDomain(
            forName: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        )
        player.volume = 1
        player.isMuted = false
        player.defaultRate = 1
        view.resetLayout()
        preferencesDidChange()
        shortcutsDidChange()
        settings?.refresh()
        reportData("Settings were reset.")
    }

    /// Reports the result of a data action in Settings and over the video.
    private func reportData(_ text: String, failed: Bool = false) {
        settings?.showStatus(text)
        message(text, symbol: failed ? Symbol.warning : "checkmark.circle.fill")
    }
}

extension FlickliController: LibraryBrowserDelegate {
    func browserRating(for file: URL) -> Rating? { cachedRating(file) }
    func browserIsPlaying(_ file: URL) -> Bool { file == current }

    /// Plays a queued video in place. Otherwise queues its folder and starts with it.
    func browserPlay(_ file: URL) {
        guard !busy else { return }
        if queue.contains(file) {
            message("")
            jump(to: file)
        } else {
            startScan(file.deletingLastPathComponent(), startingAt: file)
        }
    }

    func browserPlayFolder(_ folder: URL) {
        guard !busy, root != nil else { return }
        startScan(folder)
    }

    func browserAddToQueue(_ file: URL) {
        guard !busy else { return }
        _ = addFromLibrary([file])
    }

    func browserUseAsMoveFolder(_ folder: URL) { useMoveFolder(folder) }
    func browserFindDuplicates(_ folder: URL) { startFindDuplicates(initialFolder: folder) }
    func browserTrash(_ file: URL) { trash(file) }
}
