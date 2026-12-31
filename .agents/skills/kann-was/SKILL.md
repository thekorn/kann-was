---
name: kann-was
description: Shows a kann-was design (.kw or Figma .fig) in the terminal with kann-was-cli, in a Rex split on a chosen side and size, in watch mode or with MCP, and reads and changes the open design through the kann-was MCP tools. Use when asked to show, preview, watch, open, edit, save, or export a kann-was design, or to work with its layers, pages, tokens, or components.
---

# Showing and changing a kann-was design

This skill brings the `kann-was` MCP server, `kann-was-mcp`. It relays the tools to whichever program serves the design: `kann-was-cli terminal --mcp` in the terminal, or the desktop editor started with `--mcp`. Every change shows there at once and reaches the file only when you call `save_design`.

## The usual flow

When the user asks to open a design on the right and change it, for example "open examples/pages.kw on the right in watch mode and make the button green":

1. Open it in a Rex split with `--mcp`, even when the user says "watch mode": `--mcp` watches too, and `--watch` alone gives you no way to edit.
   ```sh
   just cli terminal examples/pages.kw --split right --size 0.4 --mcp
   ```
2. Call `get_design`, then `find_layers` or `list_layers` to find the layer, such as the button's frame.
3. Change it with `update_layer` (or several edits in one `apply_batch`).
4. Call `save_design` only when the user asked to save.

If the `kann-was` tools are missing, or `get_design` reports that no editor is running, after the pane opened: the pane may still be starting, so try again once. If the tools are still missing, Amp connected to the server before anything served a design. Reload the configuration with the Amp `reload_configuration` tool, then try again.

## Running kann-was-cli

```
kann-was-cli terminal DESIGN [PAGE] [--frame PATH] [--width COLUMNS]
                      [--watch] [--mcp]
                      [--split DIRECTION [--size FRACTION]]
kann-was-cli export DESIGN [PAGE] FILE [--frame PATH] [--scale N]
kann-was-cli export DESIGN FOLDER --all [--format png|svg] [--scale N]
kann-was-cli --list-frames DESIGN [PAGE]
```

In this repository, `just cli ARGS…` builds it and runs `zig-out/bin/kann-was-cli ARGS…`. Elsewhere, run `kann-was-cli` from the Nix package or `zig-out/bin`. `terminal` draws in terminals with the kitty graphics protocol, such as Rex, Ghostty and kitty, but not through tmux or on Windows.

- `PAGE` is the page's title; without it, the first page. A title the design doesn't have makes it list the titles it has.
- `--frame PATH` draws or exports only that frame of the page. `terminal` shows it with what is under and over it on the page, and `export` writes it alone on a transparent ground. The path is the one the MCP tools use, such as `card/ok`; one the page doesn't have makes it list the page's frames.
- `--list-frames`, which goes without `terminal`, prints the path of every frame on the page, one a line, and draws nothing. Without `PAGE` it lists every page's frames, indented under the page's title if the design has several; give `--frame` that title too. You can run it in your own shell, without a split.
- `export` writes a page to `FILE`, a `.svg` or `.png`, and replaces a file already there. A PNG gets 2 pixels for each design unit, or 1 or 3 with `--scale`. `--all` writes every page into `FOLDER`, named after the page's title, and prints the files. Run it in your own shell to look at a page yourself. It reads the design's file, so MCP changes show only after `save_design`.
- `--width COLUMNS` draws the page that many columns wide instead of fitting it in the window. Use it for long pages, which then scroll.
- `--watch` keeps the page on screen and draws it again when the design, a file it imports or the window size changes, until Ctrl+C. When a save breaks the design, the last good page stays and the line under it says what is wrong.
- `--mcp` watches too and lets agents read and change the design. Until an agent saves, outside changes to the file are not read again. Agents can't delete a page, discard unsaved changes or save a Figma file there.

### Where it opens: --split and --size

- `--split right`, `left`, `down` or `up` opens the page in a new Rex pane on that side and returns at once. The pane watches, with `--mcp` when given, and Ctrl+C in it closes it.
- `--size FRACTION` is the new pane's share of the space, from 0.2 to 0.95, and 0.5 without it. It needs `--split`.
- Where Rex runs `kann-was-cli terminal --rex-plugin`, the pane is a block of the type `design.kann-was.show` instead of a terminal. It works the same.
- `--split` works only inside Rex, where `REX_BLOCK` is set; elsewhere it fails with "--split works only in Rex".

### Rules for agents

- Always pass `--split` when you run `terminal`: your shell can't show the picture, and `--watch` or `--mcp` without a split would block your shell until Ctrl+C. Use the side and size the user names, or `--split right --size 0.4`.
- When `REX_BLOCK` is not set, don't run `terminal`: give the user the command to run in their own terminal, and wait until they started it before calling the tools.

## Using the MCP tools

- Read: `get_design` (start here), `get_selection`, `list_layers`, `get_layers`, `find_layers`, `list_tokens`, `list_components`, `get_source` (the full kannwas 2 text, including unsaved work).
- Edit: `create_layer`, `update_layer`, `move_layers`, `set_parent`, `reorder_layer`, `duplicate_layers`, `delete_layers`, `set_selection`, `set_canvas`, `undo`, `redo`, `apply_batch` (one undo step; nothing changes if one edit fails).
- Set a color, number, text or name to a design token with `{"token": "colors.primary"}`, such as `"fill": {"token": "colors.primary"}`. When the user names a token, or the design has one for the value, set the token, never its hex value.
- Files and pages: `list_designs`, `new_design`, `open_design`, `save_design`, `export_svg`, `replace_design`, `show_page`, `add_page`, `rename_page`, `delete_page`.
- Name layers by the numeric `id` the read tools report, or by path, such as `"card/ok/label"`. Ids reset when another design opens.
- In a design with pages, the tools work on the page shown; switch with `show_page`.
- Saving and exporting work only in folders where a design was opened or saved during this run (`list_designs` shows them); replacing another file needs `overwrite: true`.
- Layers nest only in plain frames, not in instances, and a layer the file already places keeps its parent.

## Connecting

The launcher `kann-was-mcp.sh` uses `kann-was-mcp` from the `PATH`, then `zig-out/bin/kann-was-mcp` in this repository (run `zig build` first), then `/Applications/KannWas.app`. It finds the one running program by itself. With several running with `--mcp`, it refuses; then ask the user to close the others, or to set `KANN_WAS_MCP_SOCKET` to the socket of the one to use.

The desktop editor serves a design with `kann-was --mcp design.kw`, or `just run-app --mcp design.kw` from a checkout.
