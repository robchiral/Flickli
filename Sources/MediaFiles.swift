import Darwin
import Foundation
import Synchronization

enum Rating: UInt8, CaseIterable, Sendable {
    case unrated = 0
    case one, two, three, four, five

    static let maximum = 5

    var stars: String { String(repeating: "★", count: Int(rawValue)) }
    var menuTitle: String { self == .unrated ? "None" : stars }
    var spokenName: String {
        switch self {
        case .unrated: "No rating"
        case .one: "1 star"
        default: "\(rawValue) stars"
        }
    }
}

enum MediaFiles {
    static let extensions: Set<String> = ["mp4", "mov", "m4v"]
    private static let ratingAttribute = "com.flickli.rating"
    private static let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]

    struct Batch: Sendable {
        let files: [URL]
        var skippedUnreadableItems = false
    }

    private struct ScanBuffer: Sendable {
        var files: [URL] = []
        var first = true
        var lastYield = ContinuousClock.now
    }

    static func scan(_ folder: URL, recursive: Bool) -> AsyncStream<Batch> {
        AsyncStream { stream in
            let worker = Task.detached(priority: .utility) {
                defer { stream.finish() }
                let buffer = Mutex(ScanBuffer())
                let unreadable = await FolderReader().walk(folder, recursive: recursive) { files in
                    guard !Task.isCancelled else { return }
                    buffer.withLock { state in
                        state.files.append(contentsOf: files)
                        let now = ContinuousClock.now
                        let full = state.files.count >= (state.first ? 32 : 1024)
                        if full || now - state.lastYield >= .milliseconds(100) {
                            stream.yield(Batch(files: state.files))
                            state.files.removeAll(keepingCapacity: true)
                            state.first = false
                            state.lastYield = now
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                let tail = buffer.withLock { $0.files }
                if !tail.isEmpty || unreadable {
                    stream.yield(Batch(files: tail, skippedUnreadableItems: unreadable))
                }
            }
            stream.onTermination = { _ in worker.cancel() }
        }
    }

    static func isVideo(_ url: URL) -> Bool {
        url.isFileURL && isVideoFilename(url.lastPathComponent)
    }

    static func isVideoFilename(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return extensions.contains(name[name.index(after: dot)...].lowercased())
    }

    static func isRegularVideo(_ url: URL) -> Bool {
        guard isVideo(url), let values = try? url.resourceValues(forKeys: fileKeys) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    static func rating(for url: URL) throws -> Rating {
        var byte: UInt8 = 0
        let count = getxattr(url.path, ratingAttribute, &byte, 1, 0, XATTR_NOFOLLOW_ANY)
        if count == 1, let rating = Rating(rawValue: byte) { return rating }
        if count == 0 { return .unrated }
        if count < 0, errno == ENOATTR { return .unrated }
        if count < 0 { throw posixError() }
        return .unrated
    }

    static func setRating(_ rating: Rating, for url: URL) throws {
        var byte = rating.rawValue
        let result = rating == .unrated
            ? removexattr(url.path, ratingAttribute, XATTR_NOFOLLOW_ANY)
            : setxattr(url.path, ratingAttribute, &byte, 1, 0, XATTR_NOFOLLOW_ANY)
        if result != 0, !(rating == .unrated && errno == ENOATTR) { throw posixError() }
    }

    /// Returns true when the video had a rating to remove.
    static func clearRating(for url: URL) throws -> Bool {
        if removexattr(url.path, ratingAttribute, XATTR_NOFOLLOW_ANY) == 0 { return true }
        if errno == ENOATTR { return false }
        throw posixError()
    }

    struct Entry: Sendable {
        let url: URL
        let isFolder: Bool
    }

    /// Visible folders, then videos, directly inside `folder`, each sorted the way Finder sorts names.
    static func browse(_ folder: URL) throws -> [Entry] {
        let listed = try FolderReader().listDirectory(folder, includeVideos: true)
        let byName: (URL, URL) -> Bool = {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        return listed.folders.sorted(by: byName).map { Entry(url: $0, isFolder: true) }
            + listed.videos.sorted(by: byName).map { Entry(url: $0, isFolder: false) }
    }

    /// Visible subfolders directly inside `folder`, sorted like Finder without touching video files.
    static func subfolders(of folder: URL) throws -> [URL] {
        let listed = try FolderReader().listDirectory(folder, includeVideos: false)
        return listed.folders.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    /// Moves a video to the Trash and returns where it went.
    static func trash(_ file: URL) throws -> URL {
        guard isRegularVideo(file) else { throw POSIXError(.ENOENT) }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        guard let location = trashed as URL? else { throw POSIXError(.EIO) }
        return location
    }

    static func move(_ source: URL, into directory: URL) throws -> URL {
        guard source.deletingLastPathComponent().path != directory.path else {
            throw FileIssue.alreadyInDestination
        }
        let base = source.deletingPathExtension().lastPathComponent
        for index in 1...10_000 {
            let name = index == 1 ? source.lastPathComponent : "\(base) \(index).\(source.pathExtension)"
            let destination = directory.appendingPathComponent(name, isDirectory: false)
            do {
                try rename(source, to: destination)
                return destination
            } catch let error as POSIXError where error.code == .EEXIST {
                continue
            }
        }
        throw POSIXError(.EEXIST)
    }

    static func rename(_ source: URL, to destination: URL) throws {
        guard isRegularVideo(source) else { throw POSIXError(.ENOENT) }
        let result = renameatx_np(
            AT_FDCWD, source.path, AT_FDCWD, destination.path,
            UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        )
        if result != 0 { throw posixError() }
    }

    static func canonical(_ url: URL, directory: Bool = false) -> URL? {
        guard url.isFileURL, let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: directory)
    }

    static func relativePath(_ url: URL, inside root: URL) -> String? {
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.path.hasPrefix(prefix), url.path.count > prefix.count else { return nil }
        return String(url.path.dropFirst(prefix.count))
    }

    static func resolve(_ relative: String, inside root: URL) -> URL? {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !relative.utf8.contains(0) else { return nil }
        return root.appendingPathComponent(relative)
    }

    static func volume(of url: URL) -> URL? {
        (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume?.standardizedFileURL
    }

    static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

enum FileIssue: Error {
    case alreadyInDestination
    case invalidLibrary
}

struct LibraryFile: Codable, Sendable {
    struct Playlist: Codable, Sendable {
        let name: String
        var files: [String]
    }

    private let format: Int
    /// The folder whose subfolders Move to lists, relative to the library. Nil means the library folder.
    var moveFolder: String?
    var playlists: [Playlist]

    init() {
        format = 1
        moveFolder = nil
        playlists = []
    }

    static func load(from root: URL) throws -> LibraryFile {
        let url = location(in: root)
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let size = values.fileSize, size <= 16 * 1024 * 1024 else { throw FileIssue.invalidLibrary }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return LibraryFile()
        }
        let file = try JSONDecoder().decode(LibraryFile.self, from: Data(contentsOf: url))
        guard file.format == 1 else { throw FileIssue.invalidLibrary }
        return file
    }

    func save(in root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 16 * 1024 * 1024 else { throw FileIssue.invalidLibrary }
        try data.write(to: Self.location(in: root), options: .atomic)
    }

    static func delete(in root: URL) throws {
        if unlink(location(in: root).path) != 0, errno != ENOENT { throw MediaFiles.posixError() }
    }

    mutating func relocate(_ from: String, to: String) -> Bool {
        var changed = false
        for playlist in playlists.indices {
            for index in playlists[playlist].files.indices where playlists[playlist].files[index] == from {
                playlists[playlist].files[index] = to
                changed = true
            }
        }
        return changed
    }

    private static func location(in root: URL) -> URL {
        root.appendingPathComponent(".flickli.json", isDirectory: false)
    }
}
