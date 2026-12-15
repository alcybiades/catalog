import SwiftUI
import UIKit

/// Two full-screen pages that page horizontally, like Snapchat's camera and
/// chats. It's a `UIPageViewController` with one hosting controller per
/// section, so each section's NavigationStack is a properly contained view
/// controller (bar margins, swipe-back, safe areas behave as in any app;
/// SwiftUI's own paging containers lose the bar's layout margins) and
/// both sections stay alive across switches.
///
/// Gesture rule: the pager only takes horizontal swipes while the visible
/// section is at its root (`pagingEnabled`). Once a section has pushed a
/// screen, horizontal drags belong to that screen: the system swipe-back
/// gesture, wide tables that scroll sideways, a zoomed image. The glass
/// indicator (shown at the roots) switches sections by tap as well.
struct SectionPager<Agents: View, Files: View>: UIViewControllerRepresentable {
    @Binding var section: AppSection
    var pagingEnabled: Bool
    @ViewBuilder var agents: Agents
    @ViewBuilder var files: Files

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        pager.view.backgroundColor = .clear
        let coordinator = context.coordinator
        coordinator.pages = [
            .agents: Self.host(AnyView(agents)),
            .files: Self.host(AnyView(files)),
        ]
        coordinator.onSettle = { settled in
            if section != settled { section = settled }
        }
        pager.delegate = coordinator
        pager.setViewControllers([coordinator.pages[section]!], direction: .forward, animated: false)
        coordinator.shown = section
        pager.view.accessibilityIdentifier = "pager"
        return pager
    }

    private static func host(_ view: AnyView) -> UIHostingController<AnyView> {
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .clear
        return host
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.pages[.agents]?.rootView = AnyView(agents)
        coordinator.pages[.files]?.rootView = AnyView(files)
        coordinator.onSettle = { settled in
            if section != settled { section = settled }
        }
        // No data source, no swipe: how paging is turned off.
        pager.dataSource = pagingEnabled ? coordinator : nil
        if coordinator.shown != section, let page = coordinator.pages[section] {
            let forward = section == .files
            coordinator.shown = section
            pager.setViewControllers([page], direction: forward ? .forward : .reverse, animated: !context.transaction.disablesAnimations)
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var pages: [AppSection: UIHostingController<AnyView>] = [:]
        var shown: AppSection = .agents
        var onSettle: ((AppSection) -> Void)?

        private func section(of controller: UIViewController) -> AppSection? {
            pages.first { $0.value === controller }?.key
        }

        func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
            section(of: controller) == .files ? pages[.agents] : nil
        }

        func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
            section(of: controller) == .agents ? pages[.files] : nil
        }

        func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let current = pager.viewControllers?.first, let settled = section(of: current) else { return }
            shown = settled
            onSettle?(settled)
        }
    }
}

/// The small glass capsule at the bottom of each section's root: "Agents ·
/// Files", the current one highlighted. Tapping a label switches sections.
struct SectionIndicator: View {
    @Binding var section: AppSection
    @Environment(\.theme) private var theme
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AppSection.allCases) { item in
                Button {
                    withAnimation(.smooth(duration: 0.3)) { section = item }
                } label: {
                    Label(item.title, systemImage: item.symbol)
                        .labelStyle(.titleAndIcon)
                        .font(theme.interface(.subheadline, weight: section == item ? .semibold : .regular))
                        .foregroundStyle(section == item ? theme.foreground : theme.secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background {
                            if section == item {
                                Capsule().fill(theme.wash.opacity(theme.palette.isDark ? 0.14 : 0.08))
                                    .matchedGeometryEffect(id: "selection", in: highlight)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("section.\(item.rawValue)")
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
        }
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}
