# Catalog

Catalog is your go-to tool for browsing and editing agent filesystems natively on Mac. It features a built-in agent that can modify any file and natively embed Wikipedia articles for research tasks.

### Write and edit, with an agent beside you

![Editing a note with the assistant open](docs/1.png)

Notes render as you type, Obsidian-style. Markdown syntax is hidden except on
the line you're editing. Click the chat button in the lower right (or press
⌘J) to open the assistant. It can see the open page and edit files in your
folder. Its edits play into open notes as it works, typed in place and
briefly highlighted, as one undoable step; unsaved edits of yours elsewhere
in the note are kept. Drag the panel to the window's
right edge to dock it as a sidebar.

### Read Wikipedia natively

![Wikipedia articles in Catalog](docs/2.png)

Articles render natively, including infoboxes, figures, tables, and math.
They open as ordinary tabs, and the assistant can work from them and write
what it finds into your notes. Click a link to follow it in the same tab,
⌘-click to open it in a new tab in the background, or ⌘⇧-click to open it in
a new tab and switch to it. Article links in the assistant's replies work the
same way.

To jump to another article, click the search button at the upper right of an
article (or press ⌘L): it opens into a search field, with suggestions as you
type. Return opens the article in place, ⌘Return in a background tab, and
⌘⇧Return in a new tab. Escape or a click elsewhere closes it.

![Wikipedia articles next to a project folder](docs/3.png)

### Browse folders, images, PDFs, video, 3D models and documents

![A note with an image, and an image gallery](docs/4.png)

The sidebar shows `~/Documents` until you open a folder. **Files** shows the
folder's file tree, and **Media** shows a gallery of every image under a
folder. Notes can embed images inline.

Catalog opens Markdown and plain-text notes, images, PDFs, video and audio,
3D models, and Word and Pages documents (read-only). A PDF opens in a tab with PDFKit: its pages scroll
continuously, fit to the width, on the theme's background. Pinch or press ⌘= / ⌘− to zoom and ⌘0 to fit the width
again. Text selects and copies, ⌘F finds, Contents lists the PDF's bookmarks,
and the status line shows the page and the file's size. A password-protected
PDF asks for its password, and a PDF that changes on disk reloads on the same
page. In the icon browser and the assistant's replies a PDF shows its first
page, and `![](report.pdf)` (or `![[report.pdf]]`) in a note embeds that page
with its page count; click it to open the PDF.

Videos (anything AVFoundation plays: mov, mp4, m4v, …) open in a tab with
Catalog's own player, fit to the window and turned upright for phone footage.
Space or a click plays and pauses; the bar along the bottom scrubs smoothly
and shows the time, volume and mute, loop and full screen (F, or double-click
the picture). ← / → step a frame, J / K / L shuttle backward, stop and forward
(press again for 2×, 4×, 8×), ↑ / ↓ change the volume and M mutes. The controls
fade while a video plays and come back when the pointer moves. The status line
shows the duration, picture size, frame rate, codec and file size. A tab
remembers where it was left when you switch away (it pauses) or move it to
another window, a file that changes on disk reloads in place, and one macOS
can't play says so and offers to open it elsewhere. Audio files (m4a, mp3, wav,
aiff, …) play in the same player over their artwork or waveform. In the icon
browser a video shows a poster frame from a little way in, with its duration,
and audio its artwork or a waveform; `![](clip.mp4)` in a note embeds the
poster with a play button and the duration, and clicking it opens the video.
Video edit projects (`.cve`) open in the video editor; until the editor ships,
opening one says it isn't available in this build. When the editor is
available, a video tab has an **Open in Editor** button.

A 3D model opens in an interactive viewport (SceneKit) on a studio set: soft
lights and reflections, a ground shadow and grid, over a backdrop that follows
the theme. Drag to orbit; two-finger scroll, right-drag or Option-drag to
pan; pinch or a mouse wheel to zoom; double-click (or the frame button) to
frame the model again. The buttons above it switch wireframe, the grid,
auto-rotate, Y-up or Z-up, and play or pause an animation. Meshes without
normals get them; meshes without materials are shown in clay. The status line
shows the vertex and triangle counts, the model's size and the file's size. A
model reloads when it, or its materials and textures, change on disk.

| Format | |
| --- | --- |
| OBJ (with its `.mtl` and textures) | shown |
| USD, USDA, USDC, USDZ | shown, with animation |
| STL (Z-up), PLY (with vertex colours), Alembic | shown |
| glTF, GLB | shown: meshes, nodes and PBR materials (no skins, morphs, animation or Draco) |
| Blender (`.blend`) | converted with Blender when it's installed, else a notice |
| COLLADA (`.dae`) | a notice: macOS 26 no longer reads it |
| FBX | a notice: macOS has no reader |

