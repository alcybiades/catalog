import Foundation

// The quiet chat's pure parts (Sources/Catalog/Agent/AgentHeadlines.swift):
// headlines for every tool, the words they're built from, and the
// narration rule. Run by `make test`.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS \(name)") } else { print("FAIL \(name)"); failures += 1 }
}
func expect(_ name: String, _ actual: String?, _ expected: String?) {
    check(name + (actual == expected ? "" : " (got \(actual ?? "nil"), want \(expected ?? "nil"))"), actual == expected)
}
func headline(_ tool: String, _ input: [String: Any] = [:], servers: [String: String] = [:]) -> String? {
    AgentHeadline.headline(tool: tool, input: input, servers: servers)
}

// MARK: Claude Code
expect("claude code: Read names the file, not its path", headline("Read", ["file_path": "/Users/someone/Work/notes/Hero.md"]), "Reading Hero.md")
expect("claude code: Write", headline("Write", ["file_path": "notes/New Idea.md", "content": "…"]), "Writing New Idea.md")
expect("claude code: Edit", headline("Edit", ["file_path": "notes/Hero.md"]), "Editing Hero.md")
expect("claude code: MultiEdit", headline("MultiEdit", ["file_path": "a/b/Notes.md"]), "Editing Notes.md")
expect("claude code: NotebookEdit", headline("NotebookEdit", ["notebook_path": "x/Plot.ipynb"]), "Editing Plot.ipynb")
expect("claude code: a file not named yet", headline("Read"), "Reading a file")
expect("claude code: Bash uses its description", headline("Bash", ["command": "make test", "description": "Run the test suite"]), "Running the test suite")
expect("claude code: a description in the third person", headline("Bash", ["command": "ls", "description": "Lists files in the folder"]), "Listing files in the folder")
expect("claude code: a description's full path shortens", headline("Bash", ["command": "x", "description": "Check /Users/someone/Work/notes/Hero.md for typos."]), "Checking Hero.md for typos")
expect("claude code: a description already a participle", headline("Bash", ["command": "x", "description": "running linter"]), "Running linter")
expect("claude code: Bash without a description: tests", headline("Bash", ["command": "cd app && npm test -- --watch=false"]), "Running tests")
expect("claude code: Bash without a description: anything else", headline("Bash", ["command": "printf hi | tr a-z A-Z"]), "Running a command")
expect("claude code: Bash reading a file", headline("Bash", ["command": "sed -n '1,80p' Sources/App/Main.swift"]), "Reading Main.swift")
expect("claude code: redirections aren't the file", headline("Bash", ["command": "cat agent-memories/Scribe/MEMORY.md 2>/dev/null; echo \"---\""]), "Reading MEMORY.md")
expect("claude code: a separate redirection target isn't either", headline("Bash", ["command": "head -20 notes/Hero.md > /tmp/out.txt"]), "Reading Hero.md")
expect("claude code: Bash searching", headline("Bash", ["command": "rg -n \"river\" notes"]), "Searching the workspace")
expect("claude code: Bash listing", headline("Bash", ["command": "ls -la notes"]), "Looking through notes")
expect("claude code: Bash git", headline("Bash", ["command": "git status --short"]), "Checking changes")
expect("claude code: Bash building", headline("Bash", ["command": "swift build -c release"]), "Building")
expect("claude code: BashOutput", headline("BashOutput", ["bash_id": "1"]), "Checking on a command")
expect("claude code: Glob", headline("Glob", ["pattern": "**/*.md"]), "Finding files")
expect("claude code: Grep (no code in the headline)", headline("Grep", ["pattern": "Vell|Sael"]), "Searching the workspace")
expect("claude code: Grep in a folder", headline("Grep", ["pattern": "x", "path": "/w/notes"]), "Searching notes")
expect("claude code: WebFetch names the site", headline("WebFetch", ["url": "https://www.example.com/a/b?c=1"]), "Reading example.com")
expect("claude code: WebSearch", headline("WebSearch", ["query": "river names in fantasy maps"]), "Searching the web")
expect("claude code: TodoWrite", headline("TodoWrite", ["todos": []]), "Planning the work")
expect("claude code: Task uses its description", headline("Task", ["description": "Search for config files", "prompt": "…"]), "Searching for config files")
expect("claude code: Agent without one", headline("Agent"), "Working with a helper")
expect("claude code: ToolSearch isn't worth saying", headline("ToolSearch", ["query": "x"]), nil)
expect("claude code: Skill", headline("Skill", ["skill": "pdf_tools"]), "Using Pdf tools")
expect("claude code: an unknown tool is humanised", headline("SomeNewTool"), "Some new tool")

