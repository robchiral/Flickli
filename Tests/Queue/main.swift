// Checks PlaybackQueue against a plain array model, then checks shuffle invariants and speed.
// Run with: ./scripts/test.sh
import Foundation

/// The unshuffled queue, written the obvious way.
struct Model {
    var files: [URL] = []

    mutating func append(_ batch: [URL]) -> Range<Int> {
        let start = files.count
        for file in batch where !files.contains(file) { files.append(file) }
        return start..<files.count
    }

    mutating func remove(_ removed: Set<URL>) -> IndexSet {
        let rows = IndexSet(files.indices.filter { removed.contains(files[$0]) })
        files.removeAll { removed.contains($0) }
        return rows
    }

    mutating func restore(_ file: URL, at index: Int) {
        if !files.contains(file) { files.insert(file, at: min(index, files.count)) }
    }

    func adjacent(to current: URL?, step: Int, wrap: Bool) -> URL? {
        guard !files.isEmpty else { return nil }
        guard let current, let index = files.firstIndex(of: current) else { return files.first }
        if files.indices.contains(index + step) { return files[index + step] }
        return wrap ? (step > 0 ? files.first : files.last) : nil
    }
}

final class Checks {
    var failures = 0
    func expect(_ ok: Bool, _ message: @autoclosure () -> String) {
        guard !ok else { return }
        failures += 1
        if failures <= 10 { print("FAIL:", message()) }
    }
}

/// Playback order, read by stepping back to the start and then forward.
func playOrder(_ queue: PlaybackQueue) -> [URL] {
    guard var first = queue.files.first else { return [] }
    while let previous = queue.adjacent(to: first, step: -1, wrap: false) { first = previous }
    var order = [first]
    while let next = queue.adjacent(to: order.last, step: 1, wrap: false), order.count <= queue.files.count {
        order.append(next)
    }
    return order
}

let checks = Checks()
let pool = (0..<60).map { URL(fileURLWithPath: "/Videos/clip \($0).mp4") }

for _ in 0..<2000 {
    var model = Model()
    var queue = PlaybackQueue()
    var current: URL?
    for _ in 0..<40 {
        switch Int.random(in: 0..<5) {
        case 0, 1:
            let batch = (0..<Int.random(in: 0...8)).map { _ in pool.randomElement()! }
            checks.expect(model.append(batch) == queue.append(batch, current: current), "append range")
        case 2:
            let removed = Set((0..<Int.random(in: 0...4)).map { _ in pool.randomElement()! })
            checks.expect(model.remove(removed) == queue.remove(removed), "removed rows")
        case 3:
            let file = pool.randomElement()!, index = Int.random(in: 0...70)
            model.restore(file, at: index)
            queue.restore(file, at: index, before: current)
        default:
            current = Bool.random() ? queue.files.randomElement() : pool.randomElement()
        }
        checks.expect(model.files == queue.files, "files")
        for file in pool.prefix(20) {
            checks.expect(model.files.firstIndex(of: file) == queue.index(of: file), "index")
            checks.expect(model.files.contains(file) == queue.contains(file), "contains")
            checks.expect(queue.playPosition(of: file) == queue.index(of: file).map { $0 + 1 }, "play position")
        }
        for step in [-1, 1] {
            for wrap in [false, true] {
                checks.expect(model.adjacent(to: current, step: step, wrap: wrap)
                              == queue.adjacent(to: current, step: step, wrap: wrap), "adjacent")
            }
        }
    }
}

for _ in 0..<2000 {
    var queue = PlaybackQueue()
    queue.append(Array(pool.shuffled().prefix(Int.random(in: 0...30))), current: nil)
    var current = queue.files.randomElement()
    queue.setShuffle(true, current: current)
    if let current { checks.expect(playOrder(queue).first == current, "shuffle starts with the current video") }
    for _ in 0..<30 {
        let before = playOrder(queue)
        switch Int.random(in: 0..<4) {
        case 0:
            let batch = (0..<Int.random(in: 0...6)).map { _ in pool.randomElement()! }
            let fresh = Set(batch.filter { !queue.contains($0) })
            queue.append(batch, current: current)
            let after = playOrder(queue)
            checks.expect(Set(after) == Set(before).union(fresh), "append adds the new videos")
            if let current, let played = before.firstIndex(of: current) {
                checks.expect(after.prefix(played + 1) == before.prefix(played + 1), "append keeps what was played")
            }
        case 1:
            let removed = Set((0..<Int.random(in: 0...4)).map { _ in pool.randomElement()! })
            queue.remove(removed)
            checks.expect(playOrder(queue) == before.filter { !removed.contains($0) }, "remove keeps shuffle order")
        case 2:
            let file = pool.randomElement()!, index = Int.random(in: 0...40)
            let anchor = Bool.random() ? current : queue.files.randomElement()
            let wasQueued = queue.contains(file), rows = queue.files
            queue.restore(file, at: index, before: anchor)
            guard !wasQueued else { break }
            let after = playOrder(queue)
            checks.expect(queue.files.firstIndex(of: file) == min(index, queue.files.count - 1), "restore row")
            checks.expect(queue.files.filter { $0 != file } == rows, "restore keeps rows")
            checks.expect(after.filter { $0 != file } == before, "restore keeps shuffle order")
            if let anchor, anchor != file, let place = after.firstIndex(of: anchor) {
                checks.expect(after.firstIndex(of: file) == place - 1, "restore plays just before the anchor")
            } else {
                checks.expect(after.last == file, "restore without an anchor plays last")
            }
        default:
            current = queue.files.randomElement()
        }
        let order = playOrder(queue)
        checks.expect(order.count == queue.files.count && Set(order) == Set(queue.files), "shuffle covers the queue")
        for (place, file) in order.enumerated() { checks.expect(queue.playPosition(of: file) == place + 1, "position") }
        for (row, file) in queue.files.enumerated() { checks.expect(queue.index(of: file) == row, "row") }
    }
}

