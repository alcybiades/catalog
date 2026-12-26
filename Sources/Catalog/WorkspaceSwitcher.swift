import AppKit
import Combine
import SwiftUI

// The workspace switcher at the top of the sidebar, its popover, the
// workspace editor sheet, and the Go ▸ Workspace menu (docs/workspaces.md).

extension WorkspaceGroup {
    var nsColor: NSColor { Self.nsColor(color) }
    static func nsColor(_ key: String) -> NSColor {
        let hex = colors.first { $0.key == key }?.hex ?? colors[0].hex
        return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                       blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// How Local (a window with no workspace: a plain folder, or none) shows in
/// the switcher and Go ▸ Workspace. Always there; not editable.
enum LocalMode {
    static let name = "Local"
    static let symbol = "laptopcomputer"
    static let color = "gray"
}

/// The sidebar's workspace button: the workspace's badge and name (or
/// Local's), and the up-down chevron that says it switches. Lightweight,
/// like Notion's.
final class WorkspaceSwitcherButton: NSControl {
    /// The workspace shown, or nil for Local.
    private(set) var workspace: WorkspaceGroup?
    /// What the button reads: the workspace's name, or "Local".
    var title: String { workspace?.name ?? LocalMode.name }
    private var shown = false
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    /// Shown by the chevron while the workspace's sync has something to say.
    private var syncSymbol: String? { didSet { if syncSymbol != oldValue { needsDisplay = true } } }
    private var syncUpdates: AnyCancellable?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel("Workspace")
        syncUpdates = CloudStore.shared.$folders
            .map { folders in
                Publishers.MergeMany(folders.map { id, folder in folder.$status.map { (id, $0) } }).map { _ in () }.prepend(())
            }
            .switchToLatest().receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.showSync() }
    }

    /// Quiet while all is well.
    private func showSync() {
        let status = workspace.flatMap { CloudStore.shared.folders[$0.id]?.status }
        syncSymbol = switch status {
        case nil, .upToDate, .checking, .waiting: nil
        case .uploading, .downloading: "arrow.triangle.2.circlepath"
        case .offline: "icloud.slash"
        default: "exclamationmark.icloud"
        }
        toolTip = "Switch workspace (\(title))" + (status.map { "\n" + $0.text } ?? "")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `workspace`, or Local when nil.
    func show(_ workspace: WorkspaceGroup?) {
        guard !shown || workspace != self.workspace else { return }
        shown = true
        self.workspace = workspace
        showSync()
        setAccessibilityValue(title)
        needsDisplay = true
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { sendAction(action, to: target) }
    override func accessibilityPerformPress() -> Bool { sendAction(action, to: target) }

    override func draw(_ dirtyRect: NSRect) {
        guard shown else { return }
        if hovering {
            Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.10 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        // The badge: the workspace's colour with its symbol in white.
        let badge = NSRect(x: 6, y: bounds.midY - 10, width: 20, height: 20)
        (workspace?.nsColor ?? WorkspaceGroup.nsColor(LocalMode.color)).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 5.5, yRadius: 5.5).fill()
        let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        if let symbol = NSImage(systemSymbolName: workspace?.symbol ?? LocalMode.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfiguration) {
            let size = symbol.size
            symbol.draw(in: NSRect(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2, width: size.width, height: size.height))
        }
        let chevronConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(.init(paletteColors: [Theme.secondary]))
        var nameRight = bounds.maxX - 8
        if let chevron = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(chevronConfiguration) {
            let size = chevron.size
            let rect = NSRect(x: bounds.maxX - 10 - size.width, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            chevron.draw(in: rect)
            nameRight = rect.minX - 6
            if let syncSymbol, let sync = NSImage(systemSymbolName: syncSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                    .applying(.init(paletteColors: [syncSymbol == "exclamationmark.icloud" ? Theme.palette.danger : Theme.secondary]))) {
                let size = sync.size
                let place = NSRect(x: nameRight - size.width, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
                sync.draw(in: place)
                nameRight = place.minX - 6
            }
        }
        let base = Theme.interfaceFont(size: 13.5)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let name = NSAttributedString(string: title, attributes: [
            .font: NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask),
            .foregroundColor: Theme.foreground.withAlphaComponent(0.9),
            .paragraphStyle: paragraph,
        ])
        let height = ceil(name.size().height)
        name.draw(in: NSRect(x: badge.maxX + 8, y: bounds.midY - height / 2, width: max(0, nameRight - badge.maxX - 8), height: height))
    }
}

// MARK: - The switcher popover

/// What the switcher's rows and buttons ask the window to do.
struct WorkspaceSwitcherActions {
    var choose: (UUID) -> Void
    var chooseLocal: () -> Void
    var create: () -> Void
    var edit: (UUID) -> Void
    var move: (UUID, Int) -> Void
    var delete: (UUID) -> Void
    /// Nil when this build has no Catalog Cloud.
    var cloud: (() -> Void)?
}

struct WorkspaceBadge: View {
    let symbol: String
    let color: String
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(Color(nsColor: WorkspaceGroup.nsColor(color)))
            .frame(width: size, height: size)
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white))
    }
}

