import SwiftUI

struct CloudView: View {
    @ObservedObject var flow: CloudFlow
    @ObservedObject var store: CloudStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            page
                .id(pageID)
                .transition(reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(x: 18)), removal: .opacity))
        }
        .animation(.easeOut(duration: 0.22), value: pageID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 52)
        .ignoresSafeArea()
        .foregroundStyle(WikiTheme.foreground)
        .tint(WikiTheme.send)
    }

    private var pageID: String {
        switch flow.page {
        case .firstSync: "firstSync"
        default: "\(flow.page)"
        }
    }

    @ViewBuilder private var page: some View {
        switch flow.page {
        case .welcome: welcome
        case .signingIn: signingIn
        case .organization: organization
        case .source: source
        case .details: details
        case .firstSync(let id):
            if let folder = store.folders[id], let group = WorkspaceGroupStore.shared.workspace(id) {
                FirstSyncView(flow: flow, folder: folder, group: group)
            } else { CloudHome(flow: flow, store: store) }
        case .home: CloudHome(flow: flow, store: store)
        }
    }

    // MARK: Welcome

    private var welcome: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            CloudEmblem()
            Text("Catalog Cloud").font(WikiTheme.interface(size: 26, weight: .semibold)).padding(.top, 18)
            Text("Keep a workspace the same on all your devices.")
                .font(WikiTheme.interface(size: 14)).foregroundStyle(WikiTheme.secondary).padding(.top, 5)
            VStack(alignment: .leading, spacing: 15) {
                point("folder", "Files stay ordinary files", "You and your agents keep working in real folders on this Mac.")
                point("clock.arrow.circlepath", "Every version is kept", "Edits made in two places are merged, or both are kept.")
                point("laptopcomputer", "Only what you choose", "Everything outside a cloud workspace stays on this Mac.")
            }
            .frame(width: 370, alignment: .leading)
            .padding(.top, 30)
            Spacer(minLength: 0)
            CloudError(text: flow.error).frame(width: 370)
            CloudButton("Continue with Google", style: .primary, width: 240, action: flow.signIn).keyboardShortcut(.defaultAction)
            Text("Catalog works the same without it.")
                .font(WikiTheme.interface(size: 11.5)).foregroundStyle(WikiTheme.secondary).padding(.top, 10)
        }
        .padding(.bottom, 30)
    }

    private func point(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(WikiTheme.send).frame(width: 24, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(WikiTheme.interface(size: 13, weight: .semibold))
                Text(detail).font(WikiTheme.interface(size: 12)).foregroundStyle(WikiTheme.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var signingIn: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.regular)
            Text("Finish signing in with Google").font(WikiTheme.interface(size: 17, weight: .semibold)).padding(.top, 6)
            Text("Catalog continues here when you’re done.").font(WikiTheme.interface(size: 13)).foregroundStyle(WikiTheme.secondary)
            CloudButton("Cancel", action: flow.cancelSignIn).keyboardShortcut(.cancelAction).padding(.top, 8)
        }
        .padding(.bottom, 44)
    }

    // MARK: Organization

    private var organization: some View {
        CloudStep(title: store.account?.organizations.isEmpty == false ? "New organization" : "Create your organization",
                  detail: "Your studio, team, or just you. It holds the workspaces you make.",
                  step: flow.isFirstRun ? 1 : nil, error: flow.error) {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Monogram(name: flow.organizationName, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        let name = flow.organizationName.trimmingCharacters(in: .whitespaces)
                        Text(name.isEmpty ? "Your organization" : name)
                            .font(WikiTheme.interface(size: 16, weight: .semibold)).lineLimit(1)
                            .foregroundStyle(name.isEmpty ? WikiTheme.secondary : WikiTheme.foreground)
                        Text(store.account.map { "Owned by \($0.user.name)" } ?? "").font(WikiTheme.interface(size: 12)).foregroundStyle(WikiTheme.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                CloudField(label: "Name", prompt: "Studio name", text: $flow.organizationName, onSubmit: flow.createOrganization)
            }
        } footer: {
            if flow.canGoHome { CloudButton("Cancel") { flow.go(.home) }.keyboardShortcut(.cancelAction) } else { signOutLink }
            Spacer()
            CloudButton("Continue", style: .primary, busy: flow.isBusy, action: flow.createOrganization)
                .keyboardShortcut(.defaultAction).disabled(!CloudFlow.isUsable(flow.organizationName))
        }
    }

    private var signOutLink: some View {
        Button("Use another account", action: flow.signOut).buttonStyle(.plain)
            .font(WikiTheme.interface(size: 12)).foregroundStyle(WikiTheme.secondary)
            .help(store.account.map { "Signed in as \($0.user.email)" } ?? "")
    }

    // MARK: Workspace

    private var source: some View {
        CloudStep(title: flow.isFirstRun ? "Add your first workspace" : "Add a workspace",
                  detail: "A workspace is one folder that stays in sync, such as a project’s story bible.",
                  step: flow.isFirstRun ? 2 : nil, error: flow.error) {
            ScrollView {
                VStack(spacing: 8) {
                    CloudChoice(symbol: "folder", title: "Use a folder on this Mac", detail: "It stays where it is, and its files are uploaded.", action: flow.chooseFolder)
                    CloudChoice(symbol: "plus.rectangle.on.folder", title: "Start with an empty folder", detail: "Catalog makes one for you to fill.", action: flow.startEmpty)
                    if !flow.localWorkspaces.isEmpty {
                        Text("Workspaces on this Mac").font(WikiTheme.interface(size: 11.5, weight: .semibold)).foregroundStyle(WikiTheme.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12).padding(.leading, 2)
                        ForEach(flow.localWorkspaces) { workspace in
                            CloudChoice(badge: (workspace.symbol, workspace.color), title: workspace.name,
                                        detail: (workspace.root as NSString).abbreviatingWithTildeInPath) { flow.use(workspace) }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        } footer: {
            CloudButton(flow.isFirstRun ? "Later" : "Cancel") { flow.go(.home) }.keyboardShortcut(.cancelAction)
            Spacer()
        }
    }

    private var details: some View {
        CloudStep(title: "Set up the workspace", detail: "The name shows on all your devices. The icon is for this Mac.",
                  step: flow.isFirstRun ? 2 : nil, error: flow.error) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    WorkspaceBadge(symbol: flow.symbol, color: flow.color, size: 46)
                    CloudField(label: nil, prompt: "Workspace name", text: $flow.workspaceName, onSubmit: flow.createWorkspace)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 7), count: 8), alignment: .leading, spacing: 7) {
                    ForEach(WorkspaceGroup.symbols, id: \.self) { symbol in
                        Button { flow.symbol = symbol } label: {
                            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                                .foregroundStyle(symbol == flow.symbol ? .white : WikiTheme.foreground)
                                .frame(width: 34, height: 28)
                                .background(symbol == flow.symbol ? Color(nsColor: WorkspaceGroup.nsColor(flow.color)) : WikiTheme.wash.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain).accessibilityLabel(symbol).accessibilityAddTraits(symbol == flow.symbol ? .isSelected : [])
                    }
                }
                HStack(spacing: 11) {
                    ForEach(WorkspaceGroup.colors.map(\.key), id: \.self) { key in
                        Button { flow.color = key } label: {
                            Circle().fill(Color(nsColor: WorkspaceGroup.nsColor(key))).frame(width: 18, height: 18)
                                .overlay(Circle().strokeBorder(WikiTheme.foreground, lineWidth: key == flow.color ? 1.5 : 0).padding(-3.5))
                        }
                        .buttonStyle(.plain).accessibilityLabel(key).accessibilityAddTraits(key == flow.color ? .isSelected : [])
                    }
                }
                .padding(.leading, 4)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Image(systemName: "folder").foregroundStyle(WikiTheme.secondary)
                        Text(((flow.destination?.path ?? "") as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head)
                            .help(flow.destination?.path ?? "")
                        Spacer(minLength: 8)
                        if flow.isNewFolder { CloudButton("Change…", action: flow.choosePlace) }
                    }
                    .font(WikiTheme.interface(size: 12.5))
                    Group {
                        if flow.isInICloud {
                            Text("This folder is in iCloud Drive, which also syncs it. Two services on one folder can leave duplicates, so a folder outside iCloud is safer.")
                                .foregroundStyle(WikiTheme.danger)
                        } else if flow.isNewFolder {
                            Text("A new folder is made there.")
                        } else if let contents = flow.contents {
                            Text(contents.files == 0 ? "The folder is empty." : "\(contents.files.formatted()) \(contents.files == 1 ? "file" : "files"), \(contents.bytes.formatted(.byteCount(style: .file))), will be uploaded. Hidden files stay on this Mac.")
                        } else { Text("Counting files…") }
                    }
                    .font(WikiTheme.interface(size: 11.5)).foregroundStyle(WikiTheme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        } footer: {
            CloudButton("Back") { flow.go(.source) }.disabled(flow.isBusy)
            Spacer()
            CloudButton("Create Workspace", style: .primary, busy: flow.isBusy, action: flow.createWorkspace)
                .keyboardShortcut(.defaultAction).disabled(!CloudFlow.isUsable(flow.workspaceName) || flow.folder == nil)
        }
    }
}

// MARK: - The first sync

private struct FirstSyncView: View {
    let flow: CloudFlow
    @ObservedObject var folder: FolderSync
    let group: WorkspaceGroup

    private var isDone: Bool { if case .waiting = folder.status { true } else { folder.status == .upToDate } }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            WorkspaceBadge(symbol: group.symbol, color: group.color, size: 72)
                .overlay(alignment: .bottomTrailing) {
                    if isDone {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 25))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color(nsColor: WorkspaceGroup.nsColor("green")))
                            .offset(x: 8, y: 8).transition(.scale.combined(with: .opacity))
                    }
                }
            Text(isDone ? "“\(group.name)” is in sync" : folder.status.needsAttention ? "“\(group.name)” needs a hand" : "Syncing “\(group.name)”")
                .font(WikiTheme.interface(size: 21, weight: .semibold)).multilineTextAlignment(.center).padding(.top, 22)
            Text(isDone ? "Keep working in its folder. Catalog syncs changes while it’s open." : folder.status.text)
                .font(WikiTheme.interface(size: 13)).foregroundStyle(WikiTheme.secondary).monospacedDigit()
                .multilineTextAlignment(.center).padding(.top, 6)
            Group {
                switch folder.status {
                case .uploading(let done, let total) where total > 0, .downloading(let done, let total) where total > 0:
                    ProgressView(value: Double(done), total: Double(total)).frame(width: 280)
                case .checking, .uploading, .downloading: ProgressView().controlSize(.small)
                default: Color.clear
                }
            }
            .frame(height: 20).padding(.top, 18)
            Spacer()
            HStack(spacing: 10) {
                CloudButton("Show All Workspaces") { flow.go(.home) }
                CloudButton("Open Workspace", style: .primary) { flow.open(group.id) }.keyboardShortcut(.defaultAction)
            }
            Text("You can close this window. Syncing carries on.").font(WikiTheme.interface(size: 11.5)).foregroundStyle(WikiTheme.secondary)
                .padding(.top, 12).opacity(isDone ? 0 : 1)
        }
        .animation(.spring(duration: 0.35), value: isDone)
        .padding(.horizontal, 48).padding(.bottom, 26)
    }
}

