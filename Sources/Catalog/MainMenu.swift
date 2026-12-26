import AppKit

extension AppDelegate {

    func buildMainMenu() {
        let mainMenu = NSMenu()

        // App
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Catalog", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        if CloudStore.shared.configuration != nil {
            appMenu.addItem(withTitle: "Catalog Cloud…", action: #selector(openCloud(_:)), keyEquivalent: "")
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Catalog", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Catalog", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // File
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        fileMenu.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "New Note", action: #selector(newTab(_:)), keyEquivalent: "t")
        let wikiTab = fileMenu.addItem(withTitle: "New Wikipedia Page", action: #selector(newWikiTab(_:)), keyEquivalent: "T")
        wikiTab.keyEquivalentModifierMask = [.command, .shift]
        let videoProject = fileMenu.addItem(withTitle: "New Video Project", action: #selector(newVideoProject(_:)), keyEquivalent: "n")
        videoProject.keyEquivalentModifierMask = [.command, .option]
        fileMenu.addItem(withTitle: "Open…", action: #selector(openDocument(_:)), keyEquivalent: "o")
        let folder = fileMenu.addItem(withTitle: "Open Folder…", action: #selector(openFolder(_:)), keyEquivalent: "o")
        folder.keyEquivalentModifierMask = [.command, .option]
        fileMenu.addItem(withTitle: "Close Folder", action: #selector(EditorWindowController.closeFolder(_:)), keyEquivalent: "")
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        openRecentMenu = NSMenu(title: "Open Recent")
        openRecentMenu.delegate = self
        recentItem.submenu = openRecentMenu
        fileMenu.addItem(recentItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Save", action: #selector(EditorWindowController.saveDocument(_:)), keyEquivalent: "s")
        let saveAs = fileMenu.addItem(withTitle: "Save As…", action: #selector(EditorWindowController.saveDocumentAs(_:)), keyEquivalent: "S")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(withTitle: "Revert to Saved", action: #selector(VideoEditorWindowController.revertDocumentToSaved(_:)), keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Import Media…", action: #selector(VideoEditorWindowController.importMedia(_:)), keyEquivalent: "i")
            .keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(withTitle: "Export Video…", action: #selector(VideoEditorWindowController.exportVideo(_:)), keyEquivalent: "E")
            .keyEquivalentModifierMask = [.command, .shift]
        // Handing the edit to a finishing app (video editor windows; see docs/pro-handoff.md).
        fileMenu.addItem(withTitle: "Open in DaVinci Resolve…", action: #selector(VideoEditorWindowController.openInResolve(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Open in Final Cut Pro…", action: #selector(VideoEditorWindowController.openInFinalCutPro(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Export Timeline (FCPXML)…", action: #selector(VideoEditorWindowController.exportTimeline(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Reveal Clips in Finder", action: #selector(VideoEditorWindowController.revealClipsInFinder(_:)), keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Tab", action: #selector(closeTab(_:)), keyEquivalent: "w")
        let closeWindow = fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "W")
        closeWindow.keyEquivalentModifierMask = [.command, .shift]

        // Edit
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let quote = editMenu.addItem(withTitle: "Copy as Embedded Quote", action: #selector(EditorTextView.copyAsEmbeddedQuote(_:)), keyEquivalent: "C")
        quote.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Duplicate", action: #selector(TimelineView.duplicate(_:)), keyEquivalent: "d")
        // No key equivalent: a bare ⌫ in the menu would take Delete from text
        // fields (the editor handles ⌫ itself, `EditorKeys`).
        editMenu.addItem(withTitle: "Delete", action: #selector(TimelineView.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let find = editMenu.addItem(withTitle: "Find…", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue

        // Format
        let formatItem = NSMenuItem()
        mainMenu.addItem(formatItem)
        let formatMenu = NSMenu(title: "Format")
        formatItem.submenu = formatMenu
        formatMenu.addItem(withTitle: "Bold", action: #selector(EditorTextView.toggleBoldMD(_:)), keyEquivalent: "b")
        formatMenu.addItem(withTitle: "Italic", action: #selector(EditorTextView.toggleItalicMD(_:)), keyEquivalent: "i")
        formatMenu.addItem(withTitle: "Code", action: #selector(EditorTextView.toggleCodeMD(_:)), keyEquivalent: "e")
        formatMenu.addItem(withTitle: "Link", action: #selector(EditorTextView.insertLinkMD(_:)), keyEquivalent: "k")
        formatMenu.addItem(.separator())
        formatMenu.addItem(withTitle: "Toggle Task", action: #selector(EditorTextView.toggleTaskMD(_:)), keyEquivalent: "\r")
        formatMenu.addItem(.separator())
        for level in 1...6 {
            let item = formatMenu.addItem(withTitle: "Heading \(level)", action: #selector(EditorTextView.setHeading(_:)), keyEquivalent: "\(level)")
            item.tag = level
        }
        let clear = formatMenu.addItem(withTitle: "Clear Heading", action: #selector(EditorTextView.setHeading(_:)), keyEquivalent: "0")
        clear.tag = 0
        formatMenu.addItem(.separator())
        formatMenu.addItem(withTitle: "Bigger Text", action: #selector(increaseFontSize(_:)), keyEquivalent: "=")
        formatMenu.addItem(withTitle: "Smaller Text", action: #selector(decreaseFontSize(_:)), keyEquivalent: "-")

        // Go: Wikipedia navigation
        let goItem = NSMenuItem()
        mainMenu.addItem(goItem)
        let goMenu = NSMenu(title: "Go")
        goItem.submenu = goMenu
        goMenu.addItem(withTitle: "Back", action: #selector(EditorWindowController.wikiBack(_:)), keyEquivalent: "[")
        goMenu.addItem(withTitle: "Search Wikipedia", action: #selector(EditorWindowController.searchWikipedia(_:)), keyEquivalent: "l")
        let random = goMenu.addItem(withTitle: "Random Article", action: #selector(EditorWindowController.randomArticle(_:)), keyEquivalent: "r")
        random.keyEquivalentModifierMask = [.command, .option]
        goMenu.addItem(.separator())
        goMenu.addItem(withTitle: "Show Assistant", action: #selector(toggleAgent(_:)), keyEquivalent: "j")
        // Workspaces: Quick Open in the window's workspace, and switching (⌃⌘1…9).
        goMenu.addItem(.separator())
        goMenu.addItem(withTitle: "Quick Open…", action: #selector(EditorWindowController.quickOpen(_:)), keyEquivalent: "p")
        goMenu.addItem(WorkspaceMenu.shared.makeItem())

        // Timeline: the video editor's clip commands, sent down the responder
        // chain to the timeline (`TimelineView`'s actions; the editor window
        // hands them to it when another part has focus). ⌘B, ⌘T, ⌘L and
        // ⌘=/⌘− belong to other menus in note windows; `VideoEditorWindow`
        // routes them here first (`EditorKeys.shortcuts`). Plain keys (⌫, ⇧⌫,
        // A, B, N, D, ⇧Z) aren't menu key equivalents, so they never take
        // typing from text fields.
        let timelineItem = NSMenuItem()
        mainMenu.addItem(timelineItem)
        let timelineMenu = NSMenu(title: "Timeline")
        timelineItem.submenu = timelineMenu
        timelineMenu.addItem(withTitle: "Split Clips at Playhead", action: #selector(TimelineView.splitAtPlayhead(_:)), keyEquivalent: "b")
        timelineMenu.addItem(withTitle: "Ripple Delete", action: #selector(TimelineView.rippleDelete(_:)), keyEquivalent: "")
        timelineMenu.addItem(withTitle: "Add Transition", action: #selector(TimelineView.addTransition(_:)), keyEquivalent: "t")
        timelineMenu.addItem(.separator())
        timelineMenu.addItem(withTitle: "Link Clips", action: #selector(TimelineView.toggleLink(_:)), keyEquivalent: "l")
        timelineMenu.addItem(withTitle: "Disable Clip", action: #selector(TimelineView.toggleClipEnabled(_:)), keyEquivalent: "")
        timelineMenu.addItem(.separator())
        let selectionTool = timelineMenu.addItem(withTitle: "Selection Tool", action: #selector(TimelineView.selectTool(_:)), keyEquivalent: "")
        selectionTool.tag = 0
        let bladeTool = timelineMenu.addItem(withTitle: "Blade Tool", action: #selector(TimelineView.selectTool(_:)), keyEquivalent: "")
        bladeTool.tag = 1
        timelineMenu.addItem(withTitle: "Snapping", action: #selector(TimelineView.toggleSnapping(_:)), keyEquivalent: "")
        timelineMenu.addItem(.separator())
        timelineMenu.addItem(withTitle: "Zoom In", action: #selector(TimelineView.zoomTimelineIn(_:)), keyEquivalent: "")
        timelineMenu.addItem(withTitle: "Zoom Out", action: #selector(TimelineView.zoomTimelineOut(_:)), keyEquivalent: "")
        timelineMenu.addItem(withTitle: "Zoom to Fit", action: #selector(TimelineView.zoomTimelineToFit(_:)), keyEquivalent: "")
        timelineMenu.addItem(.separator())
        timelineMenu.addItem(withTitle: "Show Inspector", action: #selector(VideoEditorWindowController.toggleInspector(_:)), keyEquivalent: "i")
            .keyEquivalentModifierMask = [.command, .option]
        timelineMenu.addItem(withTitle: "Viewer Full Screen", action: #selector(VideoEditorWindowController.toggleViewerFullScreen(_:)), keyEquivalent: "")

        // Window
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let nextTab = windowMenu.addItem(withTitle: "Next Tab", action: #selector(EditorWindowController.nextTab(_:)), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        let prevTab = windowMenu.addItem(withTitle: "Previous Tab", action: #selector(EditorWindowController.previousTab(_:)), keyEquivalent: "[")
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        let nextTabCtrl = windowMenu.addItem(withTitle: "Next Tab (Control)", action: #selector(EditorWindowController.nextTab(_:)), keyEquivalent: "\t")
        nextTabCtrl.keyEquivalentModifierMask = [.control]
        nextTabCtrl.isAlternate = false
        nextTabCtrl.isHidden = true
        let prevTabCtrl = windowMenu.addItem(withTitle: "Previous Tab (Control)", action: #selector(EditorWindowController.previousTab(_:)), keyEquivalent: "\t")
        prevTabCtrl.keyEquivalentModifierMask = [.control, .shift]
        prevTabCtrl.isHidden = true
        windowMenu.addItem(withTitle: "Move Tab to New Window", action: #selector(EditorWindowController.moveTabToNewWindow(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }
}
