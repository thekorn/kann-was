# Getting started

Run the [desktop editor](editor.md) directly with Nix, or build the [Mac app](#mac-app) or [web editor](#web-editor) from a checkout. For commands that use `just`, open the [devenv shell](development.md) at the repository root first.

## Run it with Nix

With [Nix](https://nixos.org/download) and flakes enabled, start the editor without cloning or setting anything up:

```sh
nix run git+ssh://git@github.com/thekorn/kann-was
nix run git+ssh://git@github.com/thekorn/kann-was -- design.kw   # open a design
```

The repository is private, so Nix fetches it with your Git credentials. The shorter `github:thekorn/kann-was` works only with a GitHub token in `access-tokens` in `nix.conf`, or after the repository is public.

In a checkout, `nix run .` does the same with your local sources, and `nix build` puts the app in `./result/bin/kann-was`. The flake builds with the same Zig as the development environment and wraps the app with the GTK 4, OpenGL, and X11 libraries NanoUI loads at startup on Linux. Builds on macOS have not been tested yet.

## Mac app

On a Mac, build the editor as an app, `zig-out/KannWas.app`, with the kann-was icon:

```sh
just mac-app             # in the devenv shell
open zig-out/KannWas.app
```

`just mac-app` runs `zig build app -Doptimize=ReleaseFast -Dtarget=native-macos.13.0` and then signs the app ad hoc with `codesign --sign -`. Without the target, Zig builds for the macOS it runs on, and older Macs refuse the app. The app runs on the Mac's own processor: Apple silicon or Intel, whichever built it. It isn't signed with a Developer ID or notarized, so on another Mac, right-click it and choose Open the first time, or run `xattr -dr com.apple.quarantine KannWas.app`.

Copy the app anywhere, such as `/Applications`. It declares `.kw` designs and `.kannwas` designs from before as its documents, so double-clicking one in the Finder, or `open design.kw`, opens it in the app. When the open design has unsaved edits, it asks first, as Open does. The icon, `assets/KannWas.icns`, is `assets/app-icon-1024.png` with its corners cut round and set in the 824-pixel tile of macOS icons, made with `sips` and `iconutil`. `zig build app` fails on other systems, and `zig build` alone leaves the app out everywhere.

The app also holds `kann-was-mcp`, the [MCP server for agents](mcp.md). The Finder can't pass `--mcp`, so start the app with it from a terminal, then add the bundled server to your client by its full path:

```sh
open -a /Applications/KannWas.app --args --mcp
amp mcp add kann-was -- /Applications/KannWas.app/Contents/MacOS/kann-was-mcp
claude mcp add kann-was -- /Applications/KannWas.app/Contents/MacOS/kann-was-mcp
```

## Web editor

The editor also runs in the browser. The document and canvas logic are the same Zig code as the desktop app, compiled to WebAssembly (`src/wasm.zig`, with its JavaScript API in `web/bridge.js`). WebGL draws the canvas (`web/renderer.js`), and the toolbar, layers, inspector and status bar are HTML and JavaScript (`web/app.js`). The web editor keeps its fixed panels and opens the same example poster. It opens, saves and exports the same `.kw` and SVG files, and `.kannwas` files from before.

`zig build` builds it into `zig-out/web/` along with the desktop app, and `zig build web` builds only the web editor. `just run-web` builds it and serves that directory, and you open it in a browser that supports WebGL 2:

```sh
just run-web        # then open http://localhost:8000
just run-web 8080   # serve on another port
```

Any static file server works for `zig-out/web/`; `just run-web` uses [the project's Python server](../tools/serve-web.py).

Opening `index.html` straight from disk doesn't work, because browsers load WebAssembly and JavaScript modules only over HTTP. Save, Export SVG and Export PNG download the file. Open… picks a `.kw` or `.kannwas` file, and you can also drop one on the window. Shortcuts use ⌘ on macOS and Ctrl elsewhere. `web/renderer-test.html` draws the poster without the WebAssembly core, for checking the renderer alone.
