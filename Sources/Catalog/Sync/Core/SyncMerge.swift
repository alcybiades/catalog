import Foundation

/// Decides, without touching anything, what a workspace's tree should be
/// from three views of it: what was last agreed (`synced`), what this disk
/// holds (`local`) and what the server holds (`remote`). The engine then
/// takes the disk and the server there separately (`SyncTreePlan`).
///
/// The rules: whichever side changed wins; when both did, the server's place
/// wins and an edit beats a deletion. A file edited on both sides keeps this
/// device's contents for now: they're sent first, the server merges them or
/// keeps both, and the next pass brings the result. Nothing is ever dropped
/// because two items want one name: one of them is renamed.
struct SyncMerge {
    enum Source { case local, remote }
    struct Desired: Equatable {
        var place: SyncPlace
        var kind: SyncNodeKind
        /// Whose contents the file should have.
        var source: Source
    }

    var synced: [UUID: SyncedNode]
    var local: [UUID: LocalNode]
    /// Every node the server described, deleted ones included.
    var remote: [UUID: RemoteNode]

    /// Remote items that exist: not deleted, nor inside something that is,
    /// nor named so that they can't be on this disk.
    static func live(_ remote: [UUID: RemoteNode]) -> [UUID: RemoteNode] {
        var known: [UUID: Bool] = [:]
        func isLive(_ start: UUID) -> Bool {
            var chain: [UUID] = [], seen = Set<UUID>(), next: UUID? = start, result = true
            while let id = next {
                if let answer = known[id] { result = answer && (id == start || remote[id]?.kind == .folder); break }
                chain.append(id)
                guard seen.insert(id).inserted, let node = remote[id], !node.deleted, SyncNames.syncs(node.place.name),
                      id == start || node.kind == .folder else { result = false; break }
                next = node.place.parent
            }
            // A dead link kills what hangs beneath it, not the folders above.
            if result { for id in chain { known[id] = true } } else { known[start] = false }
            return result
        }
        return remote.filter { isLive($0.key) }
    }

    /// The tree both sides should end up with.
    func desired() -> [UUID: Desired] {
        let live = Self.live(remote)
        var result: [UUID: Desired] = [:]
        for id in Set(synced.keys).union(local.keys).union(live.keys) {
            let base = synced[id]
            switch (local[id], live[id]) {
            case (let here?, let there?):
                let place = base.map { there.place != $0.place } ?? true ? there.place : here.place
                let edited = here.content != there.content && here.content != base?.content
                result[id] = Desired(place: place, kind: here.kind, source: edited ? .local : .remote)
            case (let here?, nil):
                // New here, or deleted there: an edit since keeps it.
                if let base, here.kind == .folder || here.content == base.content { continue }
                result[id] = Desired(place: here.place, kind: here.kind, source: .local)
            case (nil, let there?):
                // New there, or deleted here: an edit since brings it back.
                if let base, there.kind == .folder || there.content == base.content { continue }
                result[id] = Desired(place: there.place, kind: there.kind, source: .remote)
            case (nil, nil):
                continue
            }
        }
        keepParents(&result, live: live)
        breakCycles(&result, live: live)
        separateNames(&result, live: live)
        return result
    }

    /// A folder deleted on one side stays while something in it does.
    private func keepParents(_ result: inout [UUID: Desired], live: [UUID: RemoteNode]) {
        for id in Array(result.keys) {
            var child = id
            while let parent = result[child]?.place.parent, result[parent] == nil {
                let place = local[parent]?.place ?? live[parent]?.place ?? remote[parent]?.place ?? synced[parent]?.place
                let kind = local[parent]?.kind ?? remote[parent]?.kind ?? synced[parent]?.kind
                guard let place, kind == .folder, SyncNames.syncs(place.name) else {
                    result[child]?.place.parent = nil
                    break
                }
                result[parent] = Desired(place: place, kind: .folder, source: .remote)
                child = parent
            }
        }
    }

