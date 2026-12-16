import SwiftUI
import AppKit

/// A working agent in the transcript: the typing dots beside its avatar
/// (drawn by the row's gutter) and a short, dim caption saying what it's
/// doing. Deliberately slight: no box or border, one line, a fixed height,
/// so it never moves what's around it.
struct AgentStatusRow: View {
    let status: AgentLiveStatus
    /// The agent's name, shown in the caption when the row starts a run
    /// (nil for the generic assistant, or when it continues the agent's messages).
    let name: String?

    static let height: CGFloat = 24

    var body: some View {
        HStack(spacing: 7) {
            AgentTypingDots()
            AgentStatusCaption(name: name, headline: status.stopping ? "Stopping" : status.headline)
        }
        .frame(height: Self.height, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(name: name, headline: status.stopping ? "Stopping" : status.headline))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows what it's doing")
        .modifier(StatusAnnouncer(text: Self.spoken(name: name, headline: status.headline)))
    }

    /// "Lorekeeper is reading Hero.md"; "Lorekeeper is working".
    static func spoken(name: String?, headline: String?) -> String {
        let subject = name ?? "The assistant"
        guard let headline, let first = headline.first else { return subject + " is working" }
        // "Krea · Generate image" isn't a participle: say it as it is.
        guard headline.split(separator: " ").first?.hasSuffix("ing") == true else { return "\(subject): \(headline)" }
        return "\(subject) is " + first.lowercased() + headline.dropFirst()
    }
}

/// Three or more agents at work: their faces, the dots, and a caption that
/// follows whichever agent changed most recently (each held a few seconds).
struct AgentCrowdRow: View {
    let statuses: [AgentLiveStatus]
    let profiles: [AgentProfile]
    let name: (UUID?) -> String

    /// The agent the caption follows, and since when.
    @State private var followed: String?
    @State private var since = Date.distantPast
    @State private var pending: DispatchWorkItem?

    static let hold: TimeInterval = 3

    private var current: AgentLiveStatus? {
        statuses.first { $0.id == followed } ?? statuses.last { $0.headline != nil } ?? statuses.first
    }

    private var count: String { "\(statuses.count) agents are working" }

    /// The faces say how many; the caption follows one of them.
    private var followedLine: (name: String?, headline: String?) {
        guard let current, let headline = current.stopping ? "Stopping" : current.headline else { return (nil, nil) }
        return (name(current.agent), headline)
    }

    var body: some View {
        HStack(spacing: 7) {
            AgentAvatarStack(profiles: profiles, size: 16, ring: WikiTheme.sidebarFill)
            AgentTypingDots()
            if followedLine.headline == nil {
                AgentStatusCaption(name: nil, headline: nil, text: count + "…")
            } else {
                AgentStatusCaption(name: followedLine.name, headline: followedLine.headline)
            }
        }
        .frame(height: AgentStatusRow.height, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count + (followedLine.headline == nil ? "" : ". " + AgentStatusRow.spoken(name: followedLine.name, headline: followedLine.headline)))
        .accessibilityAddTraits(.isButton)
        .onChange(of: statuses.map { "\($0.id)|\($0.headline ?? "")" }) { old, new in
            // Follow the agent whose line changed last, holding each a few seconds.
            guard let changed = new.first(where: { !old.contains($0) })?.split(separator: "|").first.map(String.init) else { return }
            let wait = Self.hold - Date().timeIntervalSince(since)
            pending?.cancel()
            let follow = DispatchWorkItem { followed = changed; since = Date() }
            pending = follow
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait), execute: follow)
        }
    }
}

/// The typing indicator: three dots that pulse, like Messages, in a soft
/// bubble no stronger than the transcript's own washes.
struct AgentTypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(WikiTheme.secondary)
            .symbolEffect(.variableColor.iterative.dimInactiveLayers.nonReversing, options: .repeating, isActive: !reduceMotion)
            .frame(width: 34, height: 20)
            .background(WikiTheme.wash.opacity(0.07), in: Capsule())
            .accessibilityHidden(true)
    }
}

/// The status caption: small and dim, one line, the tail truncated. A new
/// headline waits until the last has shown for a moment, then cross-fades
/// (a plain fade with Reduce Motion). No shimmer: the dots are the only
/// thing that moves, so a working chat costs little to draw.
struct AgentStatusCaption: View {
    let name: String?
    let headline: String?
    var text: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: String?
    @State private var swapped = Date.distantPast
    @State private var pending: DispatchWorkItem?

    /// The shortest time a headline stays before the next replaces it.
    static let minimumShow: TimeInterval = 0.8

    private var target: String? { text ?? headline.map { $0 + "…" } }

    var body: some View {
        HStack(spacing: 5) {
            if let name {
                Text(name)
                    .font(WikiTheme.interface(size: 11.5, weight: .medium))
                    .foregroundStyle(WikiTheme.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            if let shown {
                Text(shown)
                    .font(WikiTheme.interface(size: 11.5))
                    // Dim is too faint over glass; secondary, a touch lighter, still reads as minor.
                    .foregroundStyle(WikiTheme.secondary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .id(shown)
                    .transition(.opacity)
            }
        }
        .onAppear { shown = target; swapped = Date() }
        .onChange(of: target) { _, new in
            pending?.cancel()
            let wait = Self.minimumShow - Date().timeIntervalSince(swapped)
            let swap = DispatchWorkItem {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) { shown = new }
                swapped = Date()
            }
            pending = swap
            if wait <= 0 { swap.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: swap) }
        }
    }
}

/// Announces a status to VoiceOver when it changes, at most every ten seconds.
private struct StatusAnnouncer: ViewModifier {
    let text: String
    @State private var last = Date.distantPast

    func body(content: Content) -> some View {
        content.onChange(of: text) { _, new in
            guard Date().timeIntervalSince(last) >= 10 else { return }
            last = Date()
            AccessibilityNotification.Announcement(new).post()
        }
    }
}
