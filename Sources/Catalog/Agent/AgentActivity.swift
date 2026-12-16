import Foundation

/// The turn an item belongs to: its id, when it began (the moment the user
/// sent) and ended. Saved with each item it added (`ChatRecord.Item.turn`).
struct AgentTurnStamp: Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var started: Date
    var ended: Date?
}

/// One step of a turn, for the details view: a tool call, or a working
/// note (narration that never became a message).
struct AgentStep: Identifiable, Equatable {
    enum Kind: Equatable { case tool, note }
    var id: UUID
    var kind: Kind
    /// "Read Hero.md", "Ran tests"; a note's own text.
    var title: String
    var status: AgentConversation.Item.Status
    /// A file the step read or changed, which Open shows.
    var url: URL?
    /// The exact command or input, behind the step's disclosure.
    var technical: String?
    var media: [AgentMedia] = []
}

/// What one thread did in one turn, derived from the transcript: the
/// steps, its timing and the files it changed. The status row, the
/// details popover and the saved chat all read it; nothing is stored twice.
struct AgentTurnActivity: Identifiable, Equatable {
    /// The turn's stamp id, or (older chats) its first item's id.
    var id: UUID
    var author: UUID?
    var started: Date?
    var ended: Date?
    var steps: [AgentStep]
    /// Files the turn wrote or edited, in order, once each.
    var files: [URL]
    /// Every item of the turn, in order.
    var itemIDs: [UUID]

    var duration: TimeInterval? { started.flatMap { start in ended.map { $0.timeIntervalSince(start) } } }

    /// Groups a transcript's agent items into turns. Items carry their
    /// turn's stamp; older ones without it group as each run of non-user
    /// items by one author (the generic assistant is a run too).
    static func turns(_ items: [AgentConversation.Item]) -> [AgentTurnActivity] {
        var order: [UUID] = []
        var groups: [UUID: [AgentConversation.Item]] = [:]
        var stamps: [UUID: AgentTurnStamp] = [:]
        var run: UUID?
        var runAuthor: UUID??
        for item in items {
            guard item.kind != .user else { run = nil; runAuthor = nil; continue }
            let key: UUID
            if let stamp = item.turn {
                key = stamp.id
                stamps[key] = stamps[key].map { existing in
                    var merged = existing
                    if let ended = stamp.ended, merged.ended.map({ ended > $0 }) ?? true { merged.ended = ended }
                    return merged
                } ?? stamp
                run = nil
                runAuthor = nil
            } else if let current = run, runAuthor == .some(item.author) {
                key = current
            } else {
                key = item.id
                run = key
                runAuthor = .some(item.author)
            }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        return order.map { key in
            let members = groups[key]!
            return AgentTurnActivity(id: key, author: members.first?.author, started: stamps[key]?.started, ended: stamps[key]?.ended,
                                     steps: steps(members), files: files(members), itemIDs: members.map(\.id))
        }
    }

    /// Whether `item` (assistant text) is a working note: decided while it
    /// streamed, or for older chats short and followed at once by a tool step.
    static func isNote(_ item: AgentConversation.Item, next: AgentConversation.Item?) -> Bool {
        guard item.kind == .assistant else { return false }
        if let decided = item.narration { return decided }
        return AgentNarration.isNote(text: item.text, followedByTool: next.map { $0.kind == .tool || $0.kind == .permission } ?? false)
    }

    private static func steps(_ members: [AgentConversation.Item]) -> [AgentStep] {
        var steps: [AgentStep] = []
        for (index, item) in members.enumerated() {
            switch item.kind {
            case .tool:
                steps.append(step(for: item))
            case .assistant where isNote(item, next: index + 1 < members.count ? members[index + 1] : nil):
                steps.append(AgentStep(id: item.id, kind: .note, title: item.text.trimmingCharacters(in: .whitespacesAndNewlines), status: .done))
            default:
                break
            }
        }
        return steps
    }

    /// A tool item as a step: its plain line and technical part.
    static func step(for item: AgentConversation.Item) -> AgentStep {
        let plain = AgentHeadline.plain(label: item.text)
        var title = plain.title
        var technical = plain.technical
        if let tool = item.tool {
            let input = AgentHeadline.decodedInput(item.input)
            technical = AgentHeadline.technical(tool: tool, input: input) ?? technical
            let shell = tool == "Bash" || tool == "command_execution"
            if let headline = item.headline, shell || item.text.contains("`") || item.text.isEmpty {
                title = item.status == .running ? headline : AgentHeadline.pastTense(headline)
            }
        }
        return AgentStep(id: item.id, kind: .tool, title: title, status: item.status, url: item.status == .failed ? nil : item.url,
                         technical: technical, media: item.media)
    }

    private static func files(_ members: [AgentConversation.Item]) -> [URL] {
        var seen = Set<String>()
        return members.compactMap { item -> URL? in
            guard item.kind == .tool, item.status == .done, let url = item.url else { return nil }
            let writes = item.tool.map { !AgentHeadline.writes(tool: $0, input: AgentHeadline.decodedInput(item.input)).paths.isEmpty }
                ?? ["Edited ", "Wrote ", "Created ", "Rewrote ", "Updated "].contains(where: item.text.hasPrefix)
            guard writes, seen.insert(url.standardizedFileURL.path).inserted else { return nil }
            return url
        }
    }
}

/// A thread at work, as the transcript shows it.
struct AgentLiveStatus: Identifiable, Equatable {
    /// nil: the generic assistant.
    var agent: UUID?
    var turn: AgentTurnStamp?
    /// What the row says; nil shows only the typing dots.
    var headline: String?
    var stopping = false
    /// Waiting cards that take its slot (the row is hidden while they wait).
    var cards: [UUID] = []
    /// Its message is streaming in, so it needs no row.
    var speaking = false

