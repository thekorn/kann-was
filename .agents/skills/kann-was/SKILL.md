---
name: kann-was
description: Reads and changes the design open in the kann-was desktop editor over its MCP server. Use when asked to look at, edit, save, or export a kann-was design (.kw), or to work with its layers, pages, tokens, or components.
---

# Working on a kann-was design

This skill connects the `kann-was` MCP server, `kann-was-mcp`, which talks to a running kann-was editor. The editor serves only the design in its window, including unsaved changes, and every edit shows on the canvas and can be undone with Ctrl+Z.

## Before the first call

The editor must run with MCP access on, or every tool reports that no editor is running. Ask the user to start it if needed:

```sh
kann-was --mcp design.kw
just run-app --mcp design.kw   # from a checkout
```

The launcher `kann-was-mcp.sh` uses `kann-was-mcp` from the `PATH`, then `zig-out/bin/kann-was-mcp` in this repository (run `zig build` first), then `/Applications/KannWas.app`. With several editors running, set `KANN_WAS_MCP_SOCKET` to one editor's socket path, which the editor prints at startup.

## How to work

- Start with `get_design`, then `get_selection`, `list_layers`, `find_layers` or `get_source` (the full kannwas 2 text) as needed.
- Name layers by the numeric `id` the read tools report, or by path, such as `"card/ok/label"`. Ids reset when another design opens.
- Group related edits in `apply_batch`: they become one undo step, and nothing changes if one fails.
- In a design with pages, tools work on the page shown; use `show_page` to switch.
- Save only when the user asks, with `save_design`. Agents can open, save and export only in folders the user opened or saved a design in during this run (`list_designs` shows them), and need `overwrite: true` to replace another file.
- `new_design`, `open_design` and `replace_design` refuse while there are unsaved changes; the editor asks the user before discarding them. `delete_page` also asks the user.
- Layers nest only in plain frames, not in instances, and a layer the file already places keeps its parent.