// MARK: Codex
expect("codex: a command (no description)", headline("command_execution", ["command": "/bin/zsh -lc \"sed -n '1,40p' notes/Hero.md\""]), "Reading Hero.md")
expect("codex: a command it can't name", headline("command_execution", ["command": "/bin/zsh -lc 'python3 tools/fix.py'"]), "Running a script")
expect("codex: one file changed", headline("file_change", ["paths": ["/w/notes/Hero.md"]]), "Editing Hero.md")
expect("codex: several files changed", headline("file_change", ["paths": ["a.md", "b.md", "c.md"]]), "Editing 3 files")
expect("codex: web search", headline("web_search", ["query": "x"]), "Searching the web")

// MARK: The Claude API's tools
expect("api: list_directory", headline("list_directory", ["path": "notes"]), "Looking through notes")
expect("api: list_directory at the root", headline("list_directory", ["path": "."]), "Looking through the folder")
expect("api: read_file", headline("read_file", ["path": "notes/Hero.md"]), "Reading Hero.md")
expect("api: search_files", headline("search_files", ["query": "Vell"]), "Searching the workspace")
expect("api: write_file", headline("write_file", ["path": "Ideas.md", "content": "x"]), "Writing Ideas.md")
expect("api: edit_file", headline("edit_file", ["path": "notes/Hero.md"]), "Editing Hero.md")
expect("api: create_folder", headline("create_folder", ["path": "notes/Drafts"]), "Creating Drafts")
expect("api: move_file", headline("move_file", ["from": "a/Old.md", "to": "b/New.md"]), "Moving Old.md")
expect("api: open_file", headline("open_file", ["path": "notes/Hero.md"]), "Opening Hero.md")
expect("api: read_wikipedia_article", headline("read_wikipedia_article", ["title": "Kyoto"]), "Reading “Kyoto” on Wikipedia")
expect("api: quote_wikipedia_section", headline("quote_wikipedia_section", ["title": "Kyoto", "section": "History"]), "Quoting “Kyoto”")

// MARK: Catalog's tools, over MCP and in-process
expect("editor: editor_get", headline("mcp__catalog-editor__editor_get"), "Looking at the timeline")
expect("editor: editor_get in-process", headline("editor_get"), "Looking at the timeline")
expect("editor: editor_apply", headline("mcp__catalog-editor__editor_apply", ["commands": [1, 2], "actionName": "Trim"]), "Editing the timeline")
expect("editor: editor_apply undo", headline("editor_apply", ["undo": true]), "Undoing the last edit")
expect("editor: editor_apply dry run", headline("editor_apply", ["dryRun": true]), "Trying an edit")
expect("editor: editor_media list", headline("editor_media", ["action": "list"]), "Looking at the media")
expect("editor: editor_media import", headline("editor_media", ["action": "import"]), "Adding media")
expect("editor: editor_view frame", headline("editor_view", ["frame": 120]), "Looking at a frame")
expect("editor: editor_view contact sheet", headline("editor_view", ["count": 6]), "Looking through the video")
expect("editor: editor_playback play", headline("editor_playback", ["action": "play"]), "Playing the video")
expect("editor: editor_playback seek", headline("editor_playback", ["action": "seek"]), "Moving the playhead")
expect("editor: editor_export", headline("editor_export", ["action": "start"]), "Exporting the video")
expect("editor: editor_export status", headline("editor_export", ["action": "status"]), "Checking the export")
expect("handoff: to Resolve", headline("mcp__catalog-editor__editor_handoff", ["action": "export", "app": "resolve"]), "Sending the timeline to DaVinci Resolve")
expect("handoff: to Final Cut Pro", headline("editor_handoff", ["action": "export", "app": "finalCutPro"]), "Sending the timeline to Final Cut Pro")
expect("handoff: just the file", headline("editor_handoff", ["action": "export", "app": "none"]), "Exporting the timeline")
expect("handoff: reveal", headline("editor_handoff", ["action": "reveal"]), "Finding the clips")
expect("tables: list on a note", headline("mcp__catalog-notes__tables_list", ["path": "notes/Leads.md"]), "Looking at the tables in Leads.md")
expect("tables: read on the open note", headline("tables_read", ["table": "West"]), "Reading a table in the note")
expect("tables: edit", headline("tables_edit", ["path": "Leads.md", "ops": []]), "Editing the tables in Leads.md")
expect("spreadsheet: list", headline("mcp__catalog-notes__tables_list", ["path": "data/Sales.csv"]), "Opening Sales.csv")
expect("spreadsheet: read", headline("tables_read", ["path": "Q3.xlsx"]), "Reading Q3.xlsx")
expect("spreadsheet: edit", headline("tables_edit", ["path": "data/Sales.tsv", "ops": []]), "Editing Sales.tsv")
expect("request_access: a folder", headline("mcp__catalog-permissions__request_access", ["path": "/Volumes/Team/Old Maps", "access": "read", "reason": "x"]), "Asking for access to Old Maps")
expect("request_access: a domain", headline("request_access", ["domain": "api.example.com", "reason": "x"]), "Asking to reach api.example.com")
expect("approve isn't a step worth saying", headline("mcp__catalog-permissions__approve"), nil)
expect("mcp: server display name and humanised tool", headline("mcp__krea__generate_image", ["prompt": "a fox"], servers: ["krea": "Krea"]), "Krea · Generate image")
expect("mcp: an unnamed server", headline("mcp__my-server__fetchThing"), "My server · Fetch thing")

