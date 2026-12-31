# Show a page or frame in the terminal

`kann-was-cli terminal` draws one page of a design, or one frame on it, right in the terminal, as the canvas shows it and cut to its artboard or to the frame. The terminal must support the [kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/), as [Rex](https://superlogical.com/rex), Ghostty and kitty do.

Run these examples from the repository root in the [devenv shell](development.md), or use `kann-was-cli` directly with the Nix package:

```sh
just cli terminal examples/pages.kw               # the first page
just cli terminal examples/pages.kw "Sign in"     # the page with that title
just cli terminal examples/pages.kw "Sign in" --frame email   # only that frame of the page
just cli terminal examples/components.kw --frame card/actions # a frame in another frame
just cli --list-frames examples/pages.kw          # every page's frames, for --frame
just cli terminal examples/pages.kw Welcome --width 60
just cli terminal examples/pages.kw --watch       # draws it again when the file changes
just cli terminal examples/long.kw --width 80 --watch   # a long page, which scrolls
just cli terminal examples/pages.kw --mcp         # and lets agents change the design
just cli terminal examples/pages.kw --split right --size 0.4   # in a new Rex pane
kann-was-cli terminal design.kw                   # where the Nix package is installed
```

The whole page fits the window. A long page gets small that way, so `--width` draws it that many columns wide instead, and you scroll back to its top. Pages you drew before stay in the scrollback. Without `--mcp` the design is only read. Figma's `.fig` files work too. A title the design doesn't have lists the ones it has.

`--frame` takes the frame's name in the design file, after the names of the frames it is in, as in `card/actions`. `kann-was-cli --list-frames`, without `terminal`, prints the path of every frame on a page, one a line; without a page title it lists every page's, indented under the page's title if the design has several. It draws nothing, so it works in any terminal and in pipes. The frame looks as it does on the page, with what is under and over it, and a shadow outside its edges is cut off. `--frame` works with all the other options of `terminal`. With `--watch` or `--mcp`, a page that doesn't have the frame, because you switched pages or the frame was deleted, shows whole, and the line under it says so.

With `--watch` the page fills the window until Ctrl+C and is drawn again whenever the design, a file it imports or the window's size changes. The left and right arrow keys switch to the design's other pages, and the line under the page says which one it is. If a save breaks the design, the last good page stays and the line under it says what is wrong. A page that `--width` makes taller than the window scrolls with the wheel or the up and down arrow keys, and keeps its place when it is drawn again. Afterwards the terminal is as it was before.

`--mcp` does what `--watch` does and also lets agents work on the design, with the same tools and the same `kann-was-mcp` as [the desktop editor](mcp.md). Each change shows in the terminal right away, but is written to the file only when the agent saves. Until then the line under the page says so, the file isn't read again if something else changes it, and Ctrl+C asks for a second one before it drops the changes. The terminal can't ask you anything else, so agents can't delete a page or discard unsaved changes there. They can change a Figma file you opened but not save it: import it in the desktop editor and save it as a `.kw` design first.

In Rex, `--split right`, `left`, `down` or `up` watches the page in a new pane on that side, as with `--watch`, or `--mcp` if you give that too, and your prompt keeps the focus. `--size` is the share of the space the new pane takes, from 0.2 to 0.95, and 0.5 without it. Ctrl+C in the new pane closes it.

The picture travels inside the terminal's own output, so it also shows over SSH. tmux doesn't pass it on, and there `kann-was-cli terminal` says that the terminal doesn't support the protocol. It doesn't run on Windows yet.

## Write pages or frames to SVG or PNG files

`kann-was-cli export` writes a page, one frame on it or every page to files instead of drawing it in the terminal. For one page or frame the file comes last, its name picks the format, and a file already there is replaced:

```sh
just cli export examples/pages.kw sign-in.png            # the first page
just cli export examples/pages.kw Welcome welcome.svg    # the page with that title
just cli export examples/pages.kw sign-in.png --scale 3  # 3 pixels for each design unit
just cli export examples/components.kw actions.svg --frame card/actions   # one frame, by itself
just cli export examples/pages.kw out --all              # every page, as out/Sign in.png and so on
just cli export examples/pages.kw out --all --format svg
kann-was-cli export design.kw design.png                 # where the Nix package is installed
```

The picture of a page holds what is on the artboard, cut at its edges, and is transparent where the artboard has no background. A PNG gets 2 pixels for each design unit, or 1 or 3 with `--scale`, and is drawn as on the canvas in the same fonts. A picture that would pass 16,384 pixels a side or 64 megapixels gets fewer; the command prints the size it wrote. The SVG of a page is the same file as Export SVG in the editor writes.

`--frame` takes the same paths as `terminal --frame`, but writes the frame by itself on a transparent ground, as [the editor exports a layer](editor.md#exporting-a-layer-as-png): without the artboard and what is under and over the frame, and with a shadow or a child that reaches past its edges.

`--all` takes a folder instead of a file, makes it if it isn't there and writes each page to a file named after the page's title, as PNG or with `--format svg` as SVG. Files of the same names are replaced, and others in the folder stay. A character that file names can't hold on every system, such as `/`, becomes `-`. When two pages would then get the same file, also where only the case differs, the later one gets a number, as in `Home 2.png`. A design without pages is one page, called Page 1.

Export needs no window and no terminal, so it works in scripts and over SSH, but not on Windows yet.

## As a block of its own in Rex

Rex can also run `kann-was-cli terminal` as a plugin. `--split` then opens a block of the type `design.kann-was.show` instead of a terminal: the pane is named after the design and comes back when Rex restarts, on the page it was opened with. The keys, `--mcp` and Ctrl+C work as above. This needs Rex Server 1.1.0-preview.4 or later. Add this to `~/.config/rex/init.lua`, with the path of your `kann-was-cli`, and run `rex config reload`:

```lua
if rex.plugin then -- not in older versions of Rex
  rex.plugin{ name = "kann-was", command = { "/path/to/kann-was-cli", "terminal", "--rex-plugin" } }
end
```

Scripts and key bindings can open the block too. `path` must be absolute, and `page`, `frame`, `width` and `mcp` are optional:

```sh
rex block new design.kann-was.show '{"path": "/path/to/design.kw", "page": "Sign in"}'
```

If the design can't be opened, the block says why, and Enter tries again.

### From Rex's file browser

Enter in Rex's file browser opens a `.kw` file as text, because Rex goes by a file's media type and has none for designs. This action opens the selected design in a block on the right instead. Add it to `init.lua` too, inside the `if` above:

```lua
rex.action{
  name = "open_design",
  title = "Open Design in kann-was",
  description = "Shows the design that is selected in the file browser.",
  run = function(ctx)
    local browser = ctx.block_id and rex.block(ctx.block_id, "com.superlogical.fs")
    local selected = browser and browser:selected{}
    if not selected then error("Go to a file browser first.", 0) end
    local file = (selected.items or {})[1]
    local kind = file and file.kind ~= "directory" and file.name:lower():match("%.(%w+)$")
    if kind ~= "kw" and kind ~= "kannwas" and kind ~= "fig" then
      error("Select a design first.", 0)
    end
    local _, err = rex.session.new_split{
      anchor_id = ctx.block_id,
      direction = "horizontal",
      side = "after",
      focus = true,
      layout = rex.layout.block{ flavor = "design.kann-was.show", options = { path = file.path } },
    }
    if err then error(err, 0) end
  end,
}
```

Run it from the command palette while the file browser has the focus, or bind a key to it, such as `rex.bind("ctrl+shift+o", "open_design")`.
