import SwiftUI
import UIKit
import CatalogCore

/// The composer's mic. Tap to start and tap again to stop; or press and
/// hold to talk and let go to finish; while holding, slide left to cancel.
/// Recording starts on touch-down so the first word isn't lost.
struct MicButton: View {
    let target: DictationTarget
    let controller: DictationController
    let demo: DictationDemo

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var scheme
    @State private var pressStart: Date?
    @State private var wasActiveAtPress = false
    @State private var cancelledByDrag = false
    @State private var demoStarted = false

    private static let holdThreshold: TimeInterval = 0.4
    private static let cancelDistance: CGFloat = -70

    var body: some View {
        @Bindable var controller = controller
        ZStack {
            if controller.isListening {
                Circle()
                    .fill(theme.send.opacity(0.22))
                    .scaleEffect(1 + CGFloat(controller.levels.history.last ?? 0) * 0.45)
                    .animation(.easeOut(duration: 0.1), value: controller.levels.history.last ?? 0)
            }
            Circle()
                .fill(fill)
            glyph
        }
        .frame(width: 36, height: 36)
        .contentShape(Circle())
        .gesture(press)
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { tap() }
        .accessibilityIdentifier("composer.mic")
        .sheet(isPresented: $controller.showVoiceSheet) {
            VoiceModeSheet(target: target, controller: controller)
                .environment(\.theme, theme)
                .preferredColorScheme(theme.colorScheme)
        }
        .sheet(isPresented: $deniedSheet) {
            DictationDeniedView { deniedSheet = false }
                .environment(\.theme, theme)
                .preferredColorScheme(theme.colorScheme)
                .presentationDetents([.height(330)])
        }
        .task { await runDemo() }
    }

    @State private var deniedSheet = false

    private var fill: Color {
        switch controller.phase {
        case .listening, .finishing: theme.send
        case .preparing, .requestingPermission, .cleaning: theme.send.opacity(0.35)
        default: theme.fill
        }
    }

    @ViewBuilder private var glyph: some View {
        switch controller.phase {
        case .listening:
            Image(systemName: "stop.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(theme.sendGlyph)
        case .preparing, .requestingPermission, .finishing, .cleaning:
            ProgressView().controlSize(.small).tint(theme.sendGlyph)
        case .denied:
            Image(systemName: "mic.slash")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(theme.dim)
        default:
            Image(systemName: "mic.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(theme.secondary)
        }
    }

    private var accessibilityLabel: String {
        switch controller.phase {
        case .listening: "Stop dictation"
        case .denied: "Dictation needs microphone access"
        default: "Dictate"
        }
    }

    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if pressStart == nil {
                    pressStart = Date()
                    cancelledByDrag = false
                    wasActiveAtPress = controller.phase.isActive
                    if !wasActiveAtPress { begin(mode: .toggle) }
                }
                guard !wasActiveAtPress, !cancelledByDrag else { return }
                let held = Date().timeIntervalSince(pressStart ?? Date())
                if held > Self.holdThreshold, controller.mode != .hold, controller.phase.isActive {
                    controller.start(target: target, mode: .hold)   // promotes to push-to-talk
                }
                if value.translation.width < Self.cancelDistance, controller.phase.isActive {
                    cancelledByDrag = true
                    controller.cancel()
                }
            }
            .onEnded { _ in
                defer { pressStart = nil }
                guard !cancelledByDrag else { return }
                let held = Date().timeIntervalSince(pressStart ?? Date())
                if wasActiveAtPress {
                    controller.stop()
                } else if held > Self.holdThreshold {
                    controller.stop()
                } else if settingsPreferVoice, controller.phase.isActive {
                    controller.showVoiceSheet = true
                }
            }
    }

    private var settingsPreferVoice: Bool { controller.settings.preferVoiceMode }

    private func tap() {
        if controller.phase.isActive { controller.stop() } else { begin(mode: .toggle) }
    }

    private func begin(mode: DictationController.Mode) {
        if controller.services.forceDenied || (controller.services.needsPermission && DictationPermission.isDenied) {
            deniedSheet = true
            return
        }
        controller.dismissDenied()
        controller.start(target: target, mode: mode)
    }

    private func runDemo() async {
        guard let state = demo.state, !demoStarted else { return }
        demoStarted = true
        try? await Task.sleep(for: .milliseconds(600))
        switch state {
        case .denied:
            deniedSheet = true
        case .recording:
            controller.start(target: target, mode: .toggle)
        case .voice:
            controller.start(target: target, mode: .toggle)
            controller.showVoiceSheet = true
        case .cleaned:
            controller.start(target: target, mode: .toggle)
            try? await Task.sleep(for: .seconds(4))
            controller.stop()
        }
    }
}