// MARK: Words
expect("participle: run", AgentHeadline.ingForm("run"), "running")
expect("participle: make", AgentHeadline.ingForm("make"), "making")
expect("participle: commit", AgentHeadline.ingForm("commit"), "committing")
expect("participle: open", AgentHeadline.ingForm("open"), "opening")
expect("participle: fix", AgentHeadline.ingForm("fix"), "fixing")
expect("past: read", AgentHeadline.pastTense("Reading Hero.md"), "Read Hero.md")
expect("past: run", AgentHeadline.pastTense("Running tests"), "Ran tests")
expect("past: regular", AgentHeadline.pastTense("Searching the workspace"), "Searched the workspace")
expect("past: dropped e", AgentHeadline.pastTense("Generating images"), "Generated images")
expect("past: doubled consonant", AgentHeadline.pastTense("Planning the work"), "Planned the work")
expect("past: write", AgentHeadline.pastTense("Writing Ideas.md"), "Wrote Ideas.md")
expect("past: not a participle stays", AgentHeadline.pastTense("Krea · Generate image"), "Krea · Generate image")
expect("humanised: snake_case", AgentHeadline.humanized("generate_image"), "Generate image")
expect("humanised: camelCase and acronyms", AgentHeadline.humanized("readMCPResource"), "Read MCP resource")
expect("file name: last component", AgentHeadline.fileName("/a/b/c.md"), "c.md")
expect("host: www dropped", AgentHeadline.host("https://www.example.com/x"), "example.com")

// MARK: Older labels and technical detail
let ran = AgentHeadline.plain(label: "Ran `grep -rn \"river\" notes`")
check("plain: a command label hides the code", ran.title == "Searched the workspace" && ran.technical == "grep -rn \"river\" notes")
let read = AgentHeadline.plain(label: "Read notes/Hero.md")
check("plain: a path label keeps the file name", read.title == "Read Hero.md" && read.technical == nil)
check("plain: a URL stays whole", AgentHeadline.plain(label: "Fetched https://example.com/a").title == "Fetched https://example.com/a")
check("technical: a shell command as typed", AgentHeadline.technical(tool: "Bash", input: ["command": "make test", "description": "Run tests"]) == "make test")
check("technical: other input as JSON", AgentHeadline.technical(tool: "Read", input: ["file_path": "/a/b.md"])?.contains("\"file_path\" : \"/a/b.md\"") == true)
let stored = AgentHeadline.storedInput(["file_path": "a.md", "content": String(repeating: "x", count: 5000)])
check("stored input: long strings are shortened", (stored?.count ?? 0) < 800 && AgentHeadline.decodedInput(stored)["file_path"] as? String == "a.md")
check("writes: Edit and Write", AgentHeadline.writes(tool: "Edit", input: ["file_path": "a.md"]).paths == ["a.md"]
      && AgentHeadline.writes(tool: "Write", input: ["file_path": "b.md"]).creates)
check("writes: Codex file changes", AgentHeadline.writes(tool: "file_change", input: ["paths": ["a.md", "b.md"]]).paths == ["a.md", "b.md"])
check("writes: table edits, not dry runs", AgentHeadline.writes(tool: "mcp__catalog-notes__tables_edit", input: ["path": "L.md"]).paths == ["L.md"]
      && AgentHeadline.writes(tool: "tables_edit", input: ["path": "L.md", "dryRun": true]).paths.isEmpty)
check("writes: reads write nothing", AgentHeadline.writes(tool: "Read", input: ["file_path": "a.md"]).paths.isEmpty)

// MARK: Narration
check("narration: short text before a tool is a note", AgentNarration.isNoteWhenToolFollows(length: 22))
check("narration: long text before a tool is a message", !AgentNarration.isNoteWhenToolFollows(length: AgentNarration.limit))
check("narration: older chats: short and followed by a tool", AgentNarration.isNote(text: "Let me check the file.", followedByTool: true))
check("narration: older chats: the last segment is a message", !AgentNarration.isNote(text: "Done.", followedByTool: false))
check("narration: older chats: long text stays a message", !AgentNarration.isNote(text: String(repeating: "a", count: 300), followedByTool: true))

print(failures == 0 ? "All quiet chat checks passed." : "\(failures) quiet chat check(s) failed.")
exit(failures == 0 ? 0 : 1)
