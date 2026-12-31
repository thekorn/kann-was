#!/bin/sh
# Starts kann-was-mcp: from the PATH, else this checkout's zig build, else the Mac app.
set -eu

if command -v kann-was-mcp >/dev/null 2>&1; then
	exec kann-was-mcp "$@"
fi

repo=$(cd "$(dirname "$0")/../../.." && pwd)
for bin in "$repo/zig-out/bin/kann-was-mcp" /Applications/KannWas.app/Contents/MacOS/kann-was-mcp; do
	if [ -x "$bin" ]; then
		exec "$bin" "$@"
	fi
done

echo "kann-was-mcp not found: run 'zig build' in $repo or put kann-was-mcp on the PATH" >&2
exit 1
