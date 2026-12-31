# Desktop editor

The canvas fills the window. Use the floating tools on the left to select (V), draw a rectangle (R) or ellipse (O), add text (T), or pan with the hand. Click the zoom percentage to fit the artboard between the open panels. Once you pan or zoom, opening a panel keeps your view in place.

## Layers and selection

Toggle Layers with Shift+S and the inspector with Shift+E. Above the layers, Pages lists the design's pages (see [Pages](#pages)). Layers nests each layer under its frame. The chevrons collapse and expand one frame, Alt-click (Option-click on macOS) or Shift-click on a chevron does it for that frame and every frame inside it, and Collapse all and Expand all in the Layers header fold or open every frame at once.

Selecting a layer on the canvas opens the frames around it in Layers and scrolls its row into view; **Focus in layer view** in the inspector does that again after you scroll away or collapse its frame. Double-click a row to select the layer and center it on the canvas, and press F2 to rename the selected layer.

Press Ctrl+K (⌘K on macOS), or click **Search all pages…** at the bottom, to find a layer or component by name on any page. Each match names its page and the frames it sits in, and an instance names the component it places, so searching for a component also lists its instances. ↑ and ↓ move through the matches; Enter or a click shows that page, selects the layer, reveals it in Layers and centers it, and Escape closes the search without changing anything. The search field in Layers filters the shown page's layers.

Select a shape to arrange, duplicate or delete it from the toolbar beside it. With a shape selected, point at another to see the distances between their edges in design units. Edges that line up show a thin line instead of a zero, a shape inside another shows its four insets, and overlapping shapes show the area they share.

## Pages

In the desktop editor, Pages sits above Layers. Click a page to show it, and Ctrl+PageDown and Ctrl+PageUp (⌘ on macOS) show the next and previous one. The + adds a page with the shown page's artboard size and starts naming it. Double-click a page to rename it, and press Enter to keep the name or Escape to drop it. Point at a page and click its bin to delete it with everything on it, after you confirm. Adding, renaming and deleting pages counts as unsaved work but isn't an undo step, and a deleted page stays in the file until you save.

Each page keeps its own undo history, selection and view, so Undo only takes back steps on the page you see, and switching back finds a page as you left it. With more than one page, the toolbar and the label above the artboard name the page shown. The inspector's Mode switches every page together.

The [AI chat](ai.md) works on the page shown, and doesn't apply a reply that comes back after you switch pages. [Agents over MCP](mcp.md) read and edit the page shown, too: `get_design` lists the pages and says which one that is, `show_page` switches to another, `add_page` and `rename_page` add and name pages, `delete_page` deletes one once you agree in the editor, and `get_source` returns every page.

