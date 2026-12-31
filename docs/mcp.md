# Letting agents work on a design (MCP)

The desktop editor can let AI agents such as Amp, Claude Code or Zed's agent read and change the design open in its window over the [Model Context Protocol](https://modelcontextprotocol.io). Agents see unsaved changes too. Every change shows on the canvas right away, and you can undo it with Ctrl+Z like your own.

![Your agent talks to kann-was-mcp over stdio, which talks over a socket to the design open in kann-was or kann-was-cli. You edit and undo in the same open design, and saving writes it to design.kw.](diagrams/mcp.excalidraw.svg)

## Connect an agent

If you use the [Mac app](getting-started.md#mac-app), follow the instructions there to launch its bundled server.

MCP access is off unless you turn it on for one run of the editor:

```sh
kann-was --mcp design.kw               # or KANN_WAS_MCP=1 kann-was design.kw
just run-app --mcp design.kw           # from a checkout
kann-was-cli terminal --mcp design.kw  # in the terminal, without the editor's window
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

## What agents can do

Read tools describe the design: `get_design` (start here), `get_selection`, `list_layers`, `get_layers`, `find_layers`, `list_tokens`, `list_components` and `get_source`, the complete kannwas 2 text including unsaved work.

Editing tools change it: `create_layer` (with nested children), `update_layer`, `move_layers`, `set_parent`, `reorder_layer`, `duplicate_layers`, `delete_layers`, `set_selection`, `set_canvas`, `undo`, `redo` and `apply_batch`, which runs several edits as one undo step and changes nothing if any of them fails.

`create_layer`, `update_layer` and `set_canvas` take a design token in place of any color, number, text or name: `"fill": {"token": "colors.primary"}`. The layer then refers to the token, in the file too, instead of getting a copy of its value. `list_tokens` lists the tokens the design can use, including those its imports export. A token for `x` or `y` is the distance from the layer's parent, as in the file.

File tools are `list_designs`, `new_design`, `open_design`, `save_design`, `export_svg` and `replace_design`, which swaps in a whole design written as kannwas 2 text.

In a design with [pages](design-files.md#pages), the read and editing tools work on the page shown in the editor, and the page tools `show_page`, `add_page`, `rename_page` and `delete_page` switch and manage pages. `delete_page` asks you in the editor first, with Keep Page as the default.

Layers are named by the numeric `id` the read tools report, or by their path in the file, such as `"card/ok/label"`. Ids stay the same while a design is open and start afresh when another one opens. Prompts that work well:

- "Look at the design in kann-was and list the text layers with their fonts."
- "Add a dark badge reading 'New' to the top right of the card, then save."
- "Set the title's color to `colors.primary`."
- "Make every button 8 points taller, then export an SVG next to the design."

## Limits

- **Files:** agents open, save and export only in folders where you opened or saved a design during this run, including one named on the command line. `list_designs` shows them. They can't follow links out of those folders, and they need `overwrite: true` to replace another file there. A new design you haven't saved yet can't be saved by an agent until you choose its file once.
- **Unsaved work:** `new_design`, `open_design` and `replace_design` refuse while the design has unsaved changes. If the agent asks to discard them, the editor asks you, and Keep Changes is the default. Replacing or opening a design can't be undone.
- **Sharing the window:** a call waits while you drag on the canvas or a dialog is open, then runs. Text you are typing on the canvas or in the inspector is committed as its own undo step before an agent's edit.
- **Where:** the desktop editor and [`kann-was-cli terminal`](terminal.md) on Linux and macOS (tested on Linux). The web editor and Windows have no MCP access. Each editor serves the one design in its window, to up to 8 clients at once.
- The edits follow the kannwas 2 rules: layers nest only in plain frames, not in instances, and a layer the file already places keeps its parent.
