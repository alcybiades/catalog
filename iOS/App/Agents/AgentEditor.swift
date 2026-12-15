import SwiftUI
import PhotosUI
import CatalogCore

/// The folder's agents: who they are, a chat with any of them, and New Agent.
struct AgentListView: View {
    @Binding var path: [AgentsRoute]
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        List {
            if model.folder.root == nil {
                Text("Choose a folder in Files first: agents live in it, in agent-memories/, so the Mac and the phone share them.")
                    .font(theme.interface(.footnote)).foregroundStyle(theme.secondary)
            }
            ForEach(model.chats.agents) { agent in
                NavigationLink(value: AgentsRoute.agent(agent.id)) {
                    HStack(spacing: 12) {
                        AgentAvatar(agent: agent, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.name).font(theme.interface(.body, weight: .medium))
                            Text(agent.tagline.isEmpty ? "No description yet" : agent.tagline)
                                .font(theme.interface(.caption)).foregroundStyle(theme.secondary).lineLimit(2)
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("agent.row.\(agent.name)")
                .swipeActions(edge: .leading) {
                    Button {
                        let session = model.chats.newChat(agents: [agent], workspace: model.folder.root, model: model.settings.model)
                        path = [.chat(session.id)]
                    } label: { Label("Chat", systemImage: "bubble.left") }.tint(.blue)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay {
            if model.folder.root != nil && model.chats.agents.isEmpty {
                ContentUnavailableView {
                    Label("No Agents", systemImage: "person.crop.circle.badge.plus")
                } description: {
                    Text("An agent is a name, a picture and instructions, kept in this folder with its memories.")
                } actions: {
                    Button("New Agent") { path.append(.newAgent) }.buttonStyle(.glassProminent)
                }
            }
        }
        .refreshable { await model.chats.reloadAgents(in: model.folder.root) }
        .navigationTitle("Agents")
        .toolbar {
            if model.folder.root != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { path.append(.newAgent) } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New Agent")
                        .accessibilityIdentifier("agents.new")
                }
            }
        }
    }
}

/// Create or edit an agent: picture, name (set once, as on the Mac),
/// tagline, instructions, model, its memory files, what it's always
/// allowed to do here, and Delete. Saves to `<folder>/agent-memories/<name>/`
/// in the Mac's format through file coordination.
struct AgentEditor: View {
    let agent: AgentProfile?
    let onDone: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    @State private var name = ""
    @State private var tagline = ""
    @State private var instructions = ""
    @State private var agentModel: String = ""
    @State private var avatarData: Data?
    @State private var avatarPreview: UIImage?
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var loaded = false
    @State private var saving = false
    @State private var problem: String?
    @State private var confirmingDelete = false
    @State private var memories: [URL] = []
    @State private var rules: [PermissionRule] = []

    private var isNew: Bool { agent == nil }

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    PhotosPicker(selection: $pickedPhoto, matching: .images) {
                        ZStack(alignment: .bottomTrailing) {
                            if let avatarPreview {
                                Image(uiImage: avatarPreview).resizable().scaledToFill().frame(width: 96, height: 96).clipShape(Circle())
                            } else if isNew && name.trimmingCharacters(in: .whitespaces).isEmpty {
                                Circle().fill(theme.fill).frame(width: 96, height: 96)
                                    .overlay(Image(systemName: "person.crop.circle").font(.system(size: 40)).foregroundStyle(theme.dim))
                            } else {
                                AgentAvatar(agent: previewProfile, size: 96)
                            }
                            Image(systemName: "camera.circle.fill").font(.title2).symbolRenderingMode(.multicolor)
                                .foregroundStyle(theme.accent).background(Circle().fill(theme.background))
                        }
                    }
                    .accessibilityLabel("Choose Picture")
                    .accessibilityIdentifier("agent.picture")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
            Section("Name") {
                if isNew {
                    TextField("Name", text: $name, prompt: Text("Lorekeeper"))
                        .accessibilityIdentifier("agent.name")
                } else {
                    Text(name)
                }
            }
            Section {
                TextField("Tagline", text: $tagline, prompt: Text("A one-line role others see"), axis: .vertical)
                    .accessibilityIdentifier("agent.tagline")
            } header: {
                Text("Tagline")
            } footer: {
                Text("Leave it empty to use the first sentence of the instructions.")
            }
            Section {
                TextEditor(text: $instructions)
                    .font(theme.body(.body))
                    .frame(minHeight: 160)
                    .accessibilityIdentifier("agent.instructions")
            } header: {
                Text("Instructions")
            } footer: {
                Text("What this agent does and how. It's the agent's system prompt, and the agent may revise it when you ask.")
            }
            Section {
                Picker("Model", selection: $agentModel) {
                    Text("The chat's model").tag("")
                    ForEach(ClaudeModel.all) { model in Text("\(model.name) · \(model.detail)").tag(model.id) }
                }
                .accessibilityIdentifier("agent.model")
            } footer: {
                Text("Its turns on this phone use this model, also in group chats.")
            }
            if let agent {
                Section("Memory") {
                    if memories.isEmpty {
                        Text("No memories yet. The agent saves them as it works.").font(theme.interface(.footnote)).foregroundStyle(theme.secondary)
                    }
                    ForEach(memories, id: \.self) { url in
                        Button {
                            if let root = model.folder.root { model.showInFiles(FileScope(root: root).relativePath(of: url)) }
                        } label: {
                            Label(url.lastPathComponent, systemImage: url.lastPathComponent == "MEMORY.md" ? "list.bullet.rectangle" : "doc.text")
                        }
                        .accessibilityIdentifier("agent.memory.\(url.lastPathComponent)")
                    }
                }
                if !rules.isEmpty {
                    Section {
                        ForEach(rules) { rule in
                            HStack {
                                Text(rule.label).font(theme.interface(.callout))
                                Spacer()
                                Button("Revoke", role: .destructive) { revoke(rule, agent: agent) }.buttonStyle(.borderless)
                            }
                        }
                    } header: {
                        Text("Always Allowed in This Folder")
                    }
                }
                Section {
                    Button("Delete Agent…", role: .destructive) { confirmingDelete = true }
                        .accessibilityIdentifier("agent.delete")
                } footer: {
                    Text("Its folder, with its memories, goes to Recently Deleted.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(isNew ? "New Agent" : name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Create" : "Save") { Task { await save() } }
                    .disabled(saving || (isNew && name.trimmingCharacters(in: .whitespaces).isEmpty) || model.folder.root == nil)
                    .accessibilityIdentifier("agent.save")
            }
        }
        .alert("Couldn’t Save", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .alert("Delete “\(name)”?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { Task { await delete() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its instructions and memories go to Recently Deleted. Chats with it stay, showing “Removed agent”.")
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let png = AgentAvatarImage.pngData(from: data) else { return }
                avatarData = png
                avatarPreview = UIImage(data: png)
            }
        }
        .onAppear(perform: load)
    }