The [web editor](getting-started.md#web-editor) lists pages above its layers in the same way, and the [Zed extension](zed.md) shows them in the outline with their artboard and layers.

## Comments

In the desktop editor, select one layer and scroll the inspector to **Comments**, or select nothing for the threads on the artboard. Pick what a new comment is about, the layer or one of the properties the inspector shows, or the artboard or its size and background, type it and press Enter to start a thread. Shift+Enter starts a new line in a comment or reply.

Each open thread has Reply, ✓ to resolve it and the bin to delete it. Resolved threads fold to their first comment: the chevron opens them, and ↻ reopens one. Comments are signed with git's `user.name` for the design's folder, or your login name without one, and timed in UTC. Adding, answering, resolving and deleting are each one undo step and unsaved until you save.

The layer list shows how many open threads a layer has, and so does a marker at the top-right corner of the layer on the canvas, or of the artboard. Point at a marker to read the first comment, and click it to select the layer and open the inspector at its comments. The speech bubble in the bottom bar, or Shift+C, hides and shows all markers while you look at the design itself. The web editor keeps threads but doesn't show them.

## Exporting a layer as PNG

Select a component, or any other layer, click the arrow in the toolbar beside it, and pick 1×, 2× or 3×: how many pixels each design unit gets. The sizes stay there for another export until you press Escape or click elsewhere. Ctrl+Shift+E (⇧⌘E on macOS) exports at the size you last picked, which starts at 2×. The PNG holds that layer with everything in it, drawn as on the canvas in the same fonts. A click on the canvas selects the topmost layer, such as a button's label, so pick the component itself in Layers.

The web editor exports the same way: the PNG downloads, drawn by the browser in its own fonts.

The background is transparent: the artboard and the layers around it are left out, and a frame around the layer doesn't clip it. The picture is as large as the layer, and larger only where a shadow, a stroke or a child reaches past its box. A hidden layer exports as if it were shown, while hidden layers inside it stay out. A layer too large for a picture of 16,384 pixels a side or 64 megapixels gets fewer pixels per unit. The status bar names the size in pixels. Export SVG still exports the whole artboard, and [`kann-was-cli export`](terminal.md#write-a-page-or-frame-to-an-svg-or-png-file) writes a whole page or a frame as PNG or SVG.

## Importing Figma files

The desktop editor imports Figma's `.fig` files, the ones **File → Save local copy…** writes in Figma. Choose Open… and pick the file, or start the editor with it: `kann-was Website.fig`. To try it, import [`examples/figma-sample.fig`](../examples/figma-sample.fig): `just run-app examples/figma-sample.fig`. It is a real Figma export from [fig2sketch](https://github.com/sketch-hq/fig2sketch)'s tests, under the MIT license in [`examples/figma-sample.LICENSE`](../examples/figma-sample.LICENSE), with a component, two instances that override it, groups, image fills and vector icons.

The import is a new, unsaved design: Save asks where to put the `.kw` file, and the editor never writes to the `.fig`. Opening a file over unsaved changes asks first, as for any design.

The import keeps what the editor can show. Frames, groups, sections and rectangles become frames, ellipses stay ellipses and text stays text, nested as in Figma, with their position, size, fill, stroke, opacity, corner radius, visibility and locks. Frames that clip their content still clip it. Vector paths, lines, boolean shapes, stars and polygons become `vector` layers with their outline, as do rotated shapes and rectangles with different corner radii, and dashed strokes stay dashed.

Image fills keep their picture, stored once in an `images` token group at the end of the design, and a cropped picture becomes a clipping frame around it. A drop shadow stays a shadow. Text keeps its contents, font, weight, size, letter spacing, color and alignment.

Components become top-level components and their instances refer to them, with overrides and component properties as override blocks, so editing a component still changes its instances. Solid color styles become `colors` tokens.

[`examples/Boarding Pass.fig`](../examples/Boarding%20Pass.fig) is a fuller example: two phone screens of a flight app with photos, a world map, a curved card with a shadow, icons, a dashed tear-off line, a barcode and a QR code. Try it with `just run-app "examples/Boarding Pass.fig"`. Its text uses Inter; the editor uses the font when it's installed and falls back to its own font otherwise.

Each Figma page becomes a [page](#pages) of the design, in Figma's order and under its name, with an artboard around its layers in the page's background. Empty pages are left out, and two pages of one name get a number after the second. Components that instances use but that sit inside a frame or come from a library are placed in a column on a page of their own, Components. A nested component's original place then shows an instance of it.

What the editor can't keep yet is listed in the comments at the top of the design, and Open… shows the same list after importing. That includes gradients, which keep their first color, tiled image fills, which turn gray, and inner shadows, blurs and extra shadows, which are dropped. Italics, auto layout, rotated text and frames, masks, blend modes and swapped nested instances aren't kept either. The web editor doesn't import `.fig` files yet, and its canvas doesn't draw backdrop blur.

## Tracking designs in git

The desktop editor tracks a saved design with the git repository it sits in. Saves add up as uncommitted changes, also across closing and reopening the design, until you commit them. Nothing is committed or pushed on its own.

![Save moves unsaved edits from the editor into the .kw file, and Commit moves saved changes into your repository. You push to the remote with git; kann-was never does.](diagrams/git-tracking.excalidraw.svg)

Click the branch button beside Save, or press Shift+G, to open Changes. A blue dot on the button means saved changes are waiting for a commit. The panel keeps two kinds of changes apart:

- **Unsaved edits** are only in the editor. Save them (Ctrl+S, ⌘S on macOS) to add them to the changes.
- **Saved, not committed** counts the lines added and removed since the design's last commit, and shows them below as a diff.

Write a message and click Commit, or press Enter. The commit holds the design file as saved and nothing else: other files you changed or staged stay as they were, and your unsaved edits wait for the next save. Commit stays off while there are unsaved edits. It also refuses when git is in the middle of a merge, rebase or cherry-pick, and when `.gitignore` excludes the design, and says why.

When the design's folder isn't in a repository, Changes offers Start tracking, which creates one in that folder, as `git init` does, after you confirm. It adds and commits nothing. The web editor doesn't track designs in git.

kann-was works on the repository with [libgit2](https://libgit2.org), built into the app, so git doesn't need to be installed. It reads git's configuration, so set `user.name` and `user.email` before the first commit, or `GIT_AUTHOR_NAME` and `GIT_AUTHOR_EMAIL`. **Commits from kann-was run no hooks and aren't signed**, even when the repository has hooks or sets `commit.gpgsign`; commit with git when you need those. kann-was never pushes, so push with git as usual.
