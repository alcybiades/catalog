import Foundation

/// What an interchange export changed on the way out, or couldn't carry.
/// Shown in the handoff sheet and returned to the agent, so nothing is
/// dropped silently.
struct InterchangeReport: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// Written in another form that looks or sounds the same (or close).
        case approximated
        /// Not written: the format (or the other app) has no place for it.
        case dropped
        /// Worth knowing, nothing lost.
        case note
    }

    struct Item: Equatable, Sendable {
        var kind: Kind
        var message: String
    }

    private(set) var items: [Item] = []

    mutating func add(_ kind: Kind, _ message: String) {
        let item = Item(kind: kind, message: message)
        if !items.contains(item) { items.append(item) }
    }

    func items(_ kind: Kind) -> [Item] { items.filter { $0.kind == kind } }

    /// One line per item, `kind: message`, losses first.
    var lines: [String] {
        let order: [Kind] = [.dropped, .approximated, .note]
        return order.flatMap { kind in items(kind).map { "\(kind.rawValue): \($0.message)" } }
    }
}

/// `count` and a noun, pluralised the simple way: "1 clip", "3 clips".
func countNoun(_ count: Int, _ noun: String, _ plural: String? = nil) -> String {
    "\(count) " + (count == 1 ? noun : plural ?? noun + "s")
}
