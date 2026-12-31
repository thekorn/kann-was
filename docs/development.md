# Development environment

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
just bench-terminal design.kw            # time kann-was-cli showing it in Rex
```

`just run-app` builds the editor optimized (ReleaseFast), as large designs need; `KANN_WAS_OPTIMIZE=Debug just run-app` builds it for debugging.

The Zig build steps work there too: `zig build` builds into `zig-out/`, `zig build run` starts the editor, and `zig build test` runs the tests. On Linux, `just run-app` also gives the editor the GTK 4, OpenGL and X11 libraries from the devenv shell, which `zig build run` alone finds only when they are installed on the system.

To run a single command without entering the shell, put it after `--`, such as `devenv shell -- just run-app`.

`just test` checks the whole project in one step: it confirms Zig is 0.17, builds the app, runs the tests, runs the linter, lints and checks the format of `video/` and `webpage/`, spell checks the project, and runs the parsing and highlighting tests of the Tree-sitter grammar in `tree-sitter-kannwas/`. It stops at the first check that fails and exits non-zero. `devenv test` runs `just test`, so run either before you push, and add new checks to the `test` recipe in the `justfile`.

With [direnv](https://direnv.net), the included `.envrc` loads the environment when you enter the directory; run `direnv allow` once.

To move to newer packages, run `devenv update` and commit the changed `devenv.lock`.

## Nix package

The Nix code lives in `nix/`: `nix/zig.nix` pins Zig for both the flake and devenv, and `nix/package.nix` builds the app. When the dependencies in `build.zig.zon` change, set `hash` in `nix/package.nix` to `lib.fakeHash`, run `nix build`, and copy the hash Nix reports. `nix flake update` moves the flake to newer packages; it has its own `flake.lock`, separate from `devenv.lock`.

## Videos in Git LFS

The MP4 files in `video/` are stored with [Git LFS](https://git-lfs.com): Git keeps a small pointer for each, and GitHub keeps the file itself. The devenv shell has `git-lfs`, so commit and push from there. Clone with Git LFS installed to get the videos instead of their pointers.

`git push` does not upload LFS files here, because Git LFS installs no pre-push hook in this repository. When you add or change a video, upload it before you push:

```sh
git lfs push origin main
git push origin main
```

Without that first step, GitHub gets only the pointer, and clones fail to download the video.

## Diagrams in the docs

The diagrams in `docs/diagrams/` are [Excalidraw](https://excalidraw.com) drawings saved as SVG with the scene inside, so each `.excalidraw.svg` is both the picture and its source. To change one, open the file in Excalidraw, edit it, and export it over the old file as SVG with **Embed scene** and **Background** on and dark mode off. Update its alt text in the guide when the meaning changes.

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

## Timing the terminal

`just bench-terminal design.kw` times how long `kann-was-cli terminal` takes to show a page in [Rex](terminal.md). It runs the real program and measures from what causes a picture until the terminal has it: starting the command, saving the design, turning a page, resizing the window or an agent's change over MCP. It works on a copy, so the design stays as it is. Run it in Rex or another terminal that draws pictures; anywhere else, such as in a script, it opens a session in Rex's server, which needs `rex` on the `PATH` but no window.

To see what a change brings, keep the numbers from before it and compare:

```sh
just bench-terminal design.kw --json before.json       # on the old code
just bench-terminal design.kw --compare before.json    # on the new code
just bench-terminal design.kw --only save --runs 100   # one scenario, more often
```

`--cli` times another build of `kann-was-cli`, and `--cells` and `--cell` set the terminal's size. Times vary with what else the machine does, so compare runs from the same machine and look at the median. How long Rex's app then takes to put the picture on the display isn't measured.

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
