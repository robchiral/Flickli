import Foundation

enum RepeatMode: Int, CaseIterable {
    case off, one, all

    var title: String {
        switch self {
        case .off: "Repeat off"
        case .one: "Repeat one"
        case .all: "Repeat all"
        }
    }
}

/// Each file gets an integer id when queued. Order changes then touch only
/// integer arrays, so a move in a large queue never rehashes every URL.
///
/// Shuffle plays each file once per pass: files already played sit before the current one in
/// shuffled order and files still to play sit after it.
struct PlaybackQueue {
    private(set) var files: [URL] = []
    private(set) var shuffle = false
    private var order: [Int] = []
    private var shuffled: [Int] = []
    private var ids: [URL: Int] = [:]
    private var urls: [URL] = []
    private var position: [Int] = []
    private var shufflePosition: [Int] = []
    /// Whether each id has played in the current pass.
    private var played: [Bool] = []

    @discardableResult
    mutating func append(_ batch: [URL], current: URL?) -> Range<Int> {
        let start = files.count
        let unplayed = current.flatMap { ids[$0] }.map { shufflePosition[$0] + 1 }
            ?? (shuffle ? shuffled.firstIndex { !played[$0] } ?? shuffled.count : 0)
        for file in batch where ids[file] == nil {
            let id = urls.count
            ids[file] = id
            urls.append(file)
            position.append(files.count)
            shufflePosition.append(-1)
            played.append(false)
            files.append(file)
            order.append(id)
            if shuffle {
                let end = shuffled.count
                let slot = Int.random(in: unplayed...end)
                shuffled.append(id)
                shuffled.swapAt(slot, end)
                shufflePosition[shuffled[end]] = end
                shufflePosition[id] = slot
            }
        }
        return start..<files.count
    }

    /// Turning shuffle on keeps the files already played this pass before the current one,
    /// so only files not yet played follow it. Once every file has played, a new pass starts.
    mutating func setShuffle(_ enabled: Bool, current: URL?) {
        shuffle = enabled
        shuffled = []
        if enabled {
            let now = current.flatMap { ids[$0] }
            var earlier = order.filter { played[$0] && $0 != now }
            var later = order.filter { !played[$0] && $0 != now }
            if later.isEmpty {
                earlier.forEach { played[$0] = false }
                (earlier, later) = ([], earlier)
            }
            shuffled = earlier + (now.map { [$0] } ?? []) + later.shuffled()
        }
        reindexShuffle()
    }

    mutating func markPlayed(_ file: URL) {
        if let id = ids[file] { played[id] = true }
    }

    /// The file after `current` in playback order. Stepping past the end with `wrap`, or from no
    /// file once every file has played, starts a new pass, which reshuffles while shuffled.
    mutating func next(after current: URL?, wrap: Bool) -> URL? {
        let passEnded = current == nil ? !order.contains { !played[$0] }
            : wrap && adjacent(to: current, step: 1, wrap: false) == nil
        guard passEnded else { return adjacent(to: current, step: 1, wrap: wrap) }
        startPass(after: current)
        return shuffle ? shuffled.first.map { urls[$0] } : adjacent(to: current, step: 1, wrap: wrap)
    }

    /// A new pass forgets what played. While shuffled the order is new and doesn’t open with
    /// `last`, the file that just played.
    private mutating func startPass(after last: URL?) {
        played = Array(repeating: false, count: urls.count)
        guard shuffle else { return }
        shuffled = order.shuffled()
        if shuffled.count > 1, let id = last.flatMap({ ids[$0] }), shuffled[0] == id {
            shuffled.swapAt(0, Int.random(in: 1..<shuffled.count))
        }
        reindexShuffle()
    }

    /// While shuffled, moves a file picked from the list to play right after `current`, or after
    /// the files already played when nothing is current, so the files not yet played still
    /// follow it and none is skipped or played twice.
    mutating func playNext(_ file: URL, after current: URL?) {
        guard shuffle, file != current, let id = ids[file] else { return }
        let from = shufflePosition[id]
        shuffled.remove(at: from)
        let to = current.flatMap { ids[$0] }.map { now in
            let place = shufflePosition[now]
            return (place > from ? place - 1 : place) + 1
        } ?? shuffled.firstIndex { !played[$0] } ?? shuffled.count
        shuffled.insert(id, at: to)
        for index in min(from, to)...max(from, to) { shufflePosition[shuffled[index]] = index }
    }

    private mutating func reindexShuffle() {
        shufflePosition = Array(repeating: -1, count: urls.count)
        for (index, id) in shuffled.enumerated() { shufflePosition[id] = index }
    }

    func adjacent(to current: URL?, step: Int, wrap: Bool) -> URL? {
        let sequence = shuffle ? shuffled : order
        guard let first = sequence.first, let last = sequence.last else { return nil }
        // Without a current file, shuffle resumes with the first file not yet played.
        guard let id = current.flatMap({ ids[$0] }) else {
            return urls[shuffle ? shuffled.first { !played[$0] } ?? first : first]
        }
        let target = (shuffle ? shufflePosition[id] : position[id]) + step
        if sequence.indices.contains(target) { return urls[sequence[target]] }
        return wrap ? urls[step > 0 ? first : last] : nil
    }

    /// Returns the rows the removed files occupied.
    @discardableResult
    mutating func remove(_ removed: Set<URL>) -> IndexSet {
        var rows = IndexSet()
        for file in removed {
            guard let id = ids.removeValue(forKey: file) else { continue }
            rows.insert(position[id])
            position[id] = -1
            shufflePosition[id] = -1
        }
        guard !rows.isEmpty else { return rows }
        var kept = 0
        for index in order.indices where position[order[index]] >= 0 {
            order[kept] = order[index]
            files[kept] = files[index]
            position[order[kept]] = kept
            kept += 1
        }
        order.removeSubrange(kept...)
        files.removeSubrange(kept...)
        if shuffle {
            var kept = 0
            for index in shuffled.indices where shufflePosition[shuffled[index]] >= 0 {
                let id = shuffled[index]
                shuffled[kept] = id
                shufflePosition[id] = kept
                kept += 1
            }
            shuffled.removeSubrange(kept...)
        }
        return rows
    }

    /// Puts a file back at its old row and, while shuffled, just before `successor`
    /// in playback order, so playback continues where it was.
    mutating func restore(_ file: URL, at index: Int, before successor: URL?) {
        guard ids[file] == nil else { return }
        let id = urls.count
        let slot = successor.flatMap { ids[$0] }.map { shufflePosition[$0] }
        ids[file] = id
        urls.append(file)
        position.append(-1)
        shufflePosition.append(-1)
        played.append(false)
        let row = min(index, files.count)
        files.insert(file, at: row)
        order.insert(id, at: row)
        for index in row..<order.count { position[order[index]] = index }
        if shuffle {
            let place = slot.flatMap { $0 >= 0 ? $0 : nil } ?? shuffled.count
            shuffled.insert(id, at: place)
            for index in place..<shuffled.count { shufflePosition[shuffled[index]] = index }
        }
    }

    func index(of file: URL) -> Int? {
        ids[file].map { position[$0] }
    }

    /// The 1-based place of a file in playback order, which differs from its row while shuffled.
    func playPosition(of file: URL) -> Int? {
        ids[file].map { (shuffle ? shufflePosition[$0] : position[$0]) + 1 }
    }

    func contains(_ file: URL) -> Bool {
        ids[file] != nil
    }
}