/// Above the composer's field while dictating: cancel, the waveform, the
/// time, the words still being recognized (dimmed, in italics, until they
/// settle into the field), "send when I stop", and the voice-mode button.
/// After a cleanup it offers "Revert to raw".
struct DictationStrip: View {
    let target: DictationTarget
    let controller: DictationController
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if controller.phase.isActive {
                activeHeader
                if !controller.volatileText.isEmpty {
                    Text(controller.volatileText)
                        .font(theme.body(.callout).italic())
                        .foregroundStyle(theme.secondary)
                        .lineLimit(3)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                        .accessibilityIdentifier("dictation.volatile")
                }
            } else if let cleanup = controller.cleanup, controller.canRevert(in: target) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(theme.accent)
                    Text(cleanup.showingRaw ? "Showing what you said" : "Cleaned up")
                        .foregroundStyle(theme.secondary)
                    Spacer()
                    Button(cleanup.showingRaw ? "Use Cleaned" : "Revert to Raw") { controller.revertCleanup() }
                        .font(theme.interface(.footnote, weight: .semibold))
                        .accessibilityIdentifier("dictation.revert")
                }
                .font(theme.interface(.footnote))
            } else if case .failed(let message) = controller.phase {
                notice(message, systemImage: "exclamationmark.triangle", color: theme.danger)
            } else if let notice = controller.notice {
                self.notice(notice, systemImage: "info.circle", color: theme.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, hasContent ? 6 : 0)
        .padding(.bottom, hasContent ? 2 : 0)
        .animation(.smooth(duration: 0.2), value: controller.phase)
        .animation(.smooth(duration: 0.2), value: controller.cleanup)
    }

    private var hasContent: Bool {
        controller.phase.isActive || (controller.cleanup != nil && controller.canRevert(in: target)) || controller.phase.isFailure
            || controller.notice != nil
    }

    private var activeHeader: some View {
        HStack(spacing: 10) {
            Button { controller.cancel() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.secondary)
                    .frame(width: 26, height: 26)
                    .background(theme.fill, in: Circle())
            }
            .accessibilityLabel("Cancel dictation")
            .accessibilityIdentifier("dictation.cancel")

            switch controller.phase {
            case .preparing(let progress) where progress > 0 && progress < 1:
                Text("Downloading speech model \(Int(progress * 100))%").foregroundStyle(theme.secondary)
            case .requestingPermission:
                Text("Waiting for permission…").foregroundStyle(theme.secondary)
            case .cleaning:
                Text("Cleaning up…").foregroundStyle(theme.secondary)
            case .finishing:
                Text("Finishing…").foregroundStyle(theme.secondary)
            default:
                Waveform(levels: controller.levels.history, color: theme.send, active: controller.isListening)
                    .frame(height: 22)
                ElapsedTime(start: controller.startedAt)
                    .foregroundStyle(theme.secondary)
            }
            Spacer(minLength: 0)
            if controller.mode == .hold, controller.isListening {
                Text("Release to finish").font(theme.interface(.caption)).foregroundStyle(theme.dim)
            }
            Button { controller.sendOnStop.toggle() } label: {
                Image(systemName: controller.sendOnStop ? "paperplane.fill" : "paperplane")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(controller.sendOnStop ? theme.accent : theme.dim)
                    .frame(width: 28, height: 26)
            }
            .accessibilityLabel(controller.sendOnStop ? "Send when I stop: on" : "Send when I stop: off")
            .accessibilityIdentifier("dictation.sendOnStop")
            Button { controller.showVoiceSheet = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.secondary)
                    .frame(width: 28, height: 26)
            }
            .accessibilityLabel("Voice mode")
            .accessibilityIdentifier("dictation.expand")
        }
        .font(theme.interface(.footnote).monospacedDigit())
    }

    private func notice(_ text: String, systemImage: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(theme.interface(.footnote))
        .foregroundStyle(color)
        .accessibilityIdentifier("dictation.notice")
    }
}

/// Bars for the recent microphone levels, newest on the right.
struct Waveform: View {
    let levels: [Float]
    let color: Color
    var active = true
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2

    var body: some View {
        GeometryReader { geometry in
            let count = max(1, Int((geometry.size.width + spacing) / (barWidth + spacing)))
            let shown = Array(levels.suffix(count))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(color.opacity(active ? 0.9 : 0.4))
                        .frame(width: barWidth, height: max(barWidth, CGFloat(level) * geometry.size.height))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .animation(.linear(duration: 0.08), value: levels)
        }
        .accessibilityHidden(true)
    }
}

struct ElapsedTime: View {
    let start: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = Int(start.map { context.date.timeIntervalSince($0) } ?? 0)
            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
        }
    }
}