/// The popover's list: Local first (always there, not editable), then every
/// workspace (the window's one checked, each with its shortcut), then New
/// Workspace…, and for a workspace Edit Workspace….
struct WorkspaceSwitcherMenu: View {
    let workspaces: [WorkspaceGroup]
    /// The window's workspace, or nil when it is Local.
    let current: UUID?
    /// A Local window's open folder, by name.
    var localFolder: String? = nil
    let actions: WorkspaceSwitcherActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SwitcherRow(action: actions.chooseLocal) {
                WorkspaceBadge(symbol: LocalMode.symbol, color: LocalMode.color)
                entryTitle(LocalMode.name, detail: localFolder ?? "Any folder, no workspace")
                Spacer(minLength: 6)
                shortcut("⌃⌘0")
                checkmark(current == nil)
            }
            .accessibilityAddTraits(current == nil ? .isSelected : [])
            if !workspaces.isEmpty {
                Text("Workspaces")
                    .font(WikiTheme.interface(size: 11, weight: .semibold))
                    .foregroundStyle(WikiTheme.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
            }
            ForEach(Array(workspaces.enumerated()), id: \.element.id) { index, workspace in
                SwitcherRow(action: { actions.choose(workspace.id) }) {
                    WorkspaceBadge(symbol: workspace.symbol, color: workspace.color)
                    entryTitle(workspace.name, detail: CloudStore.shared.folders[workspace.id].map(\.status).flatMap { $0 == .upToDate ? nil : $0.text }
                               ?? (workspace.root as NSString).abbreviatingWithTildeInPath)
                    Spacer(minLength: 6)
                    if workspace.cloud != nil {
                        Image(systemName: "icloud").font(.system(size: 11)).foregroundStyle(WikiTheme.secondary).accessibilityLabel("Syncs")
                    }
                    if index < 9 { shortcut("⌃⌘\(index + 1)") }
                    checkmark(workspace.id == current)
                }
                .accessibilityAddTraits(workspace.id == current ? .isSelected : [])
                .contextMenu {
                    Button("Edit Workspace…") { actions.edit(workspace.id) }
                    Button("Move Up") { actions.move(workspace.id, index - 1) }.disabled(index == 0)
                    Button("Move Down") { actions.move(workspace.id, index + 1) }.disabled(index == workspaces.count - 1)
                    Divider()
                    Button("Delete Workspace…") { actions.delete(workspace.id) }
                }
            }
            Rectangle().fill(WikiTheme.hairline).frame(height: 1)
                .padding(.vertical, 5)
                .padding(.horizontal, 6)
            footer("plus", "New Workspace…", actions.create)
            if let current {
                footer("slider.horizontal.3", "Edit Workspace…") { actions.edit(current) }
            }
            if let cloud = actions.cloud { footer("icloud", "Catalog Cloud…", cloud) }
        }
        .padding(6)
        .frame(width: 280)
        .background(WikiTheme.background.ignoresSafeArea())
        .tint(WikiTheme.foreground)
    }

    private func entryTitle(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(WikiTheme.interface(size: 13, weight: .medium))
                .foregroundStyle(WikiTheme.foreground)
                .lineLimit(1)
            Text(detail)
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func shortcut(_ keys: String) -> some View {
        Text(keys)
            .font(WikiTheme.interface(size: 11))
            .foregroundStyle(WikiTheme.secondary.opacity(0.8))
    }

    private func checkmark(_ on: Bool) -> some View {
        Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(WikiTheme.foreground)
            .opacity(on ? 1 : 0)
    }

    private func footer(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        SwitcherRow(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WikiTheme.secondary)
                .frame(width: 22, height: 22)
            Text(title)
                .font(WikiTheme.interface(size: 13))
                .foregroundStyle(WikiTheme.foreground)
            Spacer(minLength: 0)
        }
    }
}

