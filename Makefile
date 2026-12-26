# Link with the current SDK when full Xcode is installed, even if xcode-select
# still points at older Command Line Tools. AppKit gates Tahoe styling on this.
ifneq ($(wildcard /Applications/Xcode.app/Contents/Developer),)
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
endif

APP    := Catalog
# Catalog Cloud's address and Google sign-in, which aren't in the repository:
# CLOUD_URL, GOOGLE_CLIENT_ID and, for a "Desktop app" client,
# GOOGLE_CLIENT_TYPE=desktop with GOOGLE_CLIENT_SECRET. Given on the command
# line or kept in cloud.mk (ignored by git). Without CLOUD_URL, builds have
# no Catalog Cloud. See docs/sync.md.
-include cloud.mk
SOURCES := $(shell find Sources/Catalog -name '*.swift')
BUNDLE := dist/$(APP).app
BIN    := .build/release/$(APP)

.PHONY: build app run install clean test test-editor-mcp test-table-mcp test-inbound-mcp test-agent-sandbox benchmark-gallery benchmark-video benchmark-editor
.PHONY: build app run install clean test test-editor-mcp test-table-mcp test-permission-mcp test-agent-sandbox benchmark-gallery benchmark-video benchmark-editor
.PHONY: preview sync-stand-in
.PHONY: build app run install clean test ios-build ios-test core-drift test-editor-mcp test-table-mcp test-agent-sandbox benchmark-gallery benchmark-video benchmark-editor
.PHONY: build app run install clean test test-editor-mcp test-table-mcp test-workspaces test-agent-sandbox benchmark-gallery benchmark-video benchmark-editor