    private var previewProfile: AgentProfile? {
        if let agent { return agent }
        guard let root = model.folder.root else { return nil }
        return AgentProfile(id: UUID(), name: name, tagline: "", instructions: "", avatarURL: nil,
                            directory: AgentProfiles.folder(in: root).appendingPathComponent(name))
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let agent else { return }
        name = agent.name
        tagline = (AgentProfiles.readJSON(in: agent.directory)?["tagline"] as? String) ?? ""
        instructions = agent.instructions
        agentModel = agent.model ?? ""
        memories = AgentProfiles.memories(of: agent)
        if let root = model.folder.root { rules = model.chats.permissions.rules(folder: root, agent: agent.id) }
    }

    private func save() async {
        guard let root = model.folder.root else { return }
        saving = true
        defer { saving = false }
        do {
            if let agent {
                let storedTagline = (AgentProfiles.readJSON(in: agent.directory)?["tagline"] as? String) ?? ""
                try await model.chats.updateAgent(agent, instructions: instructions != agent.instructions ? instructions : nil,
                                                  tagline: tagline != storedTagline ? tagline : nil, avatar: avatarData,
                                                  model: agentModel != (agent.model ?? "") ? .some(agentModel.isEmpty ? nil : agentModel) : nil,
                                                  in: root)
            } else {
                if let problem = AgentProfiles.nameProblem(name, agents: model.chats.agents, workspace: root) {
                    self.problem = problem
                    return
                }
                try await model.chats.createAgent(name: name, instructions: instructions, tagline: tagline, avatar: avatarData,
                                                  model: agentModel.isEmpty ? nil : agentModel, in: root)
            }
            onDone()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func delete() async {
        guard let agent, let root = model.folder.root else { return }
        do {
            try await model.chats.deleteAgent(agent, in: root)
            onDone()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func revoke(_ rule: PermissionRule, agent: AgentProfile) {
        guard let root = model.folder.root else { return }
        model.chats.permissions.remove(rule, folder: root, agent: agent.id)
        rules = model.chats.permissions.rules(folder: root, agent: agent.id)
    }
}
