import AppKit

/// The sidebar's lower-left corner: the folder icon opens the folder in
/// Finder, and its path, clicked, copies to the clipboard and says so.
/// See `docs/sidebar-finder.md`.
final class SidebarPathFooter: NSView {
    static let copiedTitle = "Path copied to clipboard"
    /// How long the confirmation stands in for the path.
    static let confirmationDuration: TimeInterval = 1.6

    let folderButton = SidebarFooterButton()
    let pathButton = SidebarFooterButton()
    /// Replaced in tests, which leave the clipboard and Finder alone.
    var pasteboard = NSPasteboard.general
    var openInFinder: (URL) -> Bool = { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: $0.path) }
    private var confirmation: DispatchWorkItem?

    var url: URL? {
        didSet {
            guard url != oldValue else { return }
            endConfirmation()
            isHidden = url == nil
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        folderButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        folderButton.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        folderButton.imagePosition = .imageOnly
        folderButton.toolTip = "Open in Finder"
        folderButton.setAccessibilityLabel("Open in Finder")
        folderButton.target = self
        folderButton.action = #selector(openFolder)
        pathButton.alignment = .left
        pathButton.lineBreakMode = .byTruncatingHead
        pathButton.setAccessibilityLabel("Copy folder path")
        pathButton.target = self
        pathButton.action = #selector(copyPath)
        addSubview(folderButton)
        addSubview(pathButton)
        refreshStyle()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        // Targets are taller than what they draw, so they're easy to hit.
        folderButton.frame = NSRect(x: 9, y: 3, width: 24, height: 25)
        let width = min(ceil(pathButton.intrinsicContentSize.width), bounds.width - 33)
        pathButton.frame = NSRect(x: 33, y: 3, width: max(0, width), height: 25)
    }

    /// The theme or the interface font changed.
    func refreshStyle() {
        pathButton.font = Theme.interfaceFont(size: 10.5)
        folderButton.refreshTint()
        pathButton.refreshTint()
        needsLayout = true
    }

    @objc private func openFolder() {
        guard let url, openInFinder(url) else { NSSound.beep(); return }
    }

    /// Copies the full path, not the "~" form shown, so it works anywhere.
    @objc private func copyPath() {
        guard let url else { return }
        pasteboard.clearContents()
        guard pasteboard.setString(url.path, forType: .string) else { NSSound.beep(); return }
        confirmation?.cancel()
        show(Self.copiedTitle)
        if let window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: Self.copiedTitle, .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        let end = DispatchWorkItem { [weak self] in self?.endConfirmation() }
        confirmation = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.confirmationDuration, execute: end)
    }

    private func endConfirmation() {
        confirmation?.cancel()
        confirmation = nil
        show(url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "")
        pathButton.toolTip = url.map { "\($0.path)\nClick to copy" }
    }

    private func show(_ title: String) {
        guard pathButton.title != title else { return }
        pathButton.title = title
        needsLayout = true
        SidebarTransition.fadeIn([pathButton])
    }
}

/// A borderless footer button that brightens under the pointer.
final class SidebarFooterButton: NSButton {
    private var hovered = false { didSet { refreshTint() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    func refreshTint() { contentTintColor = hovered ? Theme.foreground : Theme.secondary }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
}
