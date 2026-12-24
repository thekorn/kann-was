#!/usr/bin/env bash
# Renders a film to $1: the teaser, or the boarding pass film with
# FILM=boarding-pass; in 9:16 with VERTICAL=1. Takes five to ten minutes.
set -euo pipefail
[[ $# == 1 ]] || { echo "usage: [FILM=boarding-pass] [VERTICAL=1] $0 film.mp4" >&2; exit 1; }
target="$(realpath "$1")"
cd "$(dirname "$0")"
# The fastest shots need more samples for a smooth blur.
if [[ "${FILM:-}" == boarding-pass ]]; then
  out="out/boarding-pass${VERTICAL:+-vertical}" music=boarding-pass.py frames=1500
  smooth=("128 152" "186 200" "878 900" "1104 1140" "1244 1256" "1338 1351")
else
  out="out/$([[ -n "${VERTICAL:-}" ]] && echo vertical || echo wide)" music=music.py frames=1200
  smooth=("132 143" "143 153" "772 788" "1038 1051")
fi
rm -rf "$out"
mkdir -p "$out"
finish() { for pid in "$@"; do wait "$pid"; done; }

# Four browsers, each taking every fourth block of 75 frames.
work() { for ((f = $1 * 75; f < frames; f += 300)); do node render.mjs frames $f $((f + 75)); done; }
pids=()
for w in 0 1 2 3; do work $w & pids+=($!); done
finish "${pids[@]}"
pids=()
for r in "${smooth[@]}"; do node render.mjs smooth $r & pids+=($!); done
finish "${pids[@]}"
uv run "$music" "$out/music.wav"
uv run blend.py "$out/music.wav" "$target"