test:
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/behavior \
		Sources/Catalog/AppState.swift \
		Sources/Catalog/Theme.swift \
		Sources/Catalog/ThemeChoice.swift \
		Sources/Catalog/Workspace.swift \
		Sources/Catalog/ReferencePicker.swift \
		Sources/Catalog/MarkdownHighlighter.swift \
		Sources/Catalog/MarkdownTable.swift \
		Sources/Catalog/CodeSyntax.swift \
		Sources/Catalog/ImageLoader.swift \
		Sources/Catalog/Model3D.swift \
		Sources/Catalog/GLTF.swift \
		Sources/Catalog/DocumentFile.swift \
		Sources/Catalog/Spreadsheet.swift \
		Sources/Catalog/EmbeddedQuote.swift \
		Sources/Catalog/ImageClipboard.swift \
		Sources/Catalog/EditorTextView.swift \
		Sources/Catalog/TextDiff.swift \
		Sources/Catalog/EditorTableEditing.swift \
		Sources/Catalog/TableScrolling.swift \
		Sources/Catalog/TableBreakout.swift \
		Sources/Catalog/TaskList.swift \
		Support/BehaviorTests/main.swift
	@.build/tests/behavior
	@xcrun swiftc -o .build/tests/tables Sources/Catalog/MarkdownTables.swift Sources/Catalog/MarkdownTableEdits.swift \
		Sources/Catalog/TextDiff.swift Support/TableTests/main.swift
	@.build/tests/tables
	@xcrun swiftc -O -o .build/tests/spreadsheets Sources/Catalog/Spreadsheet.swift Sources/Catalog/XLSXReader.swift Sources/Catalog/DelimitedTables.swift \
		Sources/Catalog/MarkdownTables.swift Sources/Catalog/MarkdownTableEdits.swift Sources/Catalog/TextDiff.swift \
		Sources/Catalog/DocumentFile.swift Sources/Catalog/ImageLoader.swift Sources/Catalog/Model3D.swift Sources/Catalog/GLTF.swift \
		Support/TestFixtures/SpreadsheetFixtures.swift Support/SpreadsheetTests/main.swift
	@.build/tests/spreadsheets
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/inbound-mcp $(filter-out Sources/Catalog/main.swift,$(SOURCES)) Support/InboundMCPTests/main.swift
	@.build/tests/inbound-mcp
	@xcrun swiftc -o .build/tests/permissions Sources/Catalog/Agent/AgentPermissionRules.swift Support/PermissionTests/main.swift
	@.build/tests/permissions
	@xcrun swiftc -o .build/tests/quiet-chat Sources/Catalog/Agent/AgentHeadlines.swift Support/QuietChatTests/main.swift
	@.build/tests/quiet-chat
	@xcrun swiftc -o .build/tests/sidebar-naming Sources/Catalog/SidebarNaming.swift Support/SidebarNamingTests/main.swift
	@.build/tests/sidebar-naming
	@xcrun swiftc -o .build/tests/sidebar-drop Sources/Catalog/SidebarDrop.swift Sources/Catalog/SidebarNaming.swift Support/SidebarDropTests/main.swift
	@.build/tests/sidebar-drop
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/workspace-groups Sources/Catalog/AppState.swift Sources/Catalog/WorkspaceGroups.swift \
		Support/WorkspaceGroupTests/main.swift
	@.build/tests/workspace-groups
	@$(MAKE) --no-print-directory test-sync
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/workspace $(filter-out Sources/Catalog/main.swift,$(SOURCES)) \
		Support/TestFixtures/MediaFixtures.swift Support/TestFixtures/DocumentFixtures.swift Support/TestFixtures/SpreadsheetFixtures.swift Support/ModelFixtures.swift Support/WorkspaceTests/main.swift Support/WorkspaceTests/AudioTests.swift
	@.build/tests/workspace
	@xcrun swiftc -o .build/tests/images Sources/Catalog/ImageLoader.swift Sources/Catalog/Model3D.swift Sources/Catalog/GLTF.swift \
		Sources/Catalog/DocumentFile.swift \
		Support/TestFixtures/MediaFixtures.swift Support/TestFixtures/DocumentFixtures.swift Support/ModelFixtures.swift Support/ImageTests/main.swift
	@.build/tests/images
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/video $(filter-out Sources/Catalog/main.swift,$(SOURCES)) $(wildcard Support/VideoTests/*.swift)
	@.build/tests/video

# Sync between simulated devices (docs/sync.md). Needs only Swift and
# Foundation, so it also runs on Linux. CATALOG_SYNC_SERVER=http://… runs it
# against a local catalog-cloud server instead of the stand-in.
.PHONY: test-sync
test-sync:
	@mkdir -p .build/tests
	@$(if $(shell command -v xcrun),xcrun) swiftc -swift-version 5 -O -o .build/tests/sync $(wildcard Sources/Catalog/Sync/Core/*.swift) \
		Sources/Catalog/TextDiff.swift Support/TestFixtures/StandInCloud.swift Support/SyncTests/main.swift
	@.build/tests/sync

# The stand-in server on this Mac, for trying the Catalog Cloud window in a
# test-mode instance: see docs/sync.md.
sync-stand-in:
	@mkdir -p .build/tests
	@xcrun swiftc -swift-version 5 -o .build/tests/sync-stand-in $(wildcard Sources/Catalog/Sync/Core/*.swift) \
		Sources/Catalog/TextDiff.swift Support/TestFixtures/StandInCloud.swift Support/SyncStandIn/main.swift

# Composition build times and cache throughput on generated fixtures.
benchmark-video:
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -O -whole-module-optimization -o .build/tests/video-benchmark $(filter-out Sources/Catalog/main.swift,$(SOURCES)) Support/VideoTests/FixtureMedia.swift Support/VideoBenchmark/main.swift
	@.build/tests/video-benchmark

# The editor's playback budgets (dropped frames, scrub, edit and scrub-audio
# latency) in the test-mode app, on a generated fixture project.
benchmark-editor: app
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -O -whole-module-optimization -o .build/tests/editor-benchmark $(filter-out Sources/Catalog/main.swift,$(SOURCES)) Support/VideoTests/FixtureMedia.swift Support/EditorBenchmark/main.swift
	@.build/tests/editor-benchmark $(EDITOR_BENCHMARK_ARGS)

# The assistant's editor tools end to end: builds the app, launches it in
# test mode on generated fixtures and drives its MCP server with curl.
test-editor-mcp: app
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/editor-mcp-test $(filter-out Sources/Catalog/main.swift,$(SOURCES)) Support/VideoTests/FixtureMedia.swift Support/EditorMCPTest/main.swift
	@.build/tests/editor-mcp-test $(EDITOR_MCP_ARGS)

# The agent chat's scroll checks (off in `make test`): the workspace suite
# with CATALOG_SCROLL_TESTS=1, killed after 10 minutes so a SwiftUI layout hang fails.
.PHONY: test-chat-scroll
test-chat-scroll:
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/workspace $(filter-out Sources/Catalog/main.swift,$(SOURCES)) \
		Support/TestFixtures/MediaFixtures.swift Support/TestFixtures/DocumentFixtures.swift Support/TestFixtures/SpreadsheetFixtures.swift Support/ModelFixtures.swift Support/WorkspaceTests/main.swift Support/WorkspaceTests/AudioTests.swift
	@CATALOG_SCROLL_TESTS=1 perl -e 'alarm 600; exec @ARGV' .build/tests/workspace

# The assistant's table tools end to end: builds the app, launches it in
# test mode on a generated 22-table note and drives its MCP server with curl.
test-table-mcp: app
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -o .build/tests/table-mcp-test $(filter-out Sources/Catalog/main.swift,$(SOURCES)) Support/TableMCPTest/main.swift
	@.build/tests/table-mcp-test $(TABLE_MCP_ARGS)

# The inbound MCP server (connected agents) end to end: builds the app,
# launches it in test mode with fixture connections and drives it with curl.
# INBOUND_MCP_ARGS="--claude" adds a real `claude -p` run (haiku, a few cents).
test-inbound-mcp: app
	@mkdir -p .build/tests
	@xcrun swiftc -o .build/tests/inbound-mcp-test Support/InboundMCPTest/main.swift
	@.build/tests/inbound-mcp-test $(INBOUND_MCP_ARGS)
# Agent permission cards end to end: builds the app, launches it in test
# mode and plays Claude Code's permission handler calls with curl while a
# scripted approver answers the cards. See docs/agent-permissions.md.
test-permission-mcp: app
	@mkdir -p .build/tests
	@xcrun swiftc -o .build/tests/permission-mcp-test Support/PermissionMCPTest/main.swift
	@.build/tests/permission-mcp-test $(PERMISSION_MCP_ARGS)
# Workspaces end to end: builds the app and runs test-mode instances (temp
# HOME) to switch workspaces, check sidebar and Quick Open scoping, and the
# restore on relaunch. WORKSPACES_ARGS="--snapshots folder" also captures
# the switcher in light and dark. See docs/workspaces.md.
test-workspaces: app
	@mkdir -p .build/tests
	@xcrun swiftc -o .build/tests/workspaces-app-test Support/WorkspacesAppTest/main.swift
	@.build/tests/workspaces-app-test $(WORKSPACES_ARGS)

# Proves the scripting sandbox's confinement with real Claude Code runs
# (costs a few cents; needs a signed-in `claude`). See docs/agent-tables.md.
test-agent-sandbox: app
	@Support/TableMCPTest/sandbox-proof.sh

benchmark-gallery:
	@mkdir -p .build/tests
	@xcrun swiftc -D CATALOG_TESTING -O -whole-module-optimization -o .build/tests/gallery-benchmark $(filter-out Sources/Catalog/main.swift,$(SOURCES)) Support/GalleryBenchmark/main.swift
	@.build/tests/gallery-benchmark "$(GALLERY)"

build:
	xcrun swift build -c release

app: build
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources
	cp $(BIN) $(BUNDLE)/Contents/MacOS/$(APP)
	cp Support/Info.plist $(BUNDLE)/Contents/Info.plist
	xcrun actool Support/AppIcon.icon --compile $(BUNDLE)/Contents/Resources \
		--platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
		--output-partial-info-plist .build/AppIcon-partial.plist > /dev/null
	@plutil -replace CatalogCloudURL -string "$(CLOUD_URL)" $(BUNDLE)/Contents/Info.plist
	@plutil -replace CatalogGoogleClientID -string "$(GOOGLE_CLIENT_ID)" $(BUNDLE)/Contents/Info.plist
	@plutil -replace CatalogGoogleClientType -string "$(GOOGLE_CLIENT_TYPE)" $(BUNDLE)/Contents/Info.plist
	@plutil -replace CatalogGoogleClientSecret -string "$(GOOGLE_CLIENT_SECRET)" $(BUNDLE)/Contents/Info.plist
	codesign --force --sign - $(BUNDLE)

# A build to try beside the installed Catalog: its own name, settings, chats
# and workspaces ("Catalog Preview").
PREVIEW := dist/Catalog Preview.app
preview: app
	rm -rf "$(PREVIEW)"
	cp -R $(BUNDLE) "$(PREVIEW)"
	@plutil -replace CFBundleIdentifier -string com.grant.catalog.preview "$(PREVIEW)/Contents/Info.plist"
	@plutil -replace CFBundleName -string "Catalog Preview" "$(PREVIEW)/Contents/Info.plist"
	@plutil -replace CFBundleDisplayName -string "Catalog Preview" "$(PREVIEW)/Contents/Info.plist"
	codesign --force --sign - "$(PREVIEW)"

run: app
	open $(BUNDLE)

install: app
	rm -rf /Applications/$(APP).app
	cp -R $(BUNDLE) /Applications/

clean:
	rm -rf .build dist

# iOS companion app (iOS/, see docs/ios.md): simulator only, no signing team.
# Tests pick a simulator with IOS_DESTINATION, e.g.
# IOS_DESTINATION='platform=iOS Simulator,id=<udid>'.
IOS_PROJECT     := iOS/Catalog.xcodeproj
IOS_DERIVED     := .build/ios
IOS_DESTINATION ?= platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2

ios-build:
	xcodebuild -project $(IOS_PROJECT) -scheme CatalogiOS -destination 'generic/platform=iOS Simulator' \
		-derivedDataPath $(IOS_DERIVED) -quiet build

ios-test:
	xcodebuild -project $(IOS_PROJECT) -scheme CatalogiOS -destination '$(IOS_DESTINATION)' \
		-derivedDataPath $(IOS_DERIVED) -quiet test

# CatalogCore's verbatim copies of Mac files (Sources/CatalogCore/Mirrored)
# must match the Mac sources until the Mac target uses CatalogCore.
core-drift:
	@for f in MarkdownTables.swift MarkdownTableEdits.swift TextDiff.swift Agent/ToolServer/OrderedJSON.swift ThemeChoice.swift; do \
		cmp -s Sources/Catalog/$$f Sources/CatalogCore/Mirrored/$$(basename $$f) || { echo "drift: $$f"; exit 1; }; \
	done; echo "CatalogCore mirrors match the Mac sources."
