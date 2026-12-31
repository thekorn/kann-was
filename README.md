<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-lockup-on-dark.svg">
    <img src="assets/logo-lockup.svg" alt="kann-was logo" width="480">
  </picture>
</p>

# kann-was

A design tool built with Zig and NanoUI.

## Run it with Nix

With [Nix](https://nixos.org/download) and flakes enabled, start the editor without cloning or setting anything up:

```sh
nix run git+ssh://git@github.com/thekorn/kann-was
nix run git+ssh://git@github.com/thekorn/kann-was -- design.kw   # open a design
```

The repository is private, so Nix fetches it with your Git credentials. The shorter `github:thekorn/kann-was` works only with a GitHub token in `access-tokens` in `nix.conf`, or after the repository is public.

In a checkout, `nix run .` does the same with your local sources, and `nix build` puts the app in `./result/bin/kann-was`. The flake builds with the same Zig as the development environment and wraps the app with the GTK 4, OpenGL, and X11 libraries NanoUI loads at startup on Linux. Builds on macOS have not been tested yet.

The Nix code lives in `nix/`: `nix/zig.nix` pins Zig for both the flake and devenv, and `nix/package.nix` builds the app. When the dependencies in `build.zig.zon` change, set `hash` in `nix/package.nix` to `lib.fakeHash`, run `nix build`, and copy the hash Nix reports. `nix flake update` moves the flake to newer packages; it has its own `flake.lock`, separate from `devenv.lock`.

## Mac app

On a Mac, build the editor as an app, `zig-out/KannWas.app`, with the kann-was icon:

```sh
just mac-app             # in the devenv shell
open zig-out/KannWas.app
```

`just mac-app` runs `zig build app -Doptimize=ReleaseFast -Dtarget=native-macos.13.0` and then signs the app ad hoc with `codesign --sign -`. Without the target, Zig builds for the macOS it runs on, and older Macs refuse the app. The app runs on the Mac's own processor: Apple silicon or Intel, whichever built it. It isn't signed with a Developer ID or notarized, so on another Mac, right-click it and choose Open the first time, or run `xattr -dr com.apple.quarantine KannWas.app`.

Copy the app anywhere, such as `/Applications`. It declares `.kw` designs and `.kannwas` designs from before as its documents, so double-clicking one in the Finder, or `open design.kw`, opens it in the app. When the open design has unsaved edits, it asks first, as Open does. The icon, `assets/KannWas.icns`, is `assets/app-icon-1024.png` with its corners cut round and set in the 824-pixel tile of macOS icons, made with `sips` and `iconutil`. `zig build app` fails on other systems, and `zig build` alone leaves the app out everywhere.

The app also holds `kann-was-mcp`, the MCP server for agents (see [Letting agents work on a design](#letting-agents-work-on-a-design-mcp)). The Finder can't pass `--mcp`, so start the app with it from a terminal, then add the bundled server to your client by its full path:

```sh
open -a /Applications/KannWas.app --args --mcp
amp mcp add kann-was -- /Applications/KannWas.app/Contents/MacOS/kann-was-mcp
claude mcp add kann-was -- /Applications/KannWas.app/Contents/MacOS/kann-was-mcp
```

## Desktop editor

The canvas fills the window. Use the floating tools on the left to select (V), draw a rectangle (R) or ellipse (O), add text (T), or pan with the hand. Click the zoom percentage to fit the artboard between the open panels. Once you pan or zoom, opening a panel keeps your view in place.

Toggle Layers with Shift+S and the inspector with Shift+E. Above the layers, Pages lists the design's pages (see [Pages](#pages)). Layers nests each layer under its frame. The chevrons collapse and expand one frame, Alt-click (Option-click on macOS) or Shift-click on a chevron does it for that frame and every frame inside it, and Collapse all and Expand all in the Layers header fold or open every frame at once. Selecting a layer on the canvas opens the frames around it in Layers and scrolls its row into view; **Focus in layer view** in the inspector does that again after you scroll away or collapse its frame. Double-click a row to select the layer and center it on the canvas, and press F2 to rename the selected layer. Press Ctrl+K (⌘K on macOS), or click **Search all pages…** at the bottom, to find a layer or component by name on any page. Each match names its page and the frames it sits in, and an instance names the component it places, so searching for a component also lists its instances. ↑ and ↓ move through the matches; Enter or a click shows that page, selects the layer, reveals it in Layers and centers it, and Escape closes the search without changing anything. The search field in Layers filters the shown page's layers. Select a shape to arrange, duplicate or delete it from the toolbar beside it. With a shape selected, point at another to see the distances between their edges in design units. Edges that line up show a thin line instead of a zero, a shape inside another shows its four insets, and overlapping shapes show the area they share.

### Exporting a layer as PNG

Select a component, or any other layer, click the arrow in the toolbar beside it, and pick 1×, 2× or 3×: how many pixels each design unit gets. The sizes stay there for another export until you press Escape or click elsewhere. Ctrl+Shift+E (⇧⌘E on macOS) exports at the size you last picked, which starts at 2×. The PNG holds that layer with everything in it, drawn as on the canvas in the same fonts. A click on the canvas selects the topmost layer, such as a button's label, so pick the component itself in Layers.

The web editor exports the same way: the PNG downloads, drawn by the browser in its own fonts.

The background is transparent: the artboard and the layers around it are left out, and a frame around the layer doesn't clip it. The picture is as large as the layer, and larger only where a shadow, a stroke or a child reaches past its box. A hidden layer exports as if it were shown, while hidden layers inside it stay out. A layer too large for a picture of 16,384 pixels a side or 64 megapixels gets fewer pixels per unit. The status bar names the size in pixels. Export SVG still exports the whole artboard.

## Tracking designs in git

The desktop editor tracks a saved design with the git repository it sits in. Saves add up as uncommitted changes, also across closing and reopening the design, until you commit them. Nothing is committed or pushed on its own.

Click the branch button beside Save, or press Shift+G, to open Changes. A blue dot on the button means saved changes are waiting for a commit. The panel keeps two kinds of changes apart:

- **Unsaved edits** are only in the editor. Save them (Ctrl+S, ⌘S on macOS) to add them to the changes.
- **Saved, not committed** counts the lines added and removed since the design's last commit, and shows them below as a diff.

Write a message and click Commit, or press Enter. The commit holds the design file as saved and nothing else: other files you changed or staged stay as they were, and your unsaved edits wait for the next save. Commit stays off while there are unsaved edits. It also refuses when git is in the middle of a merge, rebase or cherry-pick, and when `.gitignore` excludes the design, and says why.

When the design's folder isn't in a repository, Changes offers Start tracking, which creates one in that folder, as `git init` does, after you confirm. It adds and commits nothing. The web editor doesn't track designs in git.

kann-was works on the repository with [libgit2](https://libgit2.org), built into the app, so git doesn't need to be installed. It reads git's configuration, so set `user.name` and `user.email` before the first commit, or `GIT_AUTHOR_NAME` and `GIT_AUTHOR_EMAIL`. **Commits from kann-was run no hooks and aren't signed**, even when the repository has hooks or sets `commit.gpgsign`; commit with git when you need those. kann-was never pushes, so push with git as usual.

## Changing designs with AI

Describe a change in words, or paste a picture of a design, and the desktop editor asks OpenAI to make it on the canvas. It works on text you type and images you paste. There is no voice input.

Start the editor with your OpenAI API key in its environment:

```sh
OPENAI_API_KEY=sk-… kann-was design.kw
OPENAI_API_KEY=sk-… just run-app design.kw   # from a checkout
```

The editor reads the key once at startup and keeps it in memory only: never in a file, the design or the logs. Without it, the chat says how to set it and sends nothing. The chat's header shows the model it asks next to the OpenAI pill. The model is `gpt-6.2-sol` ([OpenAI's model page](https://developers.openai.com/api/docs/models/gpt-6.2-sol)), and `OPENAI_MODEL` picks another one that supports Structured Outputs on the Responses API.

Open the chat with **Ask AI** in the bottom bar, the sparkle button beside a selection, or Ctrl+J (⌘J on macOS). Write what you want and press Enter. Shift+Enter starts a new line:

- "Make the sun amber and a bit bigger"
- "Add a caption under the hill"
- "Which fonts does this design use?"

The line under the message field shows what a request is about: the selected layers, or the whole design when nothing is selected. Follow-ups such as "now make it bolder" work, because the chat sends the earlier turns about the open design with each request.

To build a design like a screenshot or a sketch of a screen, copy the image and paste it into the message field with ⌘V on macOS or Ctrl+V on Linux. A preview appears above your message, and its × removes it. Add words such as "Build me a design like this, with our colors", or send the image alone. The reply builds the image as a new frame of named, nested layers and text you can edit like any other, as one undo step. Photos, icons and gradients become placeholders or approximations, and the reply says which. When the clipboard holds text as well as an image, as it does after copying from a document, the paste is text, as everywhere else. A message takes up to 8 PNG, JPEG, WEBP or still GIF images, each at most 10 MB and 20 MB together. The chat says why it refuses one. Pasted images stay in memory until you send them. Sending, or opening another design, drops them. They are never logged or written to the design.

**What leaves your computer:** nothing while you type. When you press Send, the editor sends OpenAI your message with the images pasted into it, the earlier messages and replies about this design, and a description of the design as it is at that moment. Images go only with the message they were pasted into: a follow-up such as "make the button green" sends text only, and the model then sees the design it built, not the image again. Paste the image again to compare against it. The description holds the selected layers in full, every layer with its position and style (the top levels only, past 400 layers), and the text you are typing on the canvas. It names the design's file, but not its folder. Requests ask OpenAI not to store them (`store: false`).

While a request runs, the chat counts the seconds and the layers it is about show "AI is working…". You can keep working, and the round button stops the request. The reply then applies as one undo step: Undo in the chat, the toolbar's undo, or Ctrl+Z (⌘Z on macOS) on the canvas or in the empty message field take all of it back at once. With text in the field, Ctrl+Z undoes your typing instead. A question gets an answer and changes nothing. If OpenAI's operations don't fit the design, nothing changes, and the chat says why. AI edits stay unsaved until you save.

The editor doesn't apply a reply when you changed the design while it was on its way. That covers an edit, an undo, or another design you opened. It also doesn't apply a reply to a request you stopped. The chat says so, and you can send the request again. Selecting other layers doesn't count as a change. The chat can only change the design: it has no access to files, git or anything else on your computer.

To try the chat without a key, start it on the example design with the recorded replies in `examples/ai-mock.json`. The chat then shows **Mock replies** and makes no network request:

```sh
KANN_WAS_AI_MOCK=examples/ai-mock.json just run-app
```

Select the sun and send any message. The replies come in order, whatever you write: the sun turns amber, a caption appears, a question about fonts gets an answer, two slow replies let you try Stop and editing while a request runs, and the last one is OpenAI's rate limit.

`examples/ai-mock-image.json` does the same for images. Start a new design (Ctrl+N or ⌘N), copy `examples/sign-in-reference.png` and paste it into the chat. Any message then builds that phone sign-in screen as 10 layers, and the next one turns its button green:

```sh
KANN_WAS_AI_MOCK=examples/ai-mock-image.json just run-app
```

The web editor has no AI chat.

## Logs

The desktop editor writes errors to stderr, one line each, and stays quiet otherwise. When git fails, the line names the operation, the design's folder and libgit2's message, which the Changes panel shows too:

```text
error(git): git commit failed in /home/me/designs: Author identity unknown: set user.name and user.email
```

Failures to open, save, import or export a file are logged with the file's full path. Start the editor with `--verbose` to also see what it did and every git operation, with how long it took:

```sh
kann-was --verbose design.kw
just run-app --verbose design.kw   # from a checkout
```

Logs name files, folders and libgit2's messages. They never hold a design's contents, a diff or a commit message. For the AI chat they say how a request went, such as "AI request sent with 2 earlier turns, 1 selected layers and 1 images" or "AI request failed: rate_limited". They never hold the API key, your messages, pasted images or the replies. With `--mcp` the editor prints the socket path either way.

## Dev tools

Start the desktop editor with `KANN_WAS_DEVTOOLS=1`, in a debug or release build, to show its frame rate above the bottom bar. The overlay is off by default:

```sh
KANN_WAS_DEVTOOLS=1 just run-app design.kw
```

It shows the frame rate and a timeline of the last 90 frames. A frame's time runs from when the editor starts building it to when it has painted it. Frames within the 60 FPS budget of 1000/60 ms are green, and longer ones are red, reaching past the line halfway up. The frame rate is 1000 divided by the average time of the last 30 frames, so higher is better, and the time the editor waits for input between frames never counts against it. Drag the overlay anywhere in the window, and it stays where you drop it until the editor closes. Pressing it only moves it, and the wheel scrolls what is under it.

## Web editor

The editor also runs in the browser. The document and canvas logic are the same Zig code as the desktop app, compiled to WebAssembly (`src/wasm.zig`, with its JavaScript API in `web/bridge.js`). WebGL draws the canvas (`web/renderer.js`), and the toolbar, layers, inspector and status bar are HTML and JavaScript (`web/app.js`). The web editor keeps its fixed panels and opens the same example poster. It opens, saves and exports the same `.kw` and SVG files, and `.kannwas` files from before.

`zig build` builds it into `zig-out/web/` along with the desktop app, and `zig build web` builds only the web editor. `just run-web` builds it and serves that directory, and you open it in a browser that supports WebGL 2:

```sh
just run-web        # then open http://localhost:8000
just run-web 8080   # serve on another port
```

Any static file server works for `zig-out/web/`; `just run-web` uses `python3 -m http.server`.

Opening `index.html` straight from disk doesn't work, because browsers load WebAssembly and JavaScript modules only over HTTP. Save, Export SVG and Export PNG download the file. Open… picks a `.kw` or `.kannwas` file, and you can also drop one on the window. Shortcuts use ⌘ on macOS and Ctrl elsewhere. `web/renderer-test.html` draws the poster without the WebAssembly core, for checking the renderer alone.

## Show a page in the terminal

`kann-was-show` draws one page of a design, or one frame on it, right in the terminal, as the canvas shows it and cut to its artboard or to the frame. The terminal must support the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/), as [Rex](https://superlogical.com/rex), Ghostty and kitty do:

```sh
just show examples/pages.kw               # the first page
just show examples/pages.kw "Sign in"     # the page with that title
just show examples/pages.kw "Sign in" --frame email   # only that frame of the page
just show examples/components.kw --frame card/actions # a frame in another frame
just show examples/pages.kw Welcome --width 60
just show examples/pages.kw --watch       # draws it again when the file changes
just show examples/long.kw --width 80 --watch   # a long page, which scrolls
just show examples/pages.kw --mcp         # and lets agents change the design
just show examples/pages.kw --split right --size 0.4   # in a new Rex pane
kann-was-show design.kw                   # where the Nix package is installed
```

The whole page fits the window. A long page gets small that way, so `--width` draws it that many columns wide instead, and you scroll back to its top. Pages you drew before stay in the scrollback. Without `--mcp` the design is only read. Figma's `.fig` files work too. A title the design doesn't have lists the ones it has.

`--frame` takes the frame's name in the design file, after the names of the frames it is in, as in `card/actions`; a name the page doesn't have lists all its frames. The frame looks as it does on the page, with what is under and over it, and a shadow outside its edges is cut off. It works with all the other options. With `--watch` or `--mcp`, a page that doesn't have the frame, because you switched pages or the frame was deleted, shows whole, and the line under it says so.

With `--watch` the page fills the window until Ctrl+C and is drawn again whenever the design, a file it imports or the window's size changes. The left and right arrow keys switch to the design's other pages, and the line under the page says which one it is. If a save breaks the design, the last good page stays and the line under it says what is wrong. A page that `--width` makes taller than the window scrolls with the wheel or the up and down arrow keys, and keeps its place when it is drawn again. Afterwards the terminal is as it was before.

`--mcp` does what `--watch` does and also lets agents work on the design, with the same tools and the same `kann-was-mcp` as [the desktop editor](#letting-agents-work-on-a-design-mcp). Each change shows in the terminal right away, but is written to the file only when the agent saves. Until then the line under the page says so, the file isn't read again if something else changes it, and Ctrl+C asks for a second one before it drops the changes. The terminal can't ask you anything else, so agents can't delete a page or discard unsaved changes there. They can change a Figma file you opened but not save it: import it in the desktop editor and save it as a `.kw` design first.

In Rex, `--split right`, `left`, `down` or `up` watches the page in a new pane on that side, as with `--watch`, or `--mcp` if you give that too, and your prompt keeps the focus. `--size` is the share of the space the new pane takes, from 0.2 to 0.95, and 0.5 without it. Ctrl+C in the new pane closes it.

The picture travels inside the terminal's own output, so it also shows over SSH. tmux doesn't pass it on, and there `kann-was-show` says that the terminal doesn't support the protocol. It doesn't run on Windows yet.

## Design files

Designs are `.kw` files: plain UTF-8 text that diffs and merges well in Git. The first line is `kannwas 2`, the format version.

`.kannwas` is the older, deprecated extension for the same format. The editors, the language server and Zed still open, import and save `.kannwas` files, and saving one keeps its name; only new designs default to `.kw`. To move a design over, rename the file and update the `import` lines that name it.

The format, modeled on the [Elyx format](https://elyx.design/docs/get-started/the-elyx-format), keeps the structure of a design. It has named token groups for colors, numbers and strings, and layers nested in frames. Any top-level layer is a component: an instance names it after `:` and lists only what differs, including overrides of its children's properties. `examples/components.kw` shows all of it, and `examples/poster.kw` is the example the editor starts with:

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

Layers are `frame`, `ellipse`, `text` and `vector`. A vector draws an SVG `path` whose coordinates run from 0 to 1 across its box, so it stretches with the layer: `tick = vector {width: 24, height: 24, path: "M0 0.5L0.4 0.9L1 0.1", stroke: colors.ink, stroke-width: 2, stroke-dash: 4, stroke-gap: 2}`. `stroke-round: true` gives its stroke round ends and corners, as `stroke-linecap` and `stroke-linejoin` `round` do in SVG. Frames and ellipses can show a picture with `image`, a PNG or JPEG `data:` URL usually kept in a token group, and `image-fit: .cover`, `.contain` or `.stretch`. A frame with `clip: true` cuts its children to its box. A frame with `backdrop-blur: 12` blurs what lies under it where it shows through, as CSS's `backdrop-filter: blur(12px)`, so a translucent fill reads as frosted glass. Frames, ellipses and vectors cast a drop shadow with `shadow` (a color), `shadow-x`, `shadow-y` and `shadow-blur`. Frames and ellipses fade their fill in from transparent at an edge with `fade-top`, `fade-bottom`, `fade-left` and `fade-right`, each the fraction of the layer the fade covers, from 0 to 1: `fade-top: 0.4` draws CSS's `linear-gradient(to bottom, transparent, <fill> 40%)`. Edges can fade together, and the stroke and picture don't fade. A frame's `backdrop-blur` fades with its fill, as CSS's `mask-image` fades a `backdrop-filter`, for a blur that sets in gradually over a picture. `gradient` draws CSS gradients over the fill, under the picture and stroke: `gradient: "linear-gradient(123deg, #FFF2ED 5%, #E9ECFF 92%)"`. It takes `linear-gradient` with an angle or `to` a side or corner, and `radial-gradient` with sizes, `circle`, an extent such as `closest-side` and a position after `at`. List several, separated by commas, the first on top. Stops are hex colors, `rgb()`, `white`, `black` or `transparent`, at `%` or design units. A transparent stop fades its neighbors' colors out, as CSS does. Text takes `font-family`, `font-weight` (1 to 1000, as in CSS), `italic: true`, `letter-spacing` and `line-height` (a multiple of the size, 1.2 unless set, as in CSS) besides its size. `text-indent` starts the first line that far in, as in CSS, and the other lines keep to the left edge. It makes room for a badge or icon drawn over the start of a headline, the same in every font. Spaces don't do that reliably, because their width depends on the font: some fonts draw an en space no wider than a normal space. With `wrap: true` a text layer's lines also break where the next word no longer fits its width, after a space or a hyphen inside a word, as CSS wraps text. `text-wrap-style` chooses the breaks as Chromium does for CSS's property of that name: `.auto` (the default) fills each line in turn, `.balance` evens out the lines of a heading of up to six lines, keeping their number, and `.pretty` rearranges a paragraph's last four lines when its last line would be one short word. Both weigh each line's leftover room against hyphens and a lone last word, as Chromium does. A soft hyphen (U+00AD, HTML's `&shy;`) marks where a word may break; it draws as `-` only where a line breaks there. `strong-weight: 700` makes `**…**` in the contents mark words drawn at that weight, such as a bold topic that starts a sentence: `contents: "**Live** The vote is on"`. `strong-family` and `strong-size` set those words in a font and size of their own, on the line's baseline, as a news site sets a sans-serif lead-in in a serif paragraph: `strong-family: "Inter", strong-size: 16`. Without `strong-weight`, `**` is plain text. SVG export breaks wrapped lines with widths it estimates, since it has no font at hand.

A mode gives tokens other values, such as a dark theme or another brand's colors, and `mode` on the artboard draws the design in one. Layers keep referring to the same tokens, so one file holds every mode:

```text
dark = mode {
  colors.ink: #F5F1EA,
  colors.paper: #1F1B16
}

artboard {width: 1280, height: 800, background: colors.paper, mode: "dark"}
```

A mode names each token it changes by its group, and its values may refer to other tokens. With nothing selected, the inspector lists the design's modes under Mode, and picking one draws the design in it. Default is the tokens' own values. The pick is saved as `mode` on the artboard; undo starts afresh after it.

A frame with `reflow: true` has auto layout: its content flows as in CSS. A wrapping text in it is as tall as its lines, so when it takes a line more or less than its box holds, as in a wider font, another mode's fonts or after an edit, the layers below it move down or up by as much, and the frame grows or shrinks with them. A frame that grows moves what lies below it in a frame with `reflow` too. Layers beside the text, such as an icon in the same row, stay where they are, and a layer below two texts side by side moves by the larger change. An inline mark, such as the dot before a link, flows with the words too: give it `inline: true`, and a text in the same frame leaves room for it as wide as the mark where its contents say `{{name}}`, on one line with the word after it. The mark sits in that room, at the top of the line, its own layers with it, wherever the words wrap. `underline-thickness` makes `__…__` in a text's contents mark underlined words, the markers left out, `underline-offset` below the baseline in `underline-color`, or the text's color: `contents: "Follow it in our {{dot}}__live ticker__."`. The file keeps the positions you gave the layers: saving writes them, not where auto layout moved them, and a layer you move by hand moves from there. The web editor doesn't reflow, place marks or draw underlines yet.

The editor still works on a flat list of layers, so saving merges your edits back into that structure. A field you change is written where it belongs: on the instance when you edit an instance, or on the component, which every instance that doesn't override the field follows on reopen. Fields you don't touch keep their token references. A deleted layer that instances still need is kept hidden instead of removed. A deleted frame passes its children up, and a deleted instance turns its remaining parts into plain layers. New layers go inside their frame, or at the top level.

The editor refuses any file it couldn't save without losing something, and names the line and the reason. That includes unknown or circular references, values of the wrong type, and Elyx constructs it can't keep yet, such as `padding` or a variant in another file. It also refuses a file whose first line names another format version, and keeps the open design. New, blank and example designs save in the same format.

### Variants

Variants group versions of one component, such as a danger and a loading state of a button, as in [Elyx](https://elyx.design/docs/design-system/variants). A variant is an instance of its base that the base lists in `@variants(...)`, so it holds only what differs, and a change to the base reaches every variant:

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

The editor refuses `@variants` that names a layer that isn't an instance of the base, or that sits in another file, and `@with-variant` that names a layer outside the nested instance's family. Search all pages marks a variant as one and says how many variants a component has, and `list_components` tells agents the same. To switch an instance to another variant, select it and pick one under Variant in the desktop editor's inspector. That also works for an instance inside another one, which saves as `@with-variant`. The switch is one undo step: the instance and its parts take the variant's values, except those you changed since the last save, and layers on the page that build on the instance follow it. The web editor has no picker, and no editor creates variants yet: write them in the file, where Zed completes their names, or ask an agent to. `examples/library/button.kw` registers its quiet button as a variant, and `examples/dialog.kw` uses it.

### Pages

A design can hold several pages, each a canvas of its own with its own artboard, layers, comment threads, selection and undo history. Pages share what belongs to the whole file: token groups, modes and imports stay at the top level, and every page draws from them. `examples/pages.kw` is a sign-in flow on three pages:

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

In the desktop editor, Pages sits above Layers. Click a page to show it, and Ctrl+PageDown and Ctrl+PageUp (⌘ on macOS) show the next and previous one. The + adds a page with the shown page's artboard size and starts naming it. Double-click a page to rename it, and press Enter to keep the name or Escape to drop it. Point at a page and click its bin to delete it with everything on it, after you confirm. Adding, renaming and deleting pages counts as unsaved work but isn't an undo step, and a deleted page stays in the file until you save. Each page keeps its own undo history, selection and view, so Undo only takes back steps on the page you see, and switching back finds a page as you left it. With more than one page, the toolbar and the label above the artboard name the page shown. The inspector's Mode switches every page together. The AI chat works on the page shown, and doesn't apply a reply that comes back after you switch pages. Agents over MCP read and edit the page shown, too: `get_design` lists the pages and says which one that is, `show_page` switches to another, `add_page` and `rename_page` add and name pages, `delete_page` deletes one once you agree in the editor, and `get_source` returns every page.

The web editor lists pages above its layers in the same way, and the Zed extension shows them in the outline with their artboard and layers.

### Splitting a design into files

A design can import other design files, so tokens and components live in files of their own, as in a component library's source, and one board brings them together. `examples/dialog.kw` builds a dialog from `examples/library/tokens.kw` and `examples/library/button.kw`:

```text
import "library/tokens.kw"
import "library/button.kw" as Button

discard = frame : Button.button {
  left: 208,
  label {contents: "Discard"}
}
title = text {contents: "Discard changes?", fill: colors.ink}
```

- **What a file shares:** only what it marks `export`: components, token groups and modes. Its other layers and tokens stay private.
- **Names:** with `as Button`, a file's exports are `Button.button` and `Button.colors.ink`. Without `as`, they keep their own names, such as `colors.ink`. A file sees only the files it imports itself, not what those import in turn. One name for two things in a file is an error, whether declared, an alias or brought in by an import.
- **Paths:** relative to the importing file, with `/` between folders, and `..` to go up: `button.kw` in `library/` imports `tokens.kw` beside it. A path names the file with its extension, `.kw` or `.kannwas`, and one design may import files of both. A file imported along several paths is read once.
- **Drawing:** importing draws nothing. A file's own layers draw only when that file is open, so each file still opens and edits on its own, with its own artboard. A board places what it imports as instances, and an instance's override blocks reach the children of an imported component by their names.
- **Modes:** a design's modes are its own plus the exported modes of every file it imports, directly or through other files. Modes of one name are one mode, so a token file can define `dark` for its tokens and the board's Mode switch lists `dark` once. Two modes of one name may not set the same token.
- **Saving:** saving writes only the open file. Edits to an imported component's parts become override blocks in the open file, and the imported files never change. To change a component everywhere, open its file.

The editor refuses a design whose imports it can't read, and names the file and line: a missing file, a file that imports itself through others, or a name used twice. The web editor can't read other files, so it refuses designs that import any.

### Comment threads

A layer can carry conversations about itself or about one of its properties. Each thread sits in the body of the layer it's about, after its properties:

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

In the desktop editor, select one layer and scroll the inspector to **Comments**, or select nothing for the threads on the artboard. Pick what a new comment is about, the layer or one of the properties the inspector shows, or the artboard or its size and background, type it and press Enter to start a thread. Shift+Enter starts a new line in a comment or reply. Each open thread has Reply, ✓ to resolve it and the bin to delete it. Resolved threads fold to their first comment: the chevron opens them, and ↻ reopens one. Comments are signed with git's `user.name` for the design's folder, or your login name without one, and timed in UTC. Adding, answering, resolving and deleting are each one undo step and unsaved until you save. The layer list shows how many open threads a layer has, and so does a marker at the top-right corner of the layer on the canvas, or of the artboard. Point at a marker to read the first comment, and click it to select the layer and open the inspector at its comments. The speech bubble in the bottom bar, or Shift+C, hides and shows all markers while you look at the design itself. The web editor keeps threads but doesn't show them.

## Importing Figma files

The desktop editor imports Figma's `.fig` files, the ones **File → Save local copy…** writes in Figma. Choose Open… and pick the file, or start the editor with it: `kann-was Website.fig`. To try it, import `examples/figma-sample.fig`: `just run-app examples/figma-sample.fig`. It is a real Figma export from [fig2sketch](https://github.com/sketch-hq/fig2sketch)'s tests, under the MIT license in `examples/figma-sample.LICENSE`, with a component, two instances that override it, groups, image fills and vector icons. The import is a new, unsaved design: Save asks where to put the `.kw` file, and the editor never writes to the `.fig`. Opening a file over unsaved changes asks first, as for any design.

The import keeps what the editor can show. Frames, groups, sections and rectangles become frames, ellipses stay ellipses and text stays text, nested as in Figma, with their position, size, fill, stroke, opacity, corner radius, visibility and locks. Frames that clip their content still clip it. Vector paths, lines, boolean shapes, stars and polygons become `vector` layers with their outline, as do rotated shapes and rectangles with different corner radii, and dashed strokes stay dashed. Image fills keep their picture, stored once in an `images` token group at the end of the design, and a cropped picture becomes a clipping frame around it. A drop shadow stays a shadow. Text keeps its contents, font, weight, size, letter spacing, color and alignment. Components become top-level components and their instances refer to them, with overrides and component properties as override blocks, so editing a component still changes its instances. Solid color styles become `colors` tokens.

`examples/Boarding Pass.fig` is a fuller example: two phone screens of a flight app with photos, a world map, a curved card with a shadow, icons, a dashed tear-off line, a barcode and a QR code. Try it with `just run-app "examples/Boarding Pass.fig"`. Its text uses Inter; the editor uses the font when it's installed and falls back to its own font otherwise.

Each Figma page becomes a [page](#pages) of the design, in Figma's order and under its name, with an artboard around its layers in the page's background. Empty pages are left out, and two pages of one name get a number after the second. Components that instances use but that sit inside a frame or come from a library are placed in a column on a page of their own, Components. A nested component's original place then shows an instance of it.

What the editor can't keep yet is listed in the comments at the top of the design, and Open… shows the same list after importing. That includes gradients, which keep their first color, tiled image fills, which turn gray, and inner shadows, blurs and extra shadows, which are dropped. Italics, auto layout, rotated text and frames, masks, blend modes and swapped nested instances aren't kept either. The web editor doesn't import `.fig` files yet, and its canvas doesn't draw backdrop blur.

## Editing designs in Zed

`editors/zed` is a [Zed](https://zed.dev) extension for version 2 `.kw` files, and `.kannwas` files from before. It highlights them with the Tree-sitter grammar in `tree-sitter-kannwas`, lists imports, token groups and nested layers in the outline (⌘⇧O or Ctrl-Shift-O), matches and indents braces, and toggles `//` comments. With the language server `kannwas-lsp` it also shows a swatch next to every color, including token references such as `colors.accent`, previews colors in hovers and completions, completes properties, tokens, components, variants and override blocks as you type, finds definitions and references, and reports the same errors the editor would refuse a file for. It reads the files a design imports, so tokens and components from them get the same swatches, hovers, completions and errors as the design's own, going to a definition opens the file that declares it, and an import's path opens that file. Imported files you have open count as they are in the editor, unsaved changes included.

The extension isn't in Zed's registry, so install it from your checkout as a dev extension. Zed doesn't need Rust for it:

1. In the devenv shell, run `just zed-extension`. It builds `kannwas-lsp` into `zig-out/bin`, compiles the extension, and stages it in `zig-out/zed-kannwas`.
2. In Zed, run **zed: install dev extension** from the command palette and pick `zig-out/zed-kannwas`. The first install downloads Zed's WebAssembly C compiler to build the grammar, which takes a few seconds.
3. Open a `.kw` file. If Zed opened the project in Restricted Mode, choose **Trust and Continue**, because Restricted Mode doesn't start language servers.

The staged extension reads the grammar from your checkout at the commit you staged, so it works without access to the private repository and with commits you haven't pushed. After pulling or changing the grammar, run `just zed-extension` again and then **zed: rebuild dev extension**. The highlight and outline queries in `editors/zed/languages` are linked, so changes to them need only the rebuild. After rebuilding `kannwas-lsp`, run **editor: restart language server**.

Zed looks for `kannwas-lsp` in the Zed setting `lsp.kannwas-lsp.binary.path`, then on the project's `PATH`, then in the project's `zig-out/bin`. In this repository the last one finds it after `zig build`. For designs elsewhere, put it on your `PATH`, for example with `nix profile install git+ssh://git@github.com/thekorn/kann-was`, or point the setting at it:

```json
{
  "lsp": {
    "kannwas-lsp": { "binary": { "path": "/path/to/kann-was/zig-out/bin/kannwas-lsp" } }
  },
  "lsp_document_colors": "inlay"
}
```

`lsp_document_colors` chooses how Zed draws colors: `inlay` (a swatch before the color, the default), `background`, `border`, or `none`. If your settings limit `language_servers`, as this repository's `.zed/settings.json` does for Zig, add `kannwas-lsp` to the list for the `Kannwas` language.

## Letting agents work on a design (MCP)

The desktop editor can let AI agents such as Amp, Claude Code or Zed's agent read and change the design open in its window over the [Model Context Protocol](https://modelcontextprotocol.io). Agents see unsaved changes too. Every change shows on the canvas right away, and you can undo it with Ctrl+Z like your own.

MCP access is off unless you turn it on for one run of the editor:

```sh
kann-was --mcp design.kw      # or KANN_WAS_MCP=1 kann-was design.kw
just run-app --mcp design.kw  # from a checkout
kann-was-show --mcp design.kw # in the terminal, without the editor's window
```

The status bar then says "MCP access is on", and the editor prints the socket path. It listens on a Unix socket, `<pid>.sock` in `$XDG_RUNTIME_DIR/kann-was` (otherwise `/tmp/kann-was-<uid>`). The editor refuses a directory another user could enter, and the socket is readable only by you. No network port is opened. Closing the editor removes the socket, and so do Ctrl+C, `kill` and logging out.

Agents connect through `kann-was-mcp`, a stdio MCP server that `zig build` puts next to `kann-was` and the Nix package installs too. It finds the one running editor by itself and reconnects if you restart it. Add it to your client once:

```sh
amp mcp add kann-was -- kann-was-mcp
claude mcp add kann-was -- kann-was-mcp
```

Other clients take the usual stdio entry. Use the full path to `zig-out/bin/kann-was-mcp` when it isn't on the `PATH`:

```json
{ "mcpServers": { "kann-was": { "command": "kann-was-mcp" } } }
```

With several editors running with `--mcp`, pass one editor's socket: `kann-was-mcp --socket /run/user/1000/kann-was/4242.sock`, or set `KANN_WAS_MCP_SOCKET`.

### What agents can do

Read tools describe the design: `get_design` (start here), `get_selection`, `list_layers`, `get_layers`, `find_layers`, `list_tokens`, `list_components` and `get_source`, the complete kannwas 2 text including unsaved work. Editing tools change it: `create_layer` (with nested children), `update_layer`, `move_layers`, `set_parent`, `reorder_layer`, `duplicate_layers`, `delete_layers`, `set_selection`, `set_canvas`, `undo`, `redo` and `apply_batch`, which runs several edits as one undo step and changes nothing if any of them fails. File tools are `list_designs`, `new_design`, `open_design`, `save_design`, `export_svg` and `replace_design`, which swaps in a whole design written as kannwas 2 text. In a design with [pages](#pages), the read and editing tools work on the page shown in the editor, and the page tools `show_page`, `add_page`, `rename_page` and `delete_page` switch and manage pages. `delete_page` asks you in the editor first, with Keep Page as the default.

Layers are named by the numeric `id` the read tools report, or by their path in the file, such as `"card/ok/label"`. Ids stay the same while a design is open and start afresh when another one opens. Prompts that work well:

- "Look at the design in kann-was and list the text layers with their fonts."
- "Add a dark badge reading 'New' to the top right of the card, then save."
- "Make every button 8 points taller, then export an SVG next to the design."

### Limits

- **Files:** agents open, save and export only in folders where you opened or saved a design during this run, including one named on the command line. `list_designs` shows them. They can't follow links out of those folders, and they need `overwrite: true` to replace another file there. A new design you haven't saved yet can't be saved by an agent until you choose its file once.
- **Unsaved work:** `new_design`, `open_design` and `replace_design` refuse while the design has unsaved changes. If the agent asks to discard them, the editor asks you, and Keep Changes is the default. Replacing or opening a design can't be undone.
- **Sharing the window:** a call waits while you drag on the canvas or a dialog is open, then runs. Text you are typing on the canvas or in the inspector is committed as its own undo step before an agent's edit.
- **Where:** the desktop editor and [`kann-was-show`](#show-a-page-in-the-terminal) on Linux and macOS (tested on Linux). The web editor and Windows have no MCP access. Each editor serves the one design in its window, to up to 8 clients at once.
- The edits follow the kannwas 2 rules: layers nest only in plain frames, not in instances, and a layer the file already places keeps its parent.

## Development environment

The toolchain comes from [devenv](https://devenv.sh), so everyone gets the same Zig (0.17) and zls, pinned in `devenv.lock`. Install [Nix](https://nixos.org/download) and [devenv](https://devenv.sh/getting-started/), then work from the repository root.

`devenv shell` opens a shell with `zig`, `zls`, `codebook-lsp`, `just` and `python3` on the `PATH`. The `justfile` holds the everyday commands; `just` alone lists them:

```sh
devenv shell
just test                                # run every check, as devenv test does
just run-app                             # start the desktop editor
just run-app examples/components.kw      # start it on a design
just run-web                             # build and serve the web editor
just coverage                            # run the tests and report coverage
just bench design.kw                     # time the canvas panning and zooming it
```

`just run-app` builds the editor optimized (ReleaseFast), as large designs need; `KANN_WAS_OPTIMIZE=Debug just run-app` builds it for debugging.

The Zig build steps work there too: `zig build` builds into `zig-out/`, `zig build run` starts the editor, and `zig build test` runs the tests. On Linux, `just run-app` also gives the editor the GTK 4, OpenGL and X11 libraries from the devenv shell, which `zig build run` alone finds only when they are installed on the system.

To run a single command without entering the shell, put it after `--`, such as `devenv shell -- just run-app`.

`just test` checks the whole project in one step: it confirms Zig is 0.17, builds the app, runs the tests, runs the linter, lints and checks the format of `video/` and `webpage/`, spell checks the project, and runs the parsing and highlighting tests of the Tree-sitter grammar in `tree-sitter-kannwas/`. It stops at the first check that fails and exits non-zero. `devenv test` runs `just test`, so run either before you push, and add new checks to the `test` recipe in the `justfile`.

With [direnv](https://direnv.net), the included `.envrc` loads the environment when you enter the directory; run `direnv allow` once.

To move to newer packages, run `devenv update` and commit the changed `devenv.lock`.

### Videos in Git LFS

The MP4 files in `video/` are stored with [Git LFS](https://git-lfs.com): Git keeps a small pointer for each, and GitHub keeps the file itself. The devenv shell has `git-lfs`, so commit and push from there. Clone with Git LFS installed to get the videos instead of their pointers.

`git push` does not upload LFS files here, because Git LFS installs no pre-push hook in this repository. When you add or change a video, upload it before you push:

```sh
git lfs push origin main
git push origin main
```

Without that first step, GitHub gets only the pointer, and clones fail to download the video.

## Test coverage

`just coverage` runs the tests under [zig-cov](https://github.com/ericsssan/zcov) and prints line coverage for each file in `src/`. It counts the code under test only: lines inside `test` blocks and `src/tests.zig` are left out, with a small patch to zig-cov that adds its `--exclude-tests` option (see `nix/zig-cov.nix`). Coverage is opt-in: `just test`, `devenv test` and `zig build test` never instrument the tests. The first run builds zig-cov with Nix, which takes about two minutes. Later runs reuse the build and take about as long as compiling the tests.

```sh
just coverage                                                  # summary table
just coverage --format=html --output=zig-out/coverage.html    # source view in a browser
just coverage --format=lcov --output=zig-out/coverage.lcov    # for editors and coverage services
just coverage -- -Dtest-filter=undo                           # only some tests
```

```text
File                                    Lines                 Functions
/home/user/workspace/repo/src/app.zig   74.6% (276/370)       100.0% (0/0)
/user/workspace/repo/src/canvas.zig     57.0% (289/507)       100.0% (0/0)
...
Total                                   60.1% (3147/5237)     100.0% (0/0)
```

Read the report this way:

- **Lines** counts the lines that have machine code, and how many of them ran. Comments, blank lines and code that only runs at compile time are not counted. Functions that no test or other code calls are not compiled, so they are missing from the report rather than counted as missed.
- **A hit is real, but a miss may not be.** Zig 0.17 needs zig-cov 0.1.0, which assigns each line to the counter just before it in the machine code. The lines after a `try` that succeeded often read as missed even though they ran. For example, the writes after the first `try` in `svg.write` show 0 hits, even though the test that exports SVG runs them. Before you write a test for a missed line, check that the code around it was also missed. Newer zig-cov releases fix this, but they need Zig 0.18.
- **Functions** always reads 100% (0/0) because zig-cov does not measure functions yet.
- Long paths are cut from the left so they fit the table. The HTML and LCOV reports have full paths.

The test output appears once the tests have finished. When a test fails, `just coverage` prints no report and exits non-zero, so fix the test first. `--fail-under=<percent>` also makes it fail when line coverage is below that percentage. Under the hood it runs `zig build test -Dcoverage=true`, which builds the tests with the LLVM backend, SanitizerCoverage counters and libc (see the `coverage` option in `build.zig`). It also links zig-cov's runtime, which writes the counters out when the tests exit.

## Linting

`zig build lint` checks `src/` and `build.zig` with [zlinter](https://github.com/KurtWagner/zlinter). It reports naming, unused declarations, deprecated standard library calls, and a few unsafe patterns. The rules are listed in the `lint` step in `build.zig`. zlinter comes from its `0.17.x` branch (the branch for Zig 0.17), pinned to a single commit in `build.zig.zon`. To move to a newer commit, run `zig fetch --save=zlinter "git+https://github.com/kurtwagner/zlinter#0.17.x"`. The first run takes about a minute because it compiles the linter. Later runs reuse the cache.

```sh
zig build lint                                 # lint everything
zig build lint -- --include src/storage.zig    # lint one file
zig build lint -- --rule no_unused             # run one rule
zig build lint -- --fix                        # apply automatic fixes
```

Findings are warnings and do not fail the build. To fail on them, add `-- --max-warnings 0`.

[Oxlint](https://oxc.rs/docs/guide/usage/linter.html) lints the JavaScript in `video/` and `webpage/`, and [Oxfmt](https://oxc.rs/docs/guide/usage/formatter.html) formats both packages, with their HTML, CSS, Astro, JSON and Markdown. The `package.json` at the root pins them, and `.oxlintrc.json` holds the lint settings. `devenv test` fails on any lint warning and on any file Oxfmt would change. To fix what they find, run them from the root:

```sh
pnpm install
pnpm exec oxlint --fix video webpage     # lint, and apply the safe fixes
pnpm exec oxfmt video webpage            # format
```

## Spell checking

[Codebook](https://github.com/blopker/codebook) spell checks comments, strings and identifiers. It splits names such as `snapToGrid` or `draw_rect` into words, and it checks prose in Markdown. The devenv shell provides it as `codebook-lsp`, and `devenv test` fails when it finds a word it doesn't know.

```sh
codebook-lsp lint .                      # check the project, as devenv test does
codebook-lsp lint --suggest src/app.zig  # check one file and suggest fixes
codebook-lsp add squircle                # accept a word for this project
```

Accepted words live in `words` in `codebook.toml`, so add real project terms there (or with `codebook-lsp add`) rather than rewording around them. The same file skips package hashes, hex literals and the lock file. The dictionary is US English. `lint .` follows `.gitignore` and skips dotfiles.

For spelling hints while you type, point your editor's language server at `codebook-lsp serve`, started from the devenv shell so it uses the pinned version. In Zed, install the Codebook extension. It prefers a `codebook-lsp` on the `PATH`. In Neovim, nvim-lspconfig ships a `codebook` config: `vim.lsp.enable('codebook')`. In Helix, add it to the languages you edit in `languages.toml`:

```toml
[language-server.codebook]
command = "codebook-lsp"
args = ["serve"]

[[language]]
name = "zig"
language-servers = ["zls", "codebook"]
```

The editor and `codebook-lsp lint` read the same `codebook.toml`, so a word you accept in the editor also passes `devenv test`.

## Amp orbs

Amp orbs set up the same environment by themselves: `.agents/setup` installs devenv and builds the shell, and `.agents/resume` loads it into every shell started in the repository, so `zig` works there without `devenv shell`.
