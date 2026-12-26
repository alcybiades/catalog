# Finder and the folder path in the sidebar

- Right-clicking any file or folder in the sidebar or the icon browser offers
  **Show in Finder**, which selects it in its folder. Media files keep their
  copy and quote items above it (`ImageClipboard.fileMenuItems(for:)`). In the
  sidebar's empty space it applies to the selected row, else the root folder.
- The folder icon at the sidebar's bottom left opens the folder in Finder.
- The path beside it copies the full path (not the "~" form shown) when
  clicked. "Path copied to clipboard" stands in for the path for 1.6 seconds
  and is announced to VoiceOver.

The footer is `SidebarPathFooter`. Its `pasteboard` and `openInFinder` are
replaced in the workspace suite, so tests touch neither the clipboard nor
Finder.