// MARK: - Home

private struct CloudHome: View {
    @ObservedObject var flow: CloudFlow
    @ObservedObject var store: CloudStore

    var body: some View {
        VStack(spacing: 0) {
            if store.isOffline {
                Label("Catalog can’t reach the server. It keeps trying, and your files stay usable.", systemImage: "wifi.slash")
                    .font(WikiTheme.interface(size: 12)).foregroundStyle(WikiTheme.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .padding(.horizontal, 32).padding(.bottom, 12)
            }
            CloudError(text: flow.error).padding(.horizontal, 32)
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    ForEach(store.account?.organizations ?? []) { organization in section(organization) }
                }
                .padding(.horizontal, 32).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            Rectangle().fill(WikiTheme.hairline).frame(height: 1)
            HStack(spacing: 10) {
                if let user = store.account?.user {
                    Monogram(name: user.name, size: 26, round: true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(user.name).font(WikiTheme.interface(size: 12, weight: .medium))
                        if user.email != user.name { Text(user.email).font(WikiTheme.interface(size: 11)).foregroundStyle(WikiTheme.secondary) }
                    }
                }
                Spacer()
                if store.session == nil {
                    CloudButton("Sign In", style: .primary, action: flow.signIn)
                } else {
                    CloudButton("New Organization…", action: flow.addOrganization)
                    CloudButton("Sign Out", action: flow.signOut)
                }
            }
            .padding(.horizontal, 32).padding(.vertical, 14)
        }
    }

