# Project commands. Run them in the devenv shell, which provides just, zig,
# codebook-lsp and python3. `just` alone lists the recipes.

default:
    @just --list

# Check the Zig pin, build, test, lint, spell check, test the Tree-sitter grammar and build the Zed extension; `devenv test` runs this
test:
    zig version | grep -q '^0\.17\.'
    zig build
    zig build test
    zig build lint
    codebook-lsp lint --unique .
    cd tree-sitter-kannwas && tree-sitter test
    cargo fmt --check --manifest-path editors/zed/Cargo.toml
    cargo build --quiet --release --target wasm32-wasip2 --manifest-path editors/zed/Cargo.toml

# Start the desktop editor, passing any arguments on, such as a design to open
run-app *args:
    LD_LIBRARY_PATH="${KANN_WAS_LIBRARY_PATH:-}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" zig build run -- {{ args }}

# Build the web editor and serve it at http://localhost:<port>
run-web port="8000":
    zig build web
    python3 -m http.server {{ port }} -d zig-out/web

# Build the Zed extension and stage it for "zed: install dev extension", by default in zig-out/zed-kannwas
zed-extension dir="":
    zig build
    editors/zed/stage.sh {{ dir }}
