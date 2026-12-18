#!/usr/bin/env bash
# Builds the Zed extension and stages it as a folder for Zed's
# "zed: install dev extension" command, by default zig-out/zed-kannwas.
#
# The staged folder holds the compiled extension.wasm and no Cargo.toml, so Zed
# loads it without needing Rust itself. Its extension.toml reads the grammar
# from this checkout at the current commit instead of from GitHub, so it works
# for a private repository and for commits that aren't pushed yet. The query
# files are linked, not copied: after editing them, run "zed: rebuild dev
# extension" without staging again.
set -euo pipefail

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(git -C "$src" rev-parse --show-toplevel)"
dest="${1:-$repo/zig-out/zed-kannwas}"
rev="$(git -C "$repo" rev-parse HEAD)"

if ! git -C "$repo" cat-file -e "$rev:tree-sitter-kannwas/src/parser.c" 2>/dev/null; then
  echo "error: commit $rev has no tree-sitter-kannwas/src/parser.c; commit the grammar first" >&2
  exit 1
fi
if ! git -C "$repo" diff --quiet HEAD -- tree-sitter-kannwas/src; then
  echo "warning: the grammar in tree-sitter-kannwas/src has uncommitted changes; Zed uses the committed $rev" >&2
fi

cargo build --quiet --release --target wasm32-wasip2 \
  --manifest-path "$src/Cargo.toml" --target-dir "$src/target"

mkdir -p "$dest"
cp "$src/target/wasm32-wasip2/release/zed_kannwas.wasm" "$dest/extension.wasm"
ln -sfn "$src/languages" "$dest/languages"

# Point [grammars.kannwas] at this checkout and commit.
awk -v url="file://$repo" -v rev="$rev" '
  /^\[/ { grammar = ($0 == "[grammars.kannwas]") }
  grammar && /^repository = / { print "repository = \"" url "\""; next }
  grammar && /^rev = / { print "rev = \"" rev "\""; next }
  { print }
' "$src/extension.toml" >"$dest/extension.toml"

# Zed keeps its clone of the grammar here; drop it so a moved checkout or a
# new commit is cloned afresh.
rm -rf "$dest/grammars"

echo "Staged the Kannwas extension at $dest (grammar from $rev)."
echo "In Zed, run \"zed: install dev extension\" and pick that folder, or \"zed: rebuild dev extension\" if it is installed."
