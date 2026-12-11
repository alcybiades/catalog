import Foundation

/// What differs between two projects, by id: what a command did, or what an
/// outside change to the file did. The timeline animates from it (looking
/// each id up in the old and new projects), and the assistant reports it.
struct ProjectDiff: Equatable, Sendable {
    enum Kind: String, Sendable { case media, track, clip, transition }

    struct Entry: Hashable, Sendable {
        var kind: Kind
        var id: String
    }

    /// In the new project only, in its order.
    var added: [Entry] = []
    /// In the old project only, in its order.
    var removed: [Entry] = []
    /// In both but different. A clip that moved to another track counts; a
    /// track counts only for its own properties or position, not its clips.
    var changed: [Entry] = []
    var settingsChanged = false

    var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty && !settingsChanged }
    var created: [String] { added.map(\.id) }
    var removedIDs: [String] { removed.map(\.id) }
    var changedIDs: [String] { changed.map(\.id) }

    func added(_ kind: Kind) -> [String] { added.filter { $0.kind == kind }.map(\.id) }
    func removed(_ kind: Kind) -> [String] { removed.filter { $0.kind == kind }.map(\.id) }
    func changed(_ kind: Kind) -> [String] { changed.filter { $0.kind == kind }.map(\.id) }

    init(from old: Project, to new: Project) {
        settingsChanged = old.settings != new.settings || old.version != new.version
        compare(.media, old.media.map { ($0.id, $0) }, new.media.map { ($0.id, $0) })
        compare(.track, Self.tracks(old), Self.tracks(new))
        compare(.clip, Self.clips(old), Self.clips(new))
        compare(.transition, Self.transitions(old), Self.transitions(new))
    }

    private mutating func compare<Value: Equatable>(_ kind: Kind, _ old: [(String, Value)], _ new: [(String, Value)]) {
        let before = Dictionary(old, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(new, uniquingKeysWith: { first, _ in first })
        for (id, value) in new {
            if let previous = before[id] {
                if previous != value { changed.append(Entry(kind: kind, id: id)) }
            } else {
                added.append(Entry(kind: kind, id: id))
            }
        }
        for (id, _) in old where after[id] == nil { removed.append(Entry(kind: kind, id: id)) }
    }

    /// A track's own state: its properties and where it sits, not its contents.
    private static func tracks(_ project: Project) -> [(String, TrackState)] {
        project.trackAddresses.map { address in
            var track = project[track: address]
            track.clips = []
            track.transitions = []
            return (track.id, TrackState(track: track, address: address))
        }
    }

    private static func clips(_ project: Project) -> [(String, Placed<Clip>)] {
        project.trackAddresses.flatMap { address in
            let track = project[track: address]
            return track.clips.map { ($0.id, Placed(trackID: track.id, value: $0)) }
        }
    }

    private static func transitions(_ project: Project) -> [(String, Placed<Transition>)] {
        project.trackAddresses.flatMap { address in
            let track = project[track: address]
            return track.transitions.map { ($0.id, Placed(trackID: track.id, value: $0)) }
        }
    }

    private struct TrackState: Equatable { var track: Track; var address: TrackAddress }
    private struct Placed<Value: Equatable>: Equatable { var trackID: String; var value: Value }
}

