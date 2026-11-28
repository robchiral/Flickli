import Darwin
import Foundation

/// The queue only needs a filename and file type. Read both in batches.
struct FolderReader {
    private enum Kind: UInt32 {
        case file = 1, directory = 2
    }

    private static let packageKey: Set<URLResourceKey> = [.isPackageKey]
    private static let common = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_ERROR | ATTR_CMN_NAME
                                                                | ATTR_CMN_OBJTYPE | ATTR_CMN_FNDRINFO | ATTR_CMN_FLAGS)

    private struct Listing: Sendable {
        var device: dev_t?
        var children: [URL] = []
        var unreadable = false
    }

    /// Reads one directory in bulk without recursing.
    func listDirectory(_ folder: URL, includeVideos: Bool) throws -> (folders: [URL], videos: [URL]) {
        try autoreleasepool {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw MediaFiles.posixError() }
            defer { close(fd) }

            var folders: [URL] = []
            var videos: [URL] = []
            let accept: (URL, Kind, Bool) -> Void = { url, kind, checkPackage in
                if kind == .directory {
                    if !checkPackage || (try? url.resourceValues(forKeys: Self.packageKey).isPackage) == false {
                        folders.append(url)
                    }
                } else if includeVideos {
                    videos.append(url)
                }
            }
            let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)
            defer { storage.deallocate() }
            do {
                _ = try read(fd, folder: folder, includeVideos: includeVideos, storage: storage, accept: accept)
            } catch let error as POSIXError where [.ENOTSUP, .EOPNOTSUPP, .ENOSYS].contains(error.code) {
                try readWithFoundation(folder, includeVideos: includeVideos, accept: accept)
            }
            return (folders, videos)
        }
    }

    /// Emits batches while walking and returns whether some entries could not be read.
    func walk(_ root: URL, recursive: Bool, publish: @escaping @Sendable ([URL]) -> Void) async -> Bool {
        let initial = list(root, recursive: recursive, startsScan: true, expectedDevice: nil, publish: publish)
        guard let device = initial.device, !initial.children.isEmpty, !Task.isCancelled else {
            return initial.unreadable
        }
        let volume = try? root.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey])
        let limit = volume?.volumeIsInternal == true ? 4 : (volume?.volumeIsLocal == true ? 2 : 1)
        let workers = min(limit, ProcessInfo.processInfo.activeProcessorCount)

        return await withTaskGroup(of: Listing.self) { group in
            var pending = initial.children
            var active = 0
            var unreadable = initial.unreadable
            while !Task.isCancelled {
                while active < workers, let folder = pending.popLast() {
                    guard group.addTaskUnlessCancelled(operation: {
                        list(folder, recursive: true, startsScan: false, expectedDevice: device, publish: publish)
                    }) else { break }
                    active += 1
                }
                guard let completed = await group.next() else { break }
                active -= 1
                pending.append(contentsOf: completed.children)
                unreadable = unreadable || completed.unreadable
            }
            return unreadable
        }
    }

    private func list(
        _ folder: URL, recursive: Bool, startsScan: Bool, expectedDevice: dev_t?,
        publish: ([URL]) -> Void
    ) -> Listing {
        autoreleasepool {
            var listing = Listing()
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else {
                listing.unreadable = true
                return listing
            }
            defer { close(fd) }

            var info = stat()
            guard fstat(fd, &info) == 0 else {
                listing.unreadable = true
                return listing
            }
            if let expectedDevice, expectedDevice != info.st_dev { return listing }
            listing.device = info.st_dev

            var files: [URL] = []
            var batchSize = startsScan ? 32 : 256
            var lastPublish = ContinuousClock.now
            let accept: (URL, Kind, Bool) -> Void = { url, kind, checkPackage in
                if kind == .directory {
                    guard recursive else { return }
                    if !checkPackage {
                        listing.children.append(url)
                    } else {
                        do {
                            if try url.resourceValues(forKeys: Self.packageKey).isPackage == false {
                                listing.children.append(url)
                            }
                        } catch {
                            listing.unreadable = true
                        }
                    }
                } else {
                    files.append(url)
                    if files.count >= batchSize || files.count & 31 == 0 {
                        let now = ContinuousClock.now
                        if files.count >= batchSize || now - lastPublish >= .milliseconds(100) {
                            publish(files)
                            files.removeAll(keepingCapacity: true)
                            batchSize = 256
                            lastPublish = now
                        }
                    }
                }
            }

            // One scratch buffer per active directory reader.
            let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)
            defer { storage.deallocate() }
            do {
                if try read(fd, folder: folder, includeVideos: true, storage: storage, accept: accept) {
                    listing.unreadable = true
                }
            } catch let error as POSIXError where [.ENOTSUP, .EOPNOTSUPP, .ENOSYS].contains(error.code) {
                do { try readWithFoundation(folder, includeVideos: true, accept: accept) }
                catch { listing.unreadable = true }
            } catch {
                listing.unreadable = true
            }
            if !Task.isCancelled, !files.isEmpty { publish(files) }
            return listing
        }
    }

    private func read(
        _ fd: Int32, folder: URL, includeVideos: Bool, storage: UnsafeMutableRawBufferPointer,
        accept: (URL, Kind, Bool) -> Void
    ) throws -> Bool {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = Self.common

        var unreadable = false
        while !Task.isCancelled {
            let count = getattrlistbulk(fd, &request, storage.baseAddress, storage.count, 0)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw MediaFiles.posixError()
            }
            var offset = 0
            for _ in 0..<count {
                if Task.isCancelled { return unreadable }
                guard offset + MemoryLayout<UInt32>.size <= storage.count else { return true }
                let length = Int(storage.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let end = offset + length
                guard length >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size,
                      end <= storage.count else { return true }
                let record = UnsafeRawBufferPointer(rebasing: storage[offset..<end])
                offset = end
                if tryEntry(record, folder: folder, includeVideos: includeVideos, accept: accept) { unreadable = true }
            }
        }
        return unreadable
    }

    private func tryEntry(
        _ record: UnsafeRawBufferPointer, folder: URL, includeVideos: Bool, accept: (URL, Kind, Bool) -> Void
    ) -> Bool {
        var offset = MemoryLayout<UInt32>.size
        func take<Value>(_ type: Value.Type) -> Value? {
            let size = MemoryLayout<Value>.size
            guard offset + size <= record.count else { return nil }
            defer { offset += size }
            return record.loadUnaligned(fromByteOffset: offset, as: type)
        }
        guard let common = take(attribute_set_t.self)?.commonattr else { return true }
        if common & UInt32(ATTR_CMN_ERROR) != 0, take(UInt32.self) != 0 { return true }
        guard common & UInt32(ATTR_CMN_NAME) != 0, common & UInt32(ATTR_CMN_OBJTYPE) != 0 else { return true }

        let referenceOffset = offset
        guard let reference = take(attrreference_t.self), let type = take(UInt32.self) else { return true }
        guard let kind = Kind(rawValue: type) else { return false }
        if kind == .file, !includeVideos { return false }
        var hasBundleBit = false
        if common & UInt32(ATTR_CMN_FNDRINFO) != 0 {
            // File and folder Finder flags occupy bytes 8 and 9 in the 32-byte field.
            guard offset + 32 <= record.count else { return true }
            let finderFlags = UInt16(bigEndian: record.loadUnaligned(fromByteOffset: offset + 8, as: UInt16.self))
            if finderFlags & 0x4000 != 0 { return false }
            hasBundleBit = finderFlags & 0x2000 != 0
            offset += 32
        }
        if common & UInt32(ATTR_CMN_FLAGS) != 0 {
            guard let flags = take(UInt32.self) else { return true }
            if flags & UInt32(UF_HIDDEN) != 0 { return false }
        }

        let nameStart = referenceOffset + Int(reference.attr_dataoffset)
        let nameEnd = nameStart + Int(reference.attr_length)
        guard nameStart >= offset, nameEnd <= record.count, nameEnd - nameStart > 1,
              record[nameEnd - 1] == 0 else { return true }
        if record[nameStart] == 46 { return false }
        let nameBytes = UnsafeRawBufferPointer(rebasing: record[nameStart..<(nameEnd - 1)])
        if kind == .file, !Self.isVideoUTF8(nameBytes) { return false }
        guard let name = String(bytes: nameBytes, encoding: .utf8) else { return true }
        // Only directories with the Finder bundle bit or a dotted extension can be macOS packages.
        let checkPackage = kind == .directory && (hasBundleBit || nameBytes.contains(46))
        accept(folder.appendingPathComponent(name, isDirectory: kind == .directory), kind, checkPackage)
        return false
    }

    /// Checks for .mp4, .mov, or .m4v directly on UTF-8 bytes to skip allocating strings for other files.
    private static func isVideoUTF8(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let count = bytes.count
        guard count >= 5, bytes[count - 4] == 46 else { return false }
        let b0 = bytes[count - 3] | 0x20
        let raw1 = bytes[count - 2]
        let raw2 = bytes[count - 1]
        guard b0 == 0x6D else { return false } // 'm'
        return ((raw1 | 0x20) == 0x70 && raw2 == 0x34) // mp4
            || ((raw1 | 0x20) == 0x6F && (raw2 | 0x20) == 0x76) // mov
            || (raw1 == 0x34 && (raw2 | 0x20) == 0x76) // m4v
    }

    private func readWithFoundation(
        _ folder: URL, includeVideos: Bool, accept: (URL, Kind, Bool) -> Void
    ) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        for item in try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) {
            if Task.isCancelled { return }
            let values = try item.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false else { continue }
            if values.isDirectory == true { accept(item, .directory, true) }
            if includeVideos, values.isRegularFile == true, MediaFiles.isVideo(item) { accept(item, .file, false) }
        }
    }
}
