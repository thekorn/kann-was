#!/usr/bin/env bash
# Renders the film to $1, the 9:16 one with VERTICAL=1. Takes about five minutes.
set -euo pipefail
[[ $# == 1 ]] || { echo "usage: [VERTICAL=1] $0 film.mp4" >&2; exit 1; }
film="$(realpath "$1")"
cd "$(dirname "$0")"
out="out/$([[ -n "${VERTICAL:-}" ]] && echo vertical || echo wide)"
rm -rf "$out"
mkdir -p "$out"
finish() { for pid in "$@"; do wait "$pid"; done; }

# Four browsers, each taking every fourth block of 75 frames.
work() { for ((f = $1 * 75; f < 1200; f += 300)); do node render.mjs frames $f $((f + 75)); done; }
pids=()
for w in 0 1 2 3; do work $w & pids+=($!); done
finish "${pids[@]}"
# The fastest shots need more samples for a smooth blur.
pids=()
for r in "132 143" "143 153" "772 788" "1038 1051"; do node render.mjs smooth $r & pids+=($!); done
finish "${pids[@]}"
uv run music.py "$out/music.wav"
uv run blend.py "$out/music.wav" "$film"
