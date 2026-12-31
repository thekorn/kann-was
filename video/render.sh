#!/usr/bin/env bash
# Renders a film to $1: the teaser, the boarding pass film with
# FILM=boarding-pass or the Rex film with FILM=rex; the first two in 9:16 with
# VERTICAL=1. Takes five to twenty minutes.
set -euo pipefail
[[ $# == 1 ]] || { echo "usage: [FILM=boarding-pass|rex] [VERTICAL=1] $0 film.mp4" >&2; exit 1; }
target="$(realpath "$1")"
cd "$(dirname "$0")"
# The fastest shots need more samples for a smooth blur.
if [[ "${FILM:-}" == boarding-pass ]]; then
  out="out/boarding-pass${VERTICAL:+-vertical}" music=boarding-pass.py frames=1500
  smooth=("128 152" "186 200" "878 900" "1104 1140" "1244 1256" "1338 1351")
elif [[ "${FILM:-}" == rex ]]; then
  [[ -z "${VERTICAL:-}" ]] || { echo "the Rex film is 16:9 only" >&2; exit 1; }
  out=out/rex music=rex.py frames=2550
  smooth=("115 162" "180 200" "268 288" "367 398" "488 512" "597 606" "634 644" "672 681" "709 719"
    "748 768" "833 853" "973 992" "1051 1084" "1197 1223" "1275 1300" "1330 1350" "1420 1440"
    "1507 1527" "1603 1623" "1687 1707" "1755 1785" "1893 1918" "2050 2066" "2105 2118"
    "2294 2306" "2388 2401")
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
printf '%s\n' "${smooth[@]}" | xargs -P 4 -L 1 node render.mjs smooth
uv run "$music" "$out/music.wav"
uv run blend.py "$out/music.wav" "$target"
