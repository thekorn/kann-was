# Editing designs in Zed

`editors/zed` is a [Zed](https://zed.dev) extension for version 2 `.kw` files, and `.kannwas` files from before. It highlights them with the Tree-sitter grammar in `tree-sitter-kannwas`, lists imports, token groups and nested layers in the outline (⌘⇧O or Ctrl-Shift-O), matches and indents braces, and toggles `//` comments. With the language server `kannwas-lsp` it also shows a swatch next to every color, including token references such as `colors.accent`, previews colors in hovers and completions, completes properties, tokens, components, variants and override blocks as you type, finds definitions and references, and reports the same errors the editor would refuse a file for. It reads the files a design imports, so tokens and components from them get the same swatches, hovers, completions and errors as the design's own, going to a definition opens the file that declares it, and an import's path opens that file. Imported files you have open count as they are in the editor, unsaved changes included.

## Install the extension

The extension isn't in Zed's registry, so install it from your checkout as a dev extension. Zed doesn't need Rust for it:

1. In the [devenv shell](development.md), run `just zed-extension`. It builds `kannwas-lsp` into `zig-out/bin`, compiles the extension, and stages it in `zig-out/zed-kannwas`.
2. In Zed, run **zed: install dev extension** from the command palette and pick `zig-out/zed-kannwas`. The first install downloads Zed's WebAssembly C compiler to build the grammar, which takes a few seconds.
3. Open a `.kw` file. If Zed opened the project in Restricted Mode, choose **Trust and Continue**, because Restricted Mode doesn't start language servers.

The staged extension reads the grammar from your checkout at the commit you staged, so it works without access to the private repository and with commits you haven't pushed. After pulling or changing the grammar, run `just zed-extension` again and then **zed: rebuild dev extension**. The highlight and outline queries in `editors/zed/languages` are linked, so changes to them need only the rebuild. After rebuilding `kannwas-lsp`, run **editor: restart language server**.

## Configure the language server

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