    /// One folder moved into another here while the other moved into it
    /// there: the server's places win.
    private func breakCycles(_ result: inout [UUID: Desired], live: [UUID: RemoteNode]) {
        var settled = Set<UUID>()
        for start in result.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            while true {
                var chain: [UUID] = [], onChain = Set<UUID>(), next: UUID? = start
                var loop: [UUID] = []
                while let id = next, !settled.contains(id) {
                    if !onChain.insert(id).inserted { loop = Array(chain[chain.firstIndex(of: id)!...]); break }
                    chain.append(id)
                    next = result[id]?.place.parent
                }
                guard !loop.isEmpty else { settled.formUnion(chain); break }
                var changed = false
                for id in loop {
                    if let place = live[id]?.place, result[id]?.place != place, place.parent.map({ result[$0] != nil }) ?? true {
                        result[id]?.place = place
                        changed = true
                    }
                }
                if !changed { result[loop[0]]?.place.parent = nil }
            }
        }
    }

    private func separateNames(_ result: inout [UUID: Desired], live: [UUID: RemoteNode]) {
        var groups: [SyncPlace.Key: [UUID]] = [:]
        for (id, node) in result { groups[node.place.key, default: []].append(id) }
        var taken = Set(groups.keys)
        // The item the server already has there keeps the name.
        func rank(_ id: UUID, _ key: SyncPlace.Key) -> (Int, String) {
            (live[id]?.place.key == key ? 0 : live[id] != nil ? 1 : synced[id] != nil ? 2 : 3, id.uuidString)
        }
        for (key, ids) in groups where ids.count > 1 {
            for id in ids.sorted(by: { rank($0, key) < rank($1, key) }).dropFirst() {
                guard var place = result[id]?.place else { continue }
                let name = place.name
                var number = 2
                repeat {
                    place.name = SyncNames.suffixed(name, " \(number)")
                    number += 1
                } while !taken.insert(place.key).inserted
                result[id]?.place = place
            }
        }
    }
}

/// The steps that turn one tree into another in an order where every step is
/// allowed: a folder exists before anything goes in it, a name is free before
/// it's taken, and what stays leaves a folder before the folder goes.
enum SyncTreePlan {
    enum Step: Equatable {
        case create(UUID, SyncPlace)
        case move(UUID, SyncPlace)
        /// The item and everything still beneath it.
        case remove(UUID)
    }

    static func steps(from current: [UUID: SyncPlace], to target: [UUID: SyncPlace]) -> [Step] {
        var tree = current
        var children: [UUID?: Set<UUID>] = [:]
        var occupied: [SyncPlace.Key: UUID] = [:]
        for (id, place) in current { children[place.parent, default: []].insert(id); occupied[place.key] = id }
        var steps: [Step] = []

        func put(_ id: UUID, at place: SyncPlace?) {
            if let old = tree[id] {
                children[old.parent]?.remove(id)
                if occupied[old.key] == id { occupied[old.key] = nil }
            }
            tree[id] = place
            if let place { children[place.parent, default: []].insert(id); occupied[place.key] = id }
        }
        func isInside(_ id: UUID?, _ ancestor: UUID) -> Bool {
            var next = id
            while let id = next { if id == ancestor { return true }; next = tree[id]?.parent }
            return false
        }
        func subtree(_ id: UUID) -> [UUID] {
            var result = [id], index = 0
            while index < result.count { result += children[result[index]] ?? []; index += 1 }
            return result
        }
        func free(_ place: SyncPlace, for id: UUID) -> Bool {
            (place.parent == nil || tree[place.parent!] != nil) && (occupied[place.key] ?? id) == id
        }

        var depths: [UUID: Int] = [:]
        func depth(_ id: UUID) -> Int {
            if let known = depths[id] { return known }
            depths[id] = 0 // guards against a malformed (looping) target
            let value = target[id]?.parent.map { depth($0) + 1 } ?? 0
            depths[id] = value
            return value
        }
        func ordered(_ ids: [UUID]) -> [UUID] {
            ids.map { (depth($0), $0.uuidString, $0) }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
        }
        var creates = ordered(target.keys.filter { current[$0] == nil })
        var moves = ordered(target.keys.filter { current[$0] != nil && current[$0] != target[$0] })
        var removals = current.filter { id, place in
            target[id] == nil && (place.parent == nil || current[place.parent!] == nil || target[place.parent!] != nil)
        }.map(\.key).sorted { $0.uuidString < $1.uuidString }
        var parked = Set<UUID>()

        while !creates.isEmpty || !moves.isEmpty || !removals.isEmpty {
            let before = steps.count
            moves.removeAll { id in
                let place = target[id]!
                guard free(place, for: id), !isInside(place.parent, id) else { return false }
                steps.append(.move(id, place))
                put(id, at: place)
                return true
            }
            removals.removeAll { id in
                let all = subtree(id)
                guard !all.contains(where: { target[$0] != nil }) else { return false }
                steps.append(.remove(id))
                for id in all.reversed() { put(id, at: nil) }
                return true
            }
            creates.removeAll { id in
                let place = target[id]!
                guard free(place, for: id) else { return false }
                steps.append(.create(id, place))
                put(id, at: place)
                return true
            }
            guard steps.count == before else { continue }
            // Items waiting on each other (two swapping names, or a folder
            // and its parent trading places): step one aside, to the root.
            guard let id = moves.first(where: { !parked.contains($0) }) else { break }
            parked.insert(id)
            let aside = SyncPlace(parent: nil, name: SyncNames.suffixed(target[id]!.name, " (moving \(id.uuidString.suffix(8)))"))
            steps.append(.move(id, aside))
            put(id, at: aside)
        }
        return steps
    }
}
