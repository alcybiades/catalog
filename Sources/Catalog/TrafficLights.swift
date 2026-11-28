import AppKit

/// The native close, minimize and zoom buttons of an editor window, kept on
/// the tab row's centerline. The window has no visible title bar, so AppKit
/// would otherwise center them on its (taller, empty) toolbar. Their native
/// horizontal position is kept; Catalog's own top-left controls start
/// `leadingInset` from the window's edge, just past them.
///
/// In full screen macOS hides the buttons in the menu bar's reveal, so the
/// inset falls back to the plain corner padding there.
final class TrafficLights: NSObject {
    /// From the zoom button's edge to the next control's frame: the sidebar
    /// toggle's glyph then sits where Finder's and Notes' do.
    static let gap: CGFloat = 12
    /// The tab row's centerline, from the window's top edge.
    static let centerFromTop: CGFloat = TabBarView.cornerPadding + 31 / 2

    /// The inset changed: entering or leaving full screen.
    var onChange: (() -> Void)?
    private weak var window: NSWindow?
    private var fullScreen = false
    private var placing = false
    private var observers: [NSObjectProtocol] = []
    private var titleObservation: NSKeyValueObservation?

    init(window: NSWindow) {
        self.window = window
        super.init()
        fullScreen = window.styleMask.contains(.fullScreen)
        let center = NotificationCenter.default
        for button in buttons {
            button.isHidden = false
            // AppKit re-lays the buttons out on resize, key changes and
            // full-screen exits; put them back each time it does.
            button.postsFrameChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: nil) {
                [weak self] _ in self?.place()
            })
        }
        // Shift as the transition starts, so nothing waits on a gap; the
        // finished transition then confirms (or, if it failed, undoes) it.
        let transitions: [(Notification.Name, Bool?)] = [
            (NSWindow.willEnterFullScreenNotification, true), (NSWindow.willExitFullScreenNotification, false),
            (NSWindow.didEnterFullScreenNotification, nil), (NSWindow.didExitFullScreenNotification, nil),
        ]
        for (name, entering) in transitions {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                guard let self, let window else { return }
                let fullScreen = entering ?? window.styleMask.contains(.fullScreen)
                if self.fullScreen != fullScreen { self.fullScreen = fullScreen; self.onChange?() }
                self.place()
            })
        }
        // Not every titlebar relayout moves a button with a frame notification:
        // a new title quietly puts the zoom button back. Check after title
        // changes and after each event; it's a few comparisons when in place.
        titleObservation = window.observe(\.title) { [weak self] _, _ in self?.place() }
        for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didUpdateNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.place() })
        }
        place()
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    var buttons: [NSButton] {
        [.closeButton, .miniaturizeButton, .zoomButton].compactMap { window?.standardWindowButton($0) }
    }

    /// Where the window's own top-left controls begin, from its left edge.
    var leadingInset: CGFloat {
        guard !fullScreen, let zoom = window?.standardWindowButton(.zoomButton), zoom.superview != nil else {
            return TabBarView.cornerPadding
        }
        return (zoom.convert(zoom.bounds, to: nil).maxX + Self.gap).rounded()
    }

    /// Centers each button vertically on the tab row, leaving its x alone.
    func place() {
        guard !placing, !fullScreen, let window, let content = window.contentView else { return }
        placing = true
        defer { placing = false }
        let scale = window.backingScaleFactor
        let centerY = content.convert(NSPoint(x: 0, y: content.bounds.height - Self.centerFromTop), to: nil).y
        for button in buttons {
            guard let superview = button.superview else { continue }
            let center = superview.convert(NSPoint(x: 0, y: centerY), from: nil).y
            let y = ((center - button.frame.height / 2) * scale).rounded() / scale
            if abs(button.frame.minY - y) > 0.5 { button.setFrameOrigin(NSPoint(x: button.frame.minX, y: y)) }
        }
    }
}
