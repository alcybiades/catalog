import SwiftUI
import AppKit

/// What an agent did, on demand: opened from its status row while it works
/// (with Stop), or from its avatar or "Show Work" on a finished message.
/// The only place the transcript's technical detail lives: each step's
/// exact command or input sits behind its own disclosure.
struct AgentWorkDetails: View {
    let activity: AgentTurnActivity
    let profile: AgentProfile?
    let name: String
    /// The thread, while its turn runs (nil for a finished turn).
    let live: AgentThread?
    let headline: String?
    let openFile: (URL) -> Void
    let stop: () -> Void

    @State private var expanded: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)
            Rectangle().fill(WikiTheme.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let live {
                        // Now: what the status row says, with its step's spinner.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            ProgressView().controlSize(.mini).frame(width: 14)
                            Text((live.isStopping ? "Stopping" : headline ?? "Thinking") + "…")
                                .font(WikiTheme.interface(size: 12.5, weight: .medium))
                                .foregroundStyle(WikiTheme.foreground)
                                .lineLimit(2)
                        }
                    }
                    if !activity.files.isEmpty, live == nil { files }
                    steps
                    if let reasoning = live?.reasoning?.trimmingCharacters(in: .whitespacesAndNewlines), !reasoning.isEmpty {
                        section("Thinking") {
                            Text(reasoning.count > 600 ? "…" + reasoning.suffix(600) : reasoning)
                                .font(WikiTheme.interface(size: 11.5))
                                .foregroundStyle(WikiTheme.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 320)
        .frame(maxHeight: 440)
        .fixedSize(horizontal: false, vertical: true)
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if activity.author == nil {
                // The generic assistant has no face of its own.
                Image(systemName: "sparkle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WikiTheme.secondary)
                    .frame(width: 28, height: 28)
                    .background(WikiTheme.wash.opacity(0.09), in: Circle())
            } else {
                AgentFace(profile: profile, size: 28)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(WikiTheme.interface(size: 13, weight: .semibold))
                    .foregroundStyle(WikiTheme.heading)
                    .lineLimit(1)
                    .truncationMode(.tail)
                elapsed
                    .font(WikiTheme.interface(size: 11).monospacedDigit())
                    .foregroundStyle(WikiTheme.dim)
            }
            Spacer(minLength: 8)
            if let live {
                Button(live.isStopping ? "Stopping…" : "Stop", action: stop)
                    .buttonStyle(.glassPill)
                    .font(WikiTheme.interface(size: 12, weight: .medium))
                    .disabled(live.isStopping)
                    .help("Stop \(name)")
            }
        }
    }

    /// m:ss, ticking while the turn runs.
    @ViewBuilder
    private var elapsed: some View {
        if live != nil, let started = activity.started {
            SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Working · " + Self.clock(context.date.timeIntervalSince(started)))
            }
        } else if let duration = activity.duration {
            Text("Worked for " + Self.clock(duration))
        } else {
            Text(activity.steps.isEmpty ? "Answered" : "Finished")
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var files: some View {
        section(activity.files.count == 1 ? "Changed 1 file" : "Changed \(activity.files.count) files") {
            ForEach(activity.files, id: \.self) { url in
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11))
                        .foregroundStyle(WikiTheme.dim)
                        .frame(width: 14)
                    Text(url.lastPathComponent)
                        .font(WikiTheme.interface(size: 12))
                        .foregroundStyle(WikiTheme.foreground)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    openButton(url)
                }
            }
        }
    }

    @ViewBuilder
    private var steps: some View {
        // While it works, the running step is the line above.
        let shown = live == nil ? activity.steps : activity.steps.filter { $0.status != .running }
        if live == nil || !shown.isEmpty {
            section(live == nil ? "Steps" : "Steps so far") {
                if shown.isEmpty {
                    Text("No tools were used for this reply.")
                        .font(WikiTheme.interface(size: 12))
                        .foregroundStyle(WikiTheme.dim)
                }
                ForEach(shown) { step in stepRow(step) }
            }
        }
    }

    @ViewBuilder
    private func stepRow(_ step: AgentStep) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                stepIcon(step)
                    .frame(width: 14)
                Text(step.title)
                    .font(WikiTheme.interface(size: 12))
                    .italic(step.kind == .note)
                    .foregroundStyle(step.kind == .note ? WikiTheme.secondary : WikiTheme.foreground)
                    .lineLimit(step.kind == .note ? 3 : 2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let url = step.url { openButton(url) }
                if step.technical != nil {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            if expanded.contains(step.id) { expanded.remove(step.id) } else { expanded.insert(step.id) }
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(WikiTheme.dim)
                            .rotationEffect(.degrees(expanded.contains(step.id) ? 90 : 0))
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded.contains(step.id) ? "Hide details" : "Show details")
                    .accessibilityLabel(expanded.contains(step.id) ? "Hide details" : "Show details")
                }
            }
            if expanded.contains(step.id), let technical = step.technical {
                ScrollView {
                    Text(technical)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WikiTheme.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 140)
                .fixedSize(horizontal: false, vertical: true)
                .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.leading, 22)
                .transition(.opacity)
            }
            if !step.media.isEmpty {
                AgentMediaStrip(media: step.media, open: { _ in })
                    .frame(maxHeight: 80)
                    .padding(.leading, 22)
            }
        }
    }

    @ViewBuilder
    private func stepIcon(_ step: AgentStep) -> some View {
        switch (step.kind, step.status) {
        case (.note, _):
            Image(systemName: "text.quote").font(.system(size: 10)).foregroundStyle(WikiTheme.dim)
        case (_, .running):
            ProgressView().controlSize(.mini)
        case (_, .failed):
            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(WikiTheme.dim)
        case (_, .done):
            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(WikiTheme.secondary)
        }
    }

    private func openButton(_ url: URL) -> some View {
        Button("Open") { openFile(url) }
            .buttonStyle(.plain)
            .font(WikiTheme.interface(size: 11.5, weight: .semibold))
            .foregroundStyle(WikiTheme.link)
            .help(url.lastPathComponent)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased())
                .font(WikiTheme.interface(size: 10, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(WikiTheme.dim)
            content()
        }
    }
}