In the icon browser and the assistant's replies a model shows a render, and
`![](part.obj)` in a note embeds one with a 3D badge; click it to open the
model (Option-click places the caret).

Word (`.docx`, `.doc`, `.dotx`, `.docm`) and Pages (`.pages`, single-file or
package) documents open read-only in a tab, rendered by macOS's own Quick Look
generators (headings, lists, tables and pictures included). The button at the top right opens the document in Word when it's
installed (Pages is in the menu beside it), else in Pages, else in the default
app or Finder. A document saved from Word or Pages while it's open shows again.
The status line shows its kind, word count (Word files) and size. A damaged
file says so and still offers the button; a Pages file Quick Look can't render
shows the preview Pages saved inside it, and a `.doc` that is really RTF shows
its text. In the icon browser and the assistant's replies a document shows its
first page, and `![](report.docx)` in a note embeds that page with a Word or
Pages badge; click it to open the document. The assistant gets a Word
document's text (`read_file` reads it too); a Pages document's text isn't
readable outside Pages.

### Themes

![Plasma, Light, and Dark themes](docs/5.png)

Choose Plasma, Dark, Dark Glass, Light, Light Glass, or Paper in Settings (⌘,).
Plasma and the Glass themes are translucent. **System** and **System Glass**
follow macOS's light or dark appearance (Light/Dark and Light Glass/Dark Glass)
and switch live when it changes. See [docs/themes.md](docs/themes.md).

## Install

```
make run       # build, bundle, and launch dist/Catalog.app
make install   # copy to /Applications
make test      # regression tests
```

Requires macOS 26 (Tahoe) and Xcode 26 or newer. The Makefile prefers a full
Xcode install when one is available; set `DEVELOPER_DIR` to use a different
one.

## Assistant

The assistant works in the open folder, or in `~/Documents` when no folder is
open. Choose who answers from the menu at the bottom of the panel:

- **Claude** (Opus or Sonnet), through your Claude subscription, using
  [Claude Code](https://claude.com/product/claude-code).
- **Codex**, through your ChatGPT subscription, using `codex exec`, which is
  sandboxed to the working directory.
- **Claude API**, with an Anthropic API key from Settings.
- **Apple Intelligence**, which runs on device. It answers questions but
  can't edit files.

Claude Code and Codex must be installed, and Catalog looks for them on your
login shell's PATH. If one isn't signed in, the menu offers **Sign In**, which
runs that tool's login in Terminal; Catalog never handles those credentials.
Conversations are shared across windows, and the title menu at the top of the
panel lists them.

The assistant is told which file the open tab shows. With the Claude API, an
open image is attached, and so is an open PDF (once per conversation, again if
it changes) when it's under 20 MB and 600 pages and not password-protected;
its `read_file` tool returns PDFs as documents too. Claude Code and Codex read
the file themselves. A 3D model is named, not attached; a Word document's text is sent with the message. Images, videos, PDFs, models and documents the assistant mentions or its
tools return show under its reply; click one to open it large.

## Tables

GitHub-style pipe tables render as tables, with columns aligned as the
delimiter row says (`:--`, `:-:`, `--:`). Click a cell to edit it in place:
Tab and Shift-Tab move between cells, Return moves down a row (adding one
after the last), and a `|` you type is saved as `\|`. Put the caret on the
delimiter row to edit it. A table wider than the text column reaches out into
the window's margins (rightward first, then both ways), up to the same padding
the text keeps from the window's edges, so a wider window shows more of it;
prose and everything else keep to the column. Wider still, it scrolls
sideways: swipe over it (or Shift-scroll), or move the caret into a hidden
column. Wikipedia tables do the same; tables in embedded quotes keep to their
card.

## Task lists

Task items (`- [ ] to do`, `- [x] done`, with any list marker, at any depth)
show as checkboxes, with done items dimmed and struck through. Click a box, or
press ⌘Return on its line, to check or uncheck it; with several lines
selected, ⌘Return checks them all (or unchecks them, if they're all done), and
on a line that isn't a task it makes one. Return continues a task list with a
new box, and Return on an empty item ends it. Typing `[] ` at the start of a
list item (or a line) makes it a task. The file keeps plain Markdown `[ ]` and
`[x]`, so lists read the same in GitHub and Obsidian.

## Links and references

With a folder open, type `@` or `[[` to reference any file. Catalog uses
standard Markdown links and Obsidian wiki links, so they also work in GitHub,
Obsidian, and other Markdown tools:

```markdown
[Design notes](../notes/Design.md#palette)  relative path, like GitHub
[[Design]]  [[Design|text]]  [[Design#Palette]]  wiki link by note name
```

Click a link to follow it. Option-click a link to put the cursor inside it
instead.

## Embedded quotes

An embedded quote holds a passage from another note, a Wikipedia section, or
an image, in full, with a link back to where it came from. It's an ordinary
blockquote whose last line is the attribution, so it reads the same anywhere:

```markdown
> Watch the light, not the birds.
>
> Patience is most of the method.
> — [Field Guide § Second Section](Field%20Guide.md#second-section)

> Kyoto served as Japan's capital from 794 until 1868.
> — [Kyoto § History](encyclopedia://wiki/Kyoto#History)

> ![Coastline at dusk](Media/coastline.png)
> — [Coastline at dusk](Media/coastline.png)
```

The last line starts with an em dash (`--` also works) and links to a note
(a relative path and a heading slug, as above), a Wikipedia article
(`encyclopedia://wiki/Title#Section_anchor`), or a media file. A Wikipedia
figure quotes as its image (`![…](https://upload.wikimedia.org/…)`), its
caption, and the section's link. A blockquote without that last line is just
a blockquote.

Catalog shows each one as a card with the source beneath it. Click the source
(or ⌘-click anywhere on the card) to open it: the note at that heading with the
passage highlighted, the article at that section, or the image or video. With
the cursor inside, the Markdown shows, dimmed, so you can edit it.

To make one, choose **Copy as Embedded Quote** (⇧⌘C) and paste it into a note:

- **In a note**, select text, then use the selection toolbar's quote button,
  the context menu, or ⇧⌘C. The quote is attributed to the nearest heading
  above it. Pasted into another note, its link is rewritten relative to that
  note; pasted into another app, it carries an absolute path.
- **In a Wikipedia article**, right-click a paragraph or list to quote it, or a
  heading to quote its whole section. ⇧⌘C quotes the selected text; with
  nothing selected it quotes the section you're reading (the menu says
  **Copy Section as Embedded Quote**). Right-click a figure to quote it.
- **For images, videos, PDFs, models and documents**, right-click one in a note, its tab, the
  file tree, or the icon browser, or press ⇧⌘C in its tab. The caption
  starts as the file name; edit the link text to change it.

The assistant knows the format too: ask it to "quote the History section of
this article into my notes" or "pull the second section of Field Guide into
this note." With the Claude API it fetches sections with a
`quote_wikipedia_section` tool.

Images have their own right-click menu everywhere they appear: **Copy Image**
(the full picture, which pastes into other apps), **Copy as Embedded Quote**,
and **Reveal in Finder** or, for Wikipedia images, **Copy Image Address** and
**Open Image in Browser**. Wikipedia captions are selectable.

## Sessions and recovery

Notes autosave as you type. Unsaved drafts, including untitled ones, are kept
in `~/Library/Application Support/Catalog/Recovery/` and come back after a
crash or quit. Your windows, tabs, and folders are restored when you relaunch.

## Shortcuts

| Key | Action |
| --- | --- |
| ⌘B / ⌘I / ⌘E / ⌘K | bold / italic / code / link |
| ⇧⌘C | copy as embedded quote |
| ⌘1–⌘6, ⌘0 | set / clear heading |
| ⌘Return | check / uncheck a task (or make the line one) |
| `/` at line start | slash commands |
| ⌘N ⌘T ⇧⌘T | new window / note / Wikipedia page |
| ⌥⌘O | open folder |
| ⌘J | show or hide the assistant |
| ⌘[ ⌘L ⌥⌘R | Wikipedia back / search / random |
| ⌘Return / ⌘⇧Return in article search | open in a background / new tab |
| ⌘-click / ⌘⇧-click link | Wikipedia link in a background / new tab |
| ⌘= / ⌘− | bigger / smaller text (in a PDF: zoom; ⌘0 fits the width) |
| ⌘F | find |
| Space / ← → / J K L | in a video: play or pause / step a frame / shuttle |

## Testing

`make test` runs the regression tests with separate preferences and recovery
storage, so they don't touch your own settings or drafts. For UI checks,
launch a separate test instance:

```
open -na /Applications/Catalog.app --args --test-mode
```

Each test launch starts with a fresh profile. See `AGENTS.md` for the
scripting flags. `make benchmark-gallery GALLERY=/path` benchmarks gallery
scrolling.
