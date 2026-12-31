<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-lockup-on-dark.svg">
    <img src="assets/logo-lockup.svg" alt="kann-was logo" width="480">
  </picture>
</p>

# kann-was

kann-was is a design tool built with Zig and NanoUI. Draw on a canvas in the desktop or web editor, or edit the same `.kw` file as plain text.

Keep designs next to your code and review changes in Git. In the [example card](examples/components.kw), “Start editing” and “Maybe later” share one button component. Change its corner radius once to update both buttons, or edit either label on its own.

## Documentation

- [Getting started](docs/getting-started.md): run with Nix, build the Mac app, or start the web editor.
- [Desktop editor](docs/editor.md): work with layers and pages, comment, import Figma files, export PNGs, and commit changes.
- [Design files](docs/design-files.md): define tokens, components, variants, and themes, and share them across files.
- [Terminal preview](docs/terminal.md): display a page or frame, watch for changes, and export pages and frames as SVG or PNG.
- [Zed extension](docs/zed.md): edit `.kw` files with completions and error messages.
- [AI chat](docs/ai.md): change a design with text or a screenshot.
- [MCP](docs/mcp.md): let an agent work on the open design.
- [Development](docs/development.md): set up the toolchain, build, debug, and run checks.
