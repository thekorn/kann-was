# Design files

Designs are `.kw` files: plain UTF-8 text that diffs and merges well in Git. The first line is `kannwas 2`, the format version.

`.kannwas` is the older, deprecated extension for the same format. The editors, the language server and Zed still open, import and save `.kannwas` files, and saving one keeps its name; only new designs default to `.kw`. To move a design over, rename the file and update the `import` lines that name it.

## Tokens and components

![Tokens such as colors.ink feed the button component. Its two instances, “Start editing” and “Maybe later”, follow the component except for their own labels and colors.](diagrams/components.excalidraw.svg)

The format, modeled on the [Elyx format](https://elyx.design/docs/get-started/the-elyx-format), keeps the structure of a design. It has named token groups for colors, numbers and strings, and layers nested in frames. Any top-level layer is a component: an instance names it after `:` and lists only what differs, including overrides of its children's properties. [`examples/components.kw`](../examples/components.kw) shows all of it, and [`examples/poster.kw`](../examples/poster.kw) is the example the editor starts with:

```text
colors = tokens {ink: #1F1B16, coral: #FF6B4A, accent: coral}

export button = frame {
  width: 220,
  height: 64,
  fill: colors.ink

  label = text {top: 20, width: 220, height: 24, contents: "Button", align: .center}
}

cancel = frame : button {
  left: 250,
  label {contents: "Maybe later"}
}
```

## Layers and effects

Layers are `frame`, `ellipse`, `text` and `vector`. A vector draws an SVG `path` whose coordinates run from 0 to 1 across its box, so it stretches with the layer: `tick = vector {width: 24, height: 24, path: "M0 0.5L0.4 0.9L1 0.1", stroke: colors.ink, stroke-width: 2, stroke-dash: 4, stroke-gap: 2}`. `stroke-round: true` gives its stroke round ends and corners, as `stroke-linecap` and `stroke-linejoin` `round` do in SVG.

Frames and ellipses can show a picture with `image`, a PNG or JPEG `data:` URL usually kept in a token group, and `image-fit: .cover`, `.contain` or `.stretch`. A frame with `clip: true` cuts its children to its box.

A frame with `backdrop-blur: 12` blurs what lies under it where it shows through, as CSS's `backdrop-filter: blur(12px)`, so a translucent fill reads as frosted glass. Frames, ellipses and vectors cast a drop shadow with `shadow` (a color), `shadow-x`, `shadow-y` and `shadow-blur`.

Frames and ellipses fade their fill in from transparent at an edge with `fade-top`, `fade-bottom`, `fade-left` and `fade-right`, each the fraction of the layer the fade covers, from 0 to 1: `fade-top: 0.4` draws CSS's `linear-gradient(to bottom, transparent, <fill> 40%)`. Edges can fade together, and the stroke and picture don't fade. A frame's `backdrop-blur` fades with its fill, as CSS's `mask-image` fades a `backdrop-filter`, for a blur that sets in gradually over a picture.

`gradient` draws CSS gradients over the fill, under the picture and stroke: `gradient: "linear-gradient(123deg, #FFF2ED 5%, #E9ECFF 92%)"`. It takes `linear-gradient` with an angle or `to` a side or corner, and `radial-gradient` with sizes, `circle`, an extent such as `closest-side` and a position after `at`. List several, separated by commas, the first on top. Stops are hex colors, `rgb()`, `white`, `black` or `transparent`, at `%` or design units. A transparent stop fades its neighbors' colors out, as CSS does.

## Text and wrapping

Text takes `font-family`, `font-weight` (1 to 1000, as in CSS), `italic: true`, `letter-spacing` and `line-height` (a multiple of the size, 1.2 unless set, as in CSS) besides its size. `text-indent` starts the first line that far in, as in CSS, and the other lines keep to the left edge. It makes room for a badge or icon drawn over the start of a headline, the same in every font. Spaces don't do that reliably, because their width depends on the font: some fonts draw an en space no wider than a normal space.

With `wrap: true` a text layer's lines also break where the next word no longer fits its width, after a space or a hyphen inside a word, as CSS wraps text. `text-wrap-style` chooses the breaks as Chromium does for CSS's property of that name: `.auto` (the default) fills each line in turn, `.balance` evens out the lines of a heading of up to six lines, keeping their number, and `.pretty` rearranges a paragraph's last four lines when its last line would be one short word. Both weigh each line's leftover room against hyphens and a lone last word, as Chromium does. A soft hyphen (U+00AD, HTML's `&shy;`) marks where a word may break; it draws as `-` only where a line breaks there.

`strong-weight: 700` makes `**…**` in the contents mark words drawn at that weight, such as a bold topic that starts a sentence: `contents: "**Live** The vote is on"`. `strong-family` and `strong-size` set those words in a font and size of their own, on the line's baseline, as a news site sets a sans-serif lead-in in a serif paragraph: `strong-family: "Inter", strong-size: 16`. Without `strong-weight`, `**` is plain text. SVG export breaks wrapped lines with widths it estimates, since it has no font at hand.

## Modes and themes

A mode gives tokens other values, such as a dark theme or another brand's colors, and `mode` on the artboard draws the design in one. Layers keep referring to the same tokens, so one file holds every mode:

```text
dark = mode {
  colors.ink: #F5F1EA,
  colors.paper: #1F1B16
}

artboard {width: 1280, height: 800, background: colors.paper, mode: "dark"}
```

A mode names each token it changes by its group, and its values may refer to other tokens. With nothing selected, the inspector lists the design's modes under Mode, and picking one draws the design in it. Default is the tokens' own values. The pick is saved as `mode` on the artboard; undo starts afresh after it.

## Auto layout

A frame with `reflow: true` has auto layout: its content flows as in CSS. A wrapping text in it is as tall as its lines, so when it takes a line more or less than its box holds, as in a wider font, another mode's fonts or after an edit, the layers below it move down or up by as much, and the frame grows or shrinks with them. A frame that grows moves what lies below it in a frame with `reflow` too. Layers beside the text, such as an icon in the same row, stay where they are, and a layer below two texts side by side moves by the larger change.

An inline mark, such as the dot before a link, flows with the words too: give it `inline: true`, and a text in the same frame leaves room for it as wide as the mark where its contents say `{{name}}`, on one line with the word after it. The mark sits in that room, at the top of the line, its own layers with it, wherever the words wrap.

`underline-thickness` makes `__…__` in a text's contents mark underlined words, the markers left out, `underline-offset` below the baseline in `underline-color`, or the text's color: `contents: "Follow it in our {{dot}}__live ticker__."`.

The file keeps the positions you gave the layers: saving writes them, not where auto layout moved them, and a layer you move by hand moves from there. The web editor doesn't reflow, place marks or draw underlines yet.

## Saving and validation

The editor still works on a flat list of layers, so saving merges your edits back into that structure. A field you change is written where it belongs: on the instance when you edit an instance, or on the component, which every instance that doesn't override the field follows on reopen. Fields you don't touch keep their token references. A deleted layer that instances still need is kept hidden instead of removed. A deleted frame passes its children up, and a deleted instance turns its remaining parts into plain layers. New layers go inside their frame, or at the top level.

The editor refuses any file it couldn't save without losing something, and names the line and the reason. That includes unknown or circular references, values of the wrong type, and Elyx constructs it can't keep yet, such as `padding` or a variant in another file. It also refuses a file whose first line names another format version, and keeps the open design. New, blank and example designs save in the same format.

## Variants

Variants group versions of one component, such as a danger and a loading state of a button, as in [Elyx](https://elyx.design/docs/design-system/variants). A variant is an instance of its base that the base lists in `@variants(...)`, so it holds only what differs, and a change to the base reaches every variant:

![The base button has two variants: danger with its own fill, and loading without the glyph. pressed-danger is a variant of danger. Changes flow down, except where a variant sets its own value.](diagrams/variants.excalidraw.svg)

```text
@variants(danger, loading)
export button = frame {
  width: 160,
  height: 48,
  fill: colors.accent

  glyph = frame {left: 16, top: 16, width: 16, height: 16, fill: colors.paper}
  label = text {left: 40, top: 14, width: 104, height: 20, contents: "Save"}
}

@variants(pressed-danger)
danger = frame : button {left: 200, fill: colors.danger}

pressed-danger = frame : danger {left: 400, fill: colors.danger-dark}

loading = frame : button {
  left: 600
  glyph {visible: false}
  label {contents: "Saving…"}
}
```

- **Where variants live:** in the base's file, as its top-level layers. Each layer lists only its direct variants, so `pressed-danger`, a variant of `danger`, builds on `danger` and through it on `button`. A layer is a variant of one layer at most.
- **Using them:** an instance names a variant as it names any component, `stop = frame : danger {}`. A file that imports the base can use its variants too, exported or not: `frame : Button.danger`. Only the base needs `export`.
- **A nested instance:** `@with-variant(...)` above an override block switches an instance inside a component to another member of its variant family, the base or any variant of it, without touching the component. The instance keeps its own position and the overrides written for it, which apply over the variant:

  ```text
  delete-dialog = frame : toolbar {
    @with-variant(Button.danger)
    discard {label {contents: "Delete"}}
  }
  ```

- **Keep the structure:** instances can't add or remove layers, so every variant has its base's layers. Hide a part a variant doesn't need with `visible: false`, as `loading` does with its glyph. When a version needs other layers, make it a component of its own.
- **Saving** keeps `@variants` and `@with-variant`. Deleting a variant in the editor removes it from its base's list. A variant that something still uses stays in the file, hidden, as a used component does.

The editor refuses `@variants` that names a layer that isn't an instance of the base, or that sits in another file, and `@with-variant` that names a layer outside the nested instance's family. Search all pages marks a variant as one and says how many variants a component has, and `list_components` tells agents the same.

To switch an instance to another variant, select it and pick one under Variant in the desktop editor's inspector. That also works for an instance inside another one, which saves as `@with-variant`. The switch is one undo step: the instance and its parts take the variant's values, except those you changed since the last save, and layers on the page that build on the instance follow it.

The web editor has no picker, and no editor creates variants yet: write them in the file, where Zed completes their names, or ask an agent to. [`examples/library/button.kw`](../examples/library/button.kw) registers its quiet button as a variant, and [`examples/dialog.kw`](../examples/dialog.kw) uses it.

## Pages

A design can hold several pages, each a canvas of its own with its own artboard, layers, comment threads, selection and undo history. Pages share what belongs to the whole file: token groups, modes and imports stay at the top level, and every page draws from them. [`examples/pages.kw`](../examples/pages.kw) is a sign-in flow on three pages:

```text
colors = tokens {ink: #1F1B16, paper: #F5F1EA}
dark = mode {colors.paper: #1F1B16}
artboard {mode: "dark"}

page "Sign in" {
  artboard {width: 390, height: 844, background: colors.paper}

  submit = frame : button {top: 380}
}

page "Components" {
  artboard {width: 640, height: 240}

  export button = frame {width: 342, height: 56, fill: colors.ink}
}
```

- **Pages:** `page "Title" { … }` holds at most one `artboard` and any layers, with their instances, overrides and threads. A title is any text on one line, and no two pages share one. Pages appear in the order the file writes them, and the editor opens on the first.
- **What stays at the top level:** imports, token groups and modes. A file with pages has no layers outside them. The mode the design is drawn in belongs to the whole file, so it goes on a top-level `artboard` that holds only `mode`, and a page's artboard can't set it.
- **Names:** layer names are one namespace for the whole file, so no two top-level layers on different pages share a name, and an instance on one page can use a component from another. Changing the component changes every page that uses it.
- **Designs without pages** are one page, called Page 1, and save exactly as before. A design is written in pages once it has a second page or its page gets a name: its artboard and layers then move into the first page, and its tokens, modes, imports and `mode` stay at the top level.
- **Older versions of the editor** refuse files with pages and name the line, so they never drop a page silently.

See [Pages in the desktop editor](editor.md#pages) for shortcuts and how to add, rename, or delete a page.

## Splitting a design into files

A design can import other design files, so tokens and components live in files of their own, as in a component library's source, and one board brings them together. [`examples/dialog.kw`](../examples/dialog.kw) builds a dialog from [`examples/library/tokens.kw`](../examples/library/tokens.kw) and [`examples/library/button.kw`](../examples/library/button.kw):

```text
import "library/tokens.kw"
import "library/button.kw" as Button

discard = frame : Button.button {
  left: 208,
  label {contents: "Discard"}
}
title = text {contents: "Discard changes?", fill: colors.ink}
```

![dialog.kw imports library/button.kw as Button and library/tokens.kw, and button.kw imports tokens.kw. The dialog can use colors.ink, Button.button and Button.quiet.](diagrams/imports.excalidraw.svg)

- **What a file shares:** only what it marks `export`: components, token groups and modes. Its other layers and tokens stay private.
- **Names:** with `as Button`, a file's exports are `Button.button` and `Button.colors.ink`. Without `as`, they keep their own names, such as `colors.ink`. A file sees only the files it imports itself, not what those import in turn. One name for two things in a file is an error, whether declared, an alias or brought in by an import.
- **Paths:** relative to the importing file, with `/` between folders, and `..` to go up: `button.kw` in `library/` imports `tokens.kw` beside it. A path names the file with its extension, `.kw` or `.kannwas`, and one design may import files of both. A file imported along several paths is read once.
- **Drawing:** importing draws nothing. A file's own layers draw only when that file is open, so each file still opens and edits on its own, with its own artboard. A board places what it imports as instances, and an instance's override blocks reach the children of an imported component by their names.
- **Modes:** a design's modes are its own plus the exported modes of every file it imports, directly or through other files. Modes of one name are one mode, so a token file can define `dark` for its tokens and the board's Mode switch lists `dark` once. Two modes of one name may not set the same token.
- **Saving:** saving writes only the open file. Edits to an imported component's parts become override blocks in the open file, and the imported files never change. To change a component everywhere, open its file.

The editor refuses a design whose imports it can't read, and names the file and line: a missing file, a file that imports itself through others, or a name used twice. The web editor can't read other files, so it refuses designs that import any.

## Comment threads

A layer can carry [comments](editor.md#comments) about itself or about one of its properties. Each thread sits in the body of the layer it's about, after its properties:

```text
export button = frame {
  fill: colors.ink,
  corner-radius: 32

  thread {
    comment {by: "thekorn", at: "2026-12-21T09:14:00Z", text: "64 tall feels heavy on mobile."}
  }

  thread fill {
    resolved-by: "thekorn", resolved-at: "2026-12-22T08:30:00Z"
    comment {by: "mia", at: "2026-12-21T10:02:00Z", text: "Ink fails contrast on the dark card."}
    comment {by: "thekorn", at: "2026-12-21T11:40:00Z", text: "Dark mode maps it to coral now. OK?"}
  }
}
```

- **What a thread is about:** `thread { … }` is about the layer, and `thread fill { … }` about that property, which must be one the layer can have. Threads go in layers, in an instance's override blocks to talk about one instance's part, and on the artboard.
- **Comments:** one `comment {by, at, text}` per line, oldest first, replies at the end. `at` is a UTC time to the second, ending in `Z`. A thread holds at least one comment.
- **Resolving:** a whole thread is resolved, not single comments. `resolved-by` and `resolved-at` come together, on the thread's first line. Reopening removes that line. Resolved threads stay in the file until someone deletes them.
- **What keeps them:** a thread belongs to the layer it's written in. Saving, renaming the layer, editing its properties and moving it keep it. Deleting the layer deletes its threads, and a duplicate starts without any. An instance shows only its own threads, not its component's, and threads in imported files stay there.
- **Merging in Git:** each comment is one line, so threads on different layers merge cleanly. Two replies added to the same thread at once conflict; keep both lines.
- **Reserved word:** `thread` opens a thread inside a body, so no child layer may be named `thread`. New layers named so get `thread-2`.

Older versions of the editor refuse files with threads and name the line, so they never drop them silently.