    private func section(_ organization: CloudAccount.Organization) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                Monogram(name: organization.name, size: 32)
                Text(organization.name).font(WikiTheme.interface(size: 17, weight: .semibold)).lineLimit(1)
                CloudMenu { Button("Rename…") { flow.rename(organization) } }
                Spacer()
                CloudButton("Add Workspace…") { flow.addWorkspace(to: organization.id) }
            }
            .padding(.bottom, 4)
            if organization.folders.isEmpty {
                Text("No workspaces yet.").font(WikiTheme.interface(size: 12.5)).foregroundStyle(WikiTheme.secondary).padding(.vertical, 8)
            }
            ForEach(organization.folders) { workspace in
                if let group = store.localGroup(workspace.id) {
                    SyncedRow(flow: flow, workspace: workspace, group: group, folder: store.folders[group.id])
                } else {
                    CloudRow(symbol: "icloud", color: "gray", title: workspace.name, detail: "Not on this Mac") {
                        CloudButton("Download…") { flow.download(workspace) }
                    }
                }
            }
        }
    }
}

private struct SyncedRow: View {
    let flow: CloudFlow
    let workspace: CloudAccount.Workspace
    let group: WorkspaceGroup
    let folder: FolderSync?

    var body: some View {
        if let folder { Live(flow: flow, workspace: workspace, group: group, folder: folder) } else {
            CloudRow(symbol: group.symbol, color: group.color, title: workspace.name, detail: "Paused. Sign in to continue.") { EmptyView() }
        }
    }

