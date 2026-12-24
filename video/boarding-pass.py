# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "scipy==1.18.1"]
# ///
"""Synthesizes the boarding pass film's soundtrack, in the teaser's key, tempo and instruments:

    uv run boarding-pass.py music.wav

96 BPM like boarding-pass.js: a beat is 0.625 s, a bar 2.5 s, the film 10 bars.
"""
import sys
from kit import *

groove(25, lambda t: 2.5 <= t < 20.9 or 22.5 <= t < 24.3, [0, 1, 2, 3, 0, 1, 2, 3, 0])
for t, m in ((0.02, 65), (0.3125, 69), (0.625, 72), (0.9375, 77)):
    put("keys", mallet(m), t, 0.4)
    put("keys", mallet(m - 12), t, 0.3)
put("keys", mallet(76), 1.25, 0.4, -0.3)
put("keys", mallet(74), 1.5625, 0.4, 0.3)
riff = [(0, 72), (0.75, 74), (1.5, 77), (2, 76), (2.5, 72), (3.25, 69)]
for bar in range(1, 8):
    for off, m in riff[: 6 if bar % 2 else 4]:
        m2 = m - 2 if bar % 4 == 3 and m in (76, 69) else m
        put("keys", mallet(m2, 0.22), bar * 2.5 + off * B, 0.3, 0.3)
        put("keys", mallet(m2, 0.18), bar * 2.5 + off * B + B * 0.75, 0.08, -0.5)


# ---- sounds on the picture; times from boarding-pass.js
def typing(at, d, n, pan=0.1):
    for i in range(n):
        put("fx", tick(), at + i * d / n + rng.random() * 0.006, 0.45 + 0.25 * rng.random(), pan)


put("fx", K, 0.02, 0.5), put("fx", K, 0.3125, 0.5), put("fx", K, 0.625, 0.5), put("fx", slam(), 0.94, 0.65)
whoosh(1.98, 0.6, 400, 3500, 0.5, -0.4), put("fx", noise_sweep(0.7, 250, 7000), 1.8, 0.7)
put("fx", slam(), 2.5, 0.8)
put("fx", click(), 3.125, 0.8), put("fx", slam(), 3.14, 0.55)
whoosh(3.5, 0.7, 300, 4000, 0.45)
for i in range(22):  # the layers landing
    put("fx", pop([60, 62, 65, 67, 69, 72, 74, 77][i % 8] + 12 * (i // 11), 0.035), 3.45 + i * 0.062, 0.24, -0.6 + 1.2 * rng.random())
put("fx", pop(81, 0.05), 3.86, 0.4)
for at in (5.0, 13.125):  # stickers
    put("fx", slam(), at, 0.75)
    whoosh(at - 0.05, 0.3, 800, 5000, 0.35)
for at in (5.625, 6.5625, 13.75, 14.375, 17.5):
    put("fx", click(), at, 0.8)
put("fx", pop(74), 5.78, 0.35), put("fx", pop(70), 6.62, 0.4), put("fx", pop(79), 13.88, 0.35)
whoosh(6.85, 0.6, 300, 1800, 0.3)
typing(7.1875, 0.82, 30)
put("fx", click(), 8.12, 0.8), put("fx", pop(76), 8.16, 0.35)
put("fx", noise_sweep(0.55, 500, 9000), 8.2, 0.5)
put("fx", slam(), 8.75, 0.8)  # the burgundy turns yellow
for i, m in enumerate((77, 81, 84, 89, 93, 96)):
    put("keys", mallet(m, 0.4), 8.75 + i * 0.045, 0.24, -0.5 + i * 0.2)
whoosh(10.05, 0.6, 300, 1800, 0.3)
typing(10.3125, 0.82, 32)
put("fx", click(), 11.25, 0.8), put("fx", pop(76), 11.28, 0.35)
put("fx", noise_sweep(0.55, 500, 9000), 11.32, 0.4)
for at, m in ((11.875, 81), (12.1875, 84)):  # First, then 1A
    put("fx", pop(m - 12, 0.09), at, 0.55), put("fx", K, at, 0.45)
    put("keys", mallet(m, 0.4), at, 0.35), put("keys", mallet(m + 5, 0.4), at + 0.07, 0.3)
whoosh(12.95, 0.6, 1800, 300, 0.3)
whoosh(14.8, 0.75, 250, 2600, 0.6, -0.2), whoosh(15.05, 0.5, 500, 3000, 0.35, -0.5)
for i in range(3):
    put("fx", pop(62, 0.03), 15.87 + i * 0.3125, 0.35, -0.4), put("fx", pop(74, 0.03), 15.95 + i * 0.3125, 0.35, -0.4)
typing(16.72, 0.62, 18, -0.3)
put("fx", slam(), 17.5, 0.8), whoosh(17.45, 0.3, 800, 5000, 0.35)
for m, at in ((84, 17.52), (89, 17.62)):
    put("keys", mallet(m, 0.3), at, 0.35)
whoosh(18.65, 0.6, 500, 4000, 0.5)
put("fx", noise_sweep(0.6, 600, 3000), 18.8, 0.25)
for at, m in ((19.0625, 72), (19.375, 77), (19.6875, 84)):  # the commits
    put("fx", pop(m, 0.07), at + 0.02, 0.5), put("keys", mallet(m, 0.35), at, 0.4)
put("fx", noise_sweep(0.75, 300, 9000), 20.3, 0.7)
logo(21.25)
write(sys.argv[1], 25)
