# Project commands. Run them in the devenv shell, which provides just, zig,
# codebook-lsp and python3. `just` alone lists the recipes.

default:
    @just --list

# Check the Zig pin, build, test, lint, check video/ and webpage/ with oxlint and oxfmt, spell check, test the Tree-sitter grammar and build the Zed extension; `devenv test` runs this
test:
    zig version | grep -q '^0\.17\.'
    zig build
    zig build test
    zig build lint
    pnpm install --frozen-lockfile
    pnpm exec oxlint --deny-warnings video webpage
    pnpm exec oxfmt --check video webpage
    codebook-lsp lint --unique .
    cd tree-sitter-kannwas && tree-sitter test
    cargo fmt --check --manifest-path editors/zed/Cargo.toml
    cargo build --quiet --release --target wasm32-wasip2 --manifest-path editors/zed/Cargo.toml

# Run the tests under zig-cov and report line coverage of src/ outside test blocks, passing zig-cov options on, such as --format=html --output=zig-out/coverage.html
coverage *args:
    "$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths .#zig-cov)/bin/zig-cov" test \
        --include="{{ justfile_directory() }}/src/" --exclude=src/test_runner.zig --exclude=src/tests.zig --exclude-tests {{ args }}

# Start the desktop editor, optimized, passing any arguments on, such as a design to open; KANN_WAS_OPTIMIZE=Debug for a debug build
run-app *args:
    LD_LIBRARY_PATH="${KANN_WAS_LIBRARY_PATH:-}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" zig build run -Doptimize="${KANN_WAS_OPTIMIZE:-ReleaseFast}" -- {{ args }}

# Run kann-was-cli, optimized, such as to draw a page of a design in this terminal, which must support the kitty graphics protocol, as Rex does: just cli terminal design.kw "Page title" --width 100
[no-exit-message, positional-arguments]
cli *args:
    @zig build cli -Doptimize=ReleaseFast
    @zig-out/bin/kann-was-cli "$@"

# Build the Mac app, zig-out/KannWas.app, for macOS 13 and later and sign it ad hoc (macOS only)
mac-app:
    zig build app -Doptimize=ReleaseFast -Dtarget=native-macos.13.0
    codesign --force --sign - zig-out/KannWas.app

# Time the canvas's frames while it pans and zooms a design, offscreen, passing options on, such as --render, --json before.json or --compare before.json
bench design *args:
    LD_LIBRARY_PATH="${KANN_WAS_LIBRARY_PATH:-}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" zig build bench -Doptimize=ReleaseFast -- {{ design }} {{ args }}

# Time how long kann-was-cli takes to show a design in Rex, passing options on, such as --json before.json or --compare before.json; without a terminal it runs in a session of Rex's server
[no-exit-message, positional-arguments]
bench-terminal *args:
    @zig build bench-terminal -Doptimize=ReleaseFast
    @zig-out/bin/kann-was-bench-terminal "$@"

# Build the web editor and serve it at http://localhost:<port>
run-web port="8000":
    zig build web
    python3 tools/serve-web.py {{ port }} zig-out/web

# Build the website in webpage/ and deploy it to www.kann-was.design on Cloudflare; needs CLOUDFLARE_API_TOKEN with Workers Scripts and Workers Routes edit permissions
deploy-webpage:
    pnpm install --frozen-lockfile && cd webpage && pnpm build && pnpm exec cf deploy dist

# Build the Zed extension and stage it for "zed: install dev extension", by default in zig-out/zed-kannwas
zed-extension dir="":
    zig build
    editors/zed/stage.sh {{ dir }}