    private struct Live: View {
        let flow: CloudFlow
        let workspace: CloudAccount.Workspace
        let group: WorkspaceGroup
        @ObservedObject var folder: FolderSync

        var body: some View {
            CloudRow(symbol: group.symbol, color: group.color, title: workspace.name, detail: folder.status.text,
                     isAlert: folder.status.needsAttention, isWorking: folder.status.isWorking) {
                if case .confirmDeletions = folder.status {
                    CloudButton("Put Back") { folder.undoDeletions() }
                    CloudButton("Remove Everywhere") { folder.confirmDeletions() }
                } else {
                    CloudButton("Open") { flow.open(group.id) }
                }
                CloudMenu {
                    Button("Sync Now") { folder.sync() }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder.root]) }
                    Button("Rename…") { flow.rename(workspace) }
                    Divider()
                    Button("Stop Syncing on This Mac…") { flow.turnOff(group) }
                }
            }
        }
    }
}

// MARK: - Parts

private struct CloudRow<Actions: View>: View {
    let symbol: String, color: String, title: String, detail: String
    var isAlert = false
    var isWorking = false
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            WorkspaceBadge(symbol: symbol, color: color, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(WikiTheme.interface(size: 13.5, weight: .medium)).lineLimit(1)
                HStack(spacing: 5) {
                    if isWorking { ProgressView().controlSize(.mini) }
                    Text(detail).monospacedDigit().lineLimit(2)
                }
                .font(WikiTheme.interface(size: 11.5)).foregroundStyle(isAlert ? WikiTheme.danger : WikiTheme.secondary)
            }
            Spacer(minLength: 8)
            actions()
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

private struct CloudMenu<Items: View>: View {
    @ViewBuilder let items: () -> Items
    var body: some View {
        Menu(content: items) { Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).frame(width: 22, height: 22).contentShape(Rectangle()) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(WikiTheme.secondary).accessibilityLabel("More")
    }
}

/// A step's title, content and buttons, all in the same places.
private struct CloudStep<Content: View, Footer: View>: View {
    let title: String, detail: String
    let step: Int?
    let error: String?
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let step {
                Text("Step \(step) of 2").font(WikiTheme.interface(size: 11.5, weight: .medium)).foregroundStyle(WikiTheme.secondary).padding(.bottom, 6)
            }
            Text(title).font(WikiTheme.interface(size: 23, weight: .semibold))
            Text(detail).font(WikiTheme.interface(size: 13)).foregroundStyle(WikiTheme.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 5)
            content().padding(.top, 24)
            Spacer(minLength: 12)
            CloudError(text: error)
            HStack(spacing: 10) { footer() }.frame(height: 32)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 56).padding(.bottom, 28)
    }
}