private struct SwitcherRow<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) { label() }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(hovering ? WikiTheme.wash.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Editing a workspace

/// Name, icon and colour of a new or existing workspace (its folder shown),
/// plus Delete.
struct WorkspaceEditorSheet: View {
    let title: String
    /// The workspace's root folder.
    let folder: String
    @State var name: String
    @State var symbol: String
    @State var color: String
    let save: (String, String, String) -> Void
    let delete: (() -> Void)?
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                WorkspaceBadge(symbol: symbol, color: color, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(WikiTheme.interface(size: 15, weight: .semibold))
                        .foregroundStyle(WikiTheme.foreground)
                    Label((folder as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .font(WikiTheme.interface(size: 11))
                        .foregroundStyle(WikiTheme.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(folder)
                }
            }
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(commit)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 8), alignment: .leading, spacing: 6) {
                ForEach(WorkspaceGroup.symbols, id: \.self) { candidate in
                    Button { symbol = candidate } label: {
                        Image(systemName: candidate)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(candidate == symbol ? Color.white : WikiTheme.foreground)
                            .frame(width: 30, height: 26)
                            .background(candidate == symbol ? Color(nsColor: WorkspaceGroup.nsColor(color)) : WikiTheme.wash.opacity(0.07),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(candidate)
                }
            }
            HStack(spacing: 8) {
                ForEach(WorkspaceGroup.colors.map(\.key), id: \.self) { key in
                    Button { color = key } label: {
                        Circle()
                            .fill(Color(nsColor: WorkspaceGroup.nsColor(key)))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(WikiTheme.foreground, lineWidth: key == color ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(key)
                }
            }
            HStack {
                if let delete {
                    Button("Delete Workspace…", role: .destructive, action: delete)
                }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save", action: commit).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 340)
        .background(WikiTheme.background.ignoresSafeArea())
    }

    private func commit() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        save(name, symbol, color)
    }
}

// MARK: - Go ▸ Workspace

/// Go ▸ Workspace: Local (⌃⌘0), then one item per workspace (⌃⌘1…9), kept
/// current as workspaces change so the shortcuts always match the list.
@MainActor
final class WorkspaceMenu: NSObject {
    static let shared = WorkspaceMenu()
    let menu = NSMenu(title: "Workspace")

    func makeItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Workspace", action: nil, keyEquivalent: "")
        item.submenu = menu
        rebuild()
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: WorkspaceGroupStore.didChange, object: nil)
        return item
    }

    @objc private func rebuild() {
        menu.removeAllItems()
        let local = menu.addItem(withTitle: LocalMode.name, action: #selector(EditorWindowController.switchToLocal(_:)), keyEquivalent: "0")
        local.keyEquivalentModifierMask = [.control, .command]
        local.image = NSImage(systemSymbolName: LocalMode.symbol, accessibilityDescription: nil)
        for (index, workspace) in WorkspaceGroupStore.shared.workspaces.enumerated() {
            let item = menu.addItem(withTitle: workspace.name, action: #selector(EditorWindowController.switchWorkspace(_:)),
                                    keyEquivalent: index < 9 ? "\(index + 1)" : "")
            item.keyEquivalentModifierMask = [.control, .command]
            item.representedObject = workspace.id
            item.image = NSImage(systemSymbolName: workspace.symbol, accessibilityDescription: nil)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "New Workspace…", action: #selector(EditorWindowController.newWorkspace(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Edit Workspace…", action: #selector(EditorWindowController.editWorkspace(_:)), keyEquivalent: "")    }
}