/// The large view for long dictation: the whole transcript in the note
/// face, the words still being recognized dimmed after it, a wide
/// waveform, and Cancel, Done and Send.
struct VoiceModeSheet: View {
    let target: DictationTarget
    let controller: DictationController
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { controller.cancel() } label: {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).frame(width: 40, height: 40)
                }
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel("Cancel dictation")
                .accessibilityIdentifier("voice.cancel")
                Spacer()
                VStack(spacing: 2) {
                    Text(title).font(theme.interface(.headline, weight: .semibold))
                    ElapsedTime(start: controller.startedAt).font(theme.interface(.caption).monospacedDigit()).foregroundStyle(theme.secondary)
                }
                Spacer()
                Button { controller.sendOnStop.toggle() } label: {
                    Image(systemName: controller.sendOnStop ? "paperplane.fill" : "paperplane")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(controller.sendOnStop ? theme.accent : theme.secondary)
                        .frame(width: 40, height: 40)
                }
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel(controller.sendOnStop ? "Send when I stop: on" : "Send when I stop: off")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            ScrollViewReader { proxy in
                ScrollView {
                    transcript
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 20)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: controller.sessionText + controller.volatileText) {
                    withAnimation(.smooth(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }

            Waveform(levels: controller.levels.history, color: theme.send, active: controller.isListening, barWidth: 4, spacing: 3)
                .frame(height: 56)
                .padding(.horizontal, 24)

            HStack(spacing: 28) {
                Button("Done") { controller.stop(send: false) }
                    .font(theme.interface(.body, weight: .semibold))
                    .frame(width: 76, height: 48)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .accessibilityIdentifier("voice.done")
                Button { controller.isListening ? controller.stop(send: false) : () } label: {
                    Image(systemName: controller.isListening ? "stop.fill" : "waveform")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(theme.sendGlyph)
                        .frame(width: 76, height: 76)
                        .background(theme.send, in: Circle())
                }
                .accessibilityLabel("Stop")
                .accessibilityIdentifier("voice.stop")
                Button { controller.stop(send: true) } label: {
                    Image(systemName: "arrow.up").font(.system(size: 20, weight: .bold)).frame(width: 76, height: 48)
                }
                .glassEffect(.regular.interactive(), in: Capsule())
                .accessibilityLabel("Stop and send")
                .accessibilityIdentifier("voice.send")
            }
            .padding(.vertical, 22)
        }
        .foregroundStyle(theme.foreground)
        .background { ThemedBackground().ignoresSafeArea() }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(controller.phase.isActive)
    }

    private var title: String {
        switch controller.phase {
        case .listening: "Listening"
        case .preparing: "Getting ready…"
        case .finishing: "Finishing…"
        case .cleaning: "Cleaning up…"
        default: "Dictation"
        }
    }

    private var transcript: some View {
        let committed = controller.sessionText
        let volatile = controller.volatileText
        var text = AttributedString(committed)
        text.foregroundColor = theme.foreground
        if !volatile.isEmpty {
            var tail = AttributedString((committed.isEmpty ? "" : " ") + volatile)
            tail.foregroundColor = theme.secondary
            tail.font = theme.body(.title3).italic()
            text += tail
        }
        return Group {
            if committed.isEmpty && volatile.isEmpty {
                Text("Start talking…").foregroundStyle(theme.dim)
            } else {
                Text(text)
            }
        }
        .font(theme.body(.title3))
        .lineSpacing(5)
        .textSelection(.enabled)
        .accessibilityIdentifier("voice.transcript")
    }
}

/// Shown when the microphone or speech recognition is off for the app.
struct DictationDeniedView: View {
    let dismiss: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "mic.slash.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(theme.secondary)
                .padding(.top, 26)
            Text("Turn On the Microphone")
                .font(theme.interface(.title3, weight: .semibold))
            Text("Dictation needs the microphone and speech recognition. Your voice is turned into text on this iPhone. Allow both for Catalog in Settings.")
                .font(theme.interface(.callout))
                .foregroundStyle(theme.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                dismiss()
            } label: {
                Text("Open Settings").font(theme.interface(.body, weight: .semibold)).foregroundStyle(theme.sendGlyph)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .tint(theme.send)
            .padding(.horizontal, 28)
            .accessibilityIdentifier("dictation.openSettings")
            Button("Not Now", action: dismiss)
                .font(theme.interface(.body))
                .foregroundStyle(theme.secondary)
            Spacer(minLength: 0)
        }
        .foregroundStyle(theme.foreground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The system's glass sheet (the wallpaper's blur shows a seam at this size).
        .accessibilityIdentifier("dictation.denied")
    }
}