    var id: String { agent?.uuidString ?? "assistant" }
}

/// One row of the transcript.
enum AgentTranscriptRow: Identifiable, Equatable {
    /// A user message, an agent's message, an answered card, a failure
    /// note, or pictures a tool made.
    case item(AgentConversation.Item)
    /// A card waiting for the user, in its agent's slot.
    case card(AgentConversation.Item)
    case status(AgentLiveStatus)
    /// Three or more agents at work, as one row.
    case crowd([AgentLiveStatus])

    var id: String {
        switch self {
        case .item(let item), .card(let item): item.id.uuidString
        case .status(let live): "status-" + live.id
        case .crowd: "crowd"
        }
    }

    /// Who the row belongs to, for grouping runs: "user", an agent id,
    /// "assistant", or "crowd".
    var speaker: String {
        switch self {
        case .item(let item), .card(let item): item.kind == .user ? "user" : item.author?.uuidString ?? "assistant"
        case .status(let live): live.id
        case .crowd: "crowd"
        }
    }

    var author: UUID? {
        switch self {
        case .item(let item), .card(let item): item.author
        case .status(let live): live.agent
        case .crowd: nil
        }
    }
}

/// A row placed in its run: the name shows above a run's first row and the
/// avatar beside its last, as in Messages.
struct AgentPlacedRow: Identifiable, Equatable {
    var row: AgentTranscriptRow
    var firstOfRun: Bool
    var lastOfRun: Bool
    /// The row above is a working agent's status too.
    var followsStatus = false
    var id: String { row.id }
}

enum AgentTranscript {
    /// At this many working agents their rows collapse into one.
    static let crowdSize = 3

    /// The transcript's rows: messages only (tool steps, working notes,
    /// held text and passes stay out), then each working thread's slot (its
    /// waiting cards, or its status row) in order, the statuses collapsed
    /// into one crowd row when three or more agents work at once.
    static func rows(_ items: [AgentConversation.Item], live: [AgentLiveStatus]) -> [AgentPlacedRow] {
        let liveTurns = Set(live.compactMap { $0.turn?.id })
        let slotted = Set(live.flatMap(\.cards))
        var rows: [AgentTranscriptRow] = []
        for (index, item) in items.enumerated() {
            switch item.kind {
            case .user, .error:
                rows.append(.item(item))
            case .assistant:
                guard !item.isPass, !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let isLive = item.turn.map { liveTurns.contains($0.id) } ?? false
                // Held: not yet shown, and maybe never (a working note).
                if item.narration == nil, isLive { continue }
                if AgentTurnActivity.isNote(item, next: nextInTurn(items, after: index)) { continue }
                rows.append(.item(item))
            case .tool:
                // Pictures a tool made (not frames a window tool looked at).
                if !item.media.isEmpty, !isWindowTool(item) { rows.append(.item(item)) }
            case .permission:
                if !slotted.contains(item.id) { rows.append(.item(item)) }
            }
        }
        var slots: [AgentTranscriptRow] = []
        var statuses: [AgentLiveStatus] = []
        var crowdAt: Int?
        for status in live {
            if !status.cards.isEmpty {
                for id in status.cards { if let card = items.first(where: { $0.id == id }) { slots.append(.card(card)) } }
            } else if !status.speaking {
                if crowdAt == nil { crowdAt = slots.count }
                statuses.append(status)
                slots.append(.status(status))
            }
        }
        if statuses.count >= crowdSize, let at = crowdAt {
            slots.removeAll { if case .status = $0 { return true } else { return false } }
            slots.insert(.crowd(statuses), at: min(at, slots.count))
        }
        rows += slots
        return rows.indices.map { index in
            let speaker = rows[index].speaker
            return AgentPlacedRow(row: rows[index],
                                  firstOfRun: index == 0 || rows[index - 1].speaker != speaker,
                                  lastOfRun: index == rows.count - 1 || rows[index + 1].speaker != speaker,
                                  followsStatus: index > 0 && { if case .status = rows[index - 1] { return true } else { return false } }())
        }
    }