private struct CloudError: View {
    let text: String?
    var body: some View {
        if let text {
            Label(text, systemImage: "exclamationmark.triangle")
                .font(WikiTheme.interface(size: 12)).foregroundStyle(WikiTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(WikiTheme.danger.opacity(0.1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .padding(.bottom, 14)
                .accessibilityAddTraits(.isStaticText)
        }
    }
}

private struct CloudField: View {
    let label: String?, prompt: String
    @Binding var text: String
    let onSubmit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let label { Text(label).font(WikiTheme.interface(size: 12, weight: .medium)).foregroundStyle(WikiTheme.secondary) }
            TextField(label ?? prompt, text: $text, prompt: Text(prompt).foregroundStyle(WikiTheme.secondary.opacity(0.7)))
                .labelsHidden().textFieldStyle(.plain).font(WikiTheme.interface(size: 15))
                .padding(.horizontal, 12).frame(height: 38)
                .background(WikiTheme.wash.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(focused ? WikiTheme.send.opacity(0.7) : WikiTheme.hairline, lineWidth: focused ? 1.5 : 1))
                .focused($focused).onSubmit(onSubmit)
        }
        .onAppear { focused = true }
    }
}

private struct CloudChoice: View {
    var symbol: String?
    var badge: (String, String)?
    let title: String, detail: String
    let action: () -> Void
    @State private var hovering = false

    init(symbol: String? = nil, badge: (String, String)? = nil, title: String, detail: String, action: @escaping () -> Void) {
        self.symbol = symbol; self.badge = badge; self.title = title; self.detail = detail; self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                if let badge { WorkspaceBadge(symbol: badge.0, color: badge.1, size: 32) }
                if let symbol { Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(WikiTheme.send).frame(width: 32, height: 32) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(WikiTheme.interface(size: 13.5, weight: .medium)).lineLimit(1)
                    Text(detail).font(WikiTheme.interface(size: 12)).foregroundStyle(WikiTheme.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(WikiTheme.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(WikiTheme.wash.opacity(hovering ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
}

private struct CloudButton: View {
    enum Style { case primary, plain }
    let title: String, style: Style, width: CGFloat?, busy: Bool, action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, style: Style = .plain, width: CGFloat? = nil, busy: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.style = style; self.width = width; self.busy = busy; self.action = action
    }

    var body: some View {
        let primary = style == .primary
        Button(action: action) {
            Text(title).font(WikiTheme.interface(size: primary ? 13.5 : 12.5, weight: .medium))
                .opacity(busy ? 0 : 1)
                .overlay { if busy { ProgressView().controlSize(.small) } }
                .foregroundStyle(primary ? WikiTheme.sendGlyph : WikiTheme.foreground)
                .padding(.horizontal, primary ? 18 : 12)
                .frame(width: width, height: primary ? (width == nil ? 32 : 38) : 26)
                .background(primary ? WikiTheme.send.opacity(hovering ? 0.88 : 1) : WikiTheme.wash.opacity(hovering ? 0.14 : 0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .opacity(isEnabled ? 1 : 0.4)
        .allowsHitTesting(!busy).fixedSize()
    }
}

/// An organization's or person's initials on a colour of their own.
private struct Monogram: View {
    let name: String
    let size: CGFloat
    var round = false

    var body: some View {
        let words = name.split(separator: " ").prefix(2)
        let initials = words.compactMap(\.first).map(String.init).joined().uppercased()
        let color = initials.isEmpty ? "gray" : ["blue", "purple", "pink", "orange", "green", "teal"][Int(name.unicodeScalars.reduce(0) { ($0 &+ $1.value) % 997 }) % 6]
        RoundedRectangle(cornerRadius: round ? size / 2 : size * 0.27, style: .continuous)
            .fill(Color(nsColor: WorkspaceGroup.nsColor(color)))
            .frame(width: size, height: size)
            .overlay {
                if initials.isEmpty { Image(systemName: "building.2").font(.system(size: size * 0.42)).foregroundStyle(.white) } else {
                    Text(initials).font(.system(size: size * (initials.count > 1 ? 0.38 : 0.48), weight: .semibold, design: .rounded)).foregroundStyle(.white)
                }
            }
            .accessibilityHidden(true)
    }
}

private struct CloudEmblem: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(LinearGradient(colors: [Color(nsColor: WorkspaceGroup.nsColor("blue")), Color(nsColor: WorkspaceGroup.nsColor("purple"))],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 76, height: 76)
            .overlay(Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90.icloud.fill").font(.system(size: 32)).foregroundStyle(.white))
            .accessibilityHidden(true)
    }
}