// Turning shuffle on keeps what already played before the current video.
for _ in 0..<500 {
    var queue = PlaybackQueue()
    queue.append(Array(pool.shuffled().prefix(Int.random(in: 2...30))), current: nil)
    let played = queue.files.filter { _ in Bool.random() }
    played.forEach { queue.markPlayed($0) }
    let current = queue.files.randomElement()!
    queue.markPlayed(current)
    queue.setShuffle(true, current: current)
    let order = playOrder(queue), earlier = queue.files.filter { played.contains($0) && $0 != current }
    if earlier.count + 1 < queue.files.count {
        checks.expect(Array(order.prefix(earlier.count)) == earlier, "shuffle on keeps played videos first")
        checks.expect(order[earlier.count] == current, "shuffle on continues from the current video")
    } else {
        checks.expect(order.first == current, "shuffle on after everything played starts a new pass")
    }
}

// Plays shuffled the way the controller does: Next, picking from the list, moving the current
// video, adding videos, and turning shuffle off and on. Within a pass no video plays twice
// unless picked, and a pass that wraps around has played every video.
for _ in 0..<3000 {
    var queue = PlaybackQueue()
    let repeatAll = Bool.random()
    var current: URL?
    var passPlayed: Set<URL> = []
    func show(_ file: URL?) {
        current = file
        if let file {
            queue.markPlayed(file)
            passPlayed.insert(file)
        }
    }
    /// Steps forward the way Next does, checking the pass rules.
    func step(skipping removed: URL? = nil) -> URL? {
        var candidate = current
        for _ in 0..<max(queue.files.count, 1) {
            let wraps = candidate != nil && repeatAll && queue.adjacent(to: candidate, step: 1, wrap: false) == nil
            let restarts = candidate == nil && Set(queue.files).isSubset(of: passPlayed)
            guard let next = queue.next(after: candidate, wrap: repeatAll) else { return nil }
            if wraps || restarts {
                if queue.shuffle { checks.expect(Set(queue.files).isSubset(of: passPlayed), "a pass plays every video") }
                if wraps, queue.shuffle, queue.files.count > 1 {
                    checks.expect(next != candidate, "a new pass doesn’t start with the video that just played")
                }
                passPlayed = []
            } else if queue.shuffle, next != removed {
                checks.expect(!passPlayed.contains(next), "shuffle doesn’t repeat a video within a pass")
            }
            if next != removed { return next }
            candidate = next
        }
        return nil
    }
    queue.setShuffle(true, current: nil)
    queue.append(Array(pool.shuffled().prefix(Int.random(in: 1...20))), current: nil)
    for _ in 0..<120 {
        switch Int.random(in: 0..<20) {
        case 0..<11:
            if let next = step() { show(next) }
        case 11, 12:
            if let file = queue.files.randomElement() {
                queue.playNext(file, after: current)
                checks.expect(!queue.shuffle || current == file || current == nil
                              || queue.adjacent(to: current, step: 1, wrap: false) == file, "a picked video plays next")
                show(file)
            }
        case 13, 14:
            guard let moved = current else { break }
            let successor = step(skipping: moved)
            queue.remove([moved])
            show(successor)
        case 15:
            if let file = queue.files.randomElement(), file != current { queue.remove([file]) }
        case 16, 17:
            // A video added back, say after a move is undone, counts as new.
            let batch = (0..<Int.random(in: 1...4)).map { _ in pool.randomElement()! }
            passPlayed.subtract(batch.filter { !queue.contains($0) })
            queue.append(batch, current: current)
        default:
            let enabling = !queue.shuffle
            if enabling, Set(queue.files).subtracting([current].compactMap { $0 }).isSubset(of: passPlayed) {
                passPlayed = Set([current].compactMap { $0 })
            }
            queue.setShuffle(enabling, current: current)
        }
        let order = playOrder(queue)
        checks.expect(order.count == queue.files.count && Set(order) == Set(queue.files), "play order covers the queue")
    }
}

// Each new pass is a fresh order: the video that ended a pass doesn’t end every pass after it.
do {
    var queue = PlaybackQueue()
    queue.append(Array(pool.prefix(6)), current: nil)
    queue.setShuffle(true, current: nil)
    var current: URL?
    var lastOfPass: [URL] = []
    for _ in 0..<(6 * 200) {
        let next = queue.next(after: current, wrap: true)!
        queue.markPlayed(next)
        if let current, queue.playPosition(of: next) == 1 { lastOfPass.append(current) }
        current = next
    }
    checks.expect(Set(lastOfPass).count == 6, "every video can end a pass")
}

// A move in a large shuffled queue must stay well under a frame.
let large = (0..<100_000).map { URL(fileURLWithPath: "/Volumes/Drive/Unsorted/Folder \($0 / 500)/Clip \($0).mp4") }
var big = PlaybackQueue()
big.append(large, current: nil)
big.setShuffle(true, current: large[5])
let start = ContinuousClock.now
for index in stride(from: 1000, to: 1050, by: 1) {
    big.remove([large[index]])
    big.restore(large[index], at: index, before: large[5])
}
let perMove = (ContinuousClock.now - start) / 100
print("100k shuffled queue: \(perMove) per remove or restore")
checks.expect(perMove < .milliseconds(8), "large queue operations are too slow")

print(checks.failures == 0 ? "Queue tests passed" : "\(checks.failures) queue checks failed")
exit(checks.failures == 0 ? 0 : 1)