    /// The item after `index` in the same turn (stamped turns may
    /// interleave with other agents'; older ones are runs by one author).
    static func nextInTurn(_ items: [AgentConversation.Item], after index: Int) -> AgentConversation.Item? {
        let item = items[index]
        for later in items[(index + 1)...] {
            if let stamp = item.turn {
                if later.turn?.id == stamp.id { return later }
                continue
            }
            return later.kind == .user || later.author != item.author ? nil : later
        }
        return nil
    }

    /// A step of the video editor's or the note tables' tools.
    static func isWindowTool(_ item: AgentConversation.Item) -> Bool {
        guard let tool = item.tool else { return item.text.hasPrefix("Used Video Editor") || item.text.hasPrefix("Using Video Editor") }
        return tool.hasPrefix("mcp__\(AgentHeadline.editorServer)__") || tool.hasPrefix("mcp__\(AgentHeadline.notesServer)__")
            || tool.hasPrefix("editor_") || tool.hasPrefix("tables_")
    }

    /// What a running step says while it runs, for a step without a
    /// headline of its own (a runner that sends only labels).
    static func headline(of item: AgentConversation.Item) -> String? {
        if let headline = item.headline { return headline }
        guard item.kind == .tool, !item.text.isEmpty else { return nil }
        if let open = item.text.firstIndex(of: "`"), item.text.hasPrefix("Running ") {
            let code = item.text[item.text.index(after: open)...].prefix { $0 != "`" }
            return AgentHeadline.shell(String(code))
        }
        return AgentHeadline.plain(label: item.text).title
    }
}

extension AgentConversation {
    /// Each working thread's status, generic first, then agents in the
    /// order they joined. A staged transcript that says it's responding
    /// shows the generic dots.
    var liveStatuses: [AgentLiveStatus] {
        let ordered = [generic] + participants.compactMap { threads[$0] }
        var statuses: [AgentLiveStatus] = []
        for thread in ordered where thread.isRunning {
            statuses.append(status(of: thread))
        }
        if statuses.isEmpty, isResponding { statuses.append(AgentLiveStatus(agent: nil)) }
        return statuses
    }

    private func status(of thread: AgentThread) -> AgentLiveStatus {
        var status = AgentLiveStatus(agent: thread.agentID, turn: thread.turn, stopping: thread.isStopping)
        let turnID = thread.turn?.id
        let own = items.filter { turnID != nil && $0.turn?.id == turnID }
        status.cards = items.filter { $0.author == thread.agentID && $0.kind == .permission && $0.status == .running
            && $0.permission != nil && $0.permission?.kind != .blocked }.map(\.id)
        // Interrupted by the user: back to dots until the new turn starts.
        guard thread.pendingHuman == nil else { return status }
        if let active = thread.activeItem, let item = own.last(where: { $0.id == active }), item.kind == .assistant,
           item.narration == false, !item.isPass, !item.text.isEmpty {
            status.speaking = true
        }
        // The latest step since the last message shown.
        let lastMessage = own.lastIndex { $0.kind == .assistant && $0.narration == false && !$0.isPass }
        let steps = own[(lastMessage.map { $0 + 1 } ?? 0)...].filter { $0.kind == .tool }
        status.headline = steps.reversed().lazy.compactMap(AgentTranscript.headline(of:)).first
        return status
    }

    /// The turn `item` belongs to, for its details.
    func activity(containing item: UUID) -> AgentTurnActivity? {
        AgentTurnActivity.turns(items).first { $0.itemIDs.contains(item) }
    }

    /// `thread`'s running turn so far.
    func liveActivity(of thread: AgentThread) -> AgentTurnActivity? {
        guard let turn = thread.turn else { return nil }
        return AgentTurnActivity.turns(items).first { $0.id == turn.id }
            ?? AgentTurnActivity(id: turn.id, author: thread.agentID, started: turn.started, steps: [], files: [], itemIDs: [])
    }

    /// The latest finished turn by `author` (nil: the generic assistant) with any steps.
    func lastActivity(of author: UUID?) -> AgentTurnActivity? {
        let running = threadFor(author: author).turn?.id
        return AgentTurnActivity.turns(items).last { $0.author == author && $0.id != running }
    }
}
