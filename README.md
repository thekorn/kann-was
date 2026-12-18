# kann-was

A design tool built with Zig and NanoUI.

## Run it with Nix

With [Nix](https://nixos.org/download) and flakes enabled, start the editor without cloning or setting anything up:

```sh
nix run git+ssh://git@github.com/thekorn/kann-was
nix run git+ssh://git@github.com/thekorn/kann-was -- design.kannwas   # open a design
```

The repository is private, so Nix fetches it with your Git credentials. The shorter `github:thekorn/kann-was` works only with a GitHub token in `access-tokens` in `nix.conf`, or after the repository is public.

In a checkout, `nix run .` does the same with your local sources, and `nix build` puts the app in `./result/bin/kann-was`. The flake builds with the same Zig as the development environment and wraps the app with the GTK 4, OpenGL, and X11 libraries NanoUI loads at startup on Linux. Builds on macOS have not been tested yet.

The Nix code lives in `nix/`: `nix/zig.nix` pins Zig for both the flake and devenv, and `nix/package.nix` builds the app. When the dependencies in `build.zig.zon` change, set `hash` in `nix/package.nix` to `lib.fakeHash`, run `nix build`, and copy the hash Nix reports. `nix flake update` moves the flake to newer packages; it has its own `flake.lock`, separate from `devenv.lock`.

## Web editor

The editor also runs in the browser. The document and canvas logic are the same Zig code as the desktop app, compiled to WebAssembly (`src/wasm.zig`, with its JavaScript API in `web/bridge.js`). WebGL draws the canvas (`web/renderer.js`), and the toolbar, layers, inspector and status bar are HTML and JavaScript (`web/app.js`). The web editor opens the same example poster and has the same tools, shortcuts, layers, inspector and undo. It opens, saves and exports the same `.kannwas` and SVG files.

`zig build` builds it into `zig-out/web/` along with the desktop app, and `zig build web` builds only the web editor. Serve that directory with any static file server and open it in a browser that supports WebGL 2:

```sh
zig build web
python3 -m http.server 8000 -d zig-out/web   # then open http://localhost:8000
```

Opening `index.html` straight from disk doesn't work, because browsers load WebAssembly and JavaScript modules only over HTTP. Save and Export SVG download the file. Open… picks a `.kannwas` file, and you can also drop one on the window. Shortcuts use ⌘ on macOS and Ctrl elsewhere. `web/renderer-test.html` draws the poster without the WebAssembly core, for checking the renderer alone.

## Development environment

The toolchain comes from [devenv](https://devenv.sh), so everyone gets the same Zig (0.17) and zls, pinned in `devenv.lock`. Install [Nix](https://nixos.org/download) and [devenv](https://devenv.sh/getting-started/), then work from the repository root.

`devenv shell` opens a shell with `zig`, `zls` and `codebook-lsp` on the `PATH`. Run Zig commands there:

```sh
devenv shell
zig build        # build into zig-out/
zig build run    # start the editor
zig build test   # run the tests
```

To run a single command without entering the shell, put it after `--`, such as `devenv shell -- zig build run`.

`devenv test` checks the whole project in one step: it confirms Zig is 0.17, builds the app, runs the tests, runs the linter, and spell checks the project. It exits non-zero when any of these fail, so run it before you push.

With [direnv](https://direnv.net), the included `.envrc` loads the environment when you enter the directory; run `direnv allow` once.

To move to newer packages, run `devenv update` and commit the changed `devenv.lock`.

## Linting

`zig build lint` checks `src/` and `build.zig` with [zlinter](https://github.com/KurtWagner/zlinter). It reports naming, unused declarations, deprecated standard library calls, and a few unsafe patterns. The rules are listed in the `lint` step in `build.zig`. zlinter comes from its `0.17.x` branch (the branch for Zig 0.17), pinned to a single commit in `build.zig.zon`. To move to a newer commit, run `zig fetch --save=zlinter "git+https://github.com/kurtwagner/zlinter#0.17.x"`. The first run takes about a minute because it compiles the linter. Later runs reuse the cache.

```sh
zig build lint                                 # lint everything
zig build lint -- --include src/storage.zig    # lint one file
zig build lint -- --rule no_unused             # run one rule
zig build lint -- --fix                        # apply automatic fixes
```

Findings are warnings and do not fail the build. To fail on them, add `-- --max-warnings 0`.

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
