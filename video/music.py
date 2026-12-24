# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "scipy==1.18.1"]
# ///
"""Synthesizes the soundtrack from nothing but numpy, so there is no license to clear:

    uv run music.py music.wav

96 BPM like film.js: a beat is 0.625 s, a bar 2.5 s, the film 8 bars.
"""
import sys
from kit import *

groove(20, lambda t: 2.5 <= t < 15.9 or 17.5 <= t < 19.3, [0, 1, 2, 3, 0, 1, 0])
# Lead: a question that goes up in bar 1, answered through the film.
for t, m in ((0.02, 65), (0.3125, 69), (0.625, 72), (0.9375, 77)):
    put("keys", mallet(m), t, 0.4)
    put("keys", mallet(m - 12), t, 0.3)
put("keys", mallet(74), 1.25, 0.4, -0.3)
put("keys", mallet(76), 1.5625, 0.4, 0.3)
riff = [(0, 72), (0.75, 74), (1.5, 77), (2, 76), (2.5, 72), (3.25, 69)]
for bar in (1, 2, 3, 4, 5):
    for off, m in riff[: 6 if bar % 2 else 4]:
        m2 = m if bar not in (3, 4) else m - (2 if m in (76, 69) and bar == 3 else 0)
        put("keys", mallet(m2, 0.22), bar * 2.5 + off * B, 0.3, 0.3)
        put("keys", mallet(m2, 0.18), bar * 2.5 + off * B + B * 0.75, 0.08, -0.5)

# ---- sounds on the picture; times from film.js
put("fx", K, 0.02, 0.5), put("fx", K, 0.3125, 0.5), put("fx", slam(), 0.94, 0.55)
put("fx", noise_sweep(1.0, 250, 7000), 1.5, 0.75)
t = tt(0.62)
put("fx", sweep(70 + 500 * (t / 0.62) ** 3) * (t / 0.62) ** 2, 1.88, 0.3)
put("fx", slam(), 2.5, 0.8)
put("fx", sweep(300 + 500 * tt(0.7) / 0.7) * np.sin(np.pi * tt(0.7) / 0.7) ** 2, 2.86, 0.16)  # the drag
put("fx", click(), 2.86, 0.5), put("fx", click(), 3.58, 0.4)
for at, m in ((3.75, 60), (4.0625, 81), (4.375, 74), (4.6875, 77)):
    put("fx", pop(m), at + 0.03, 0.4)
whoosh(4.5, 0.7, 300, 2200, 0.35)
for at, g in ((5.0, 0.75), (9.375, 0.75), (11.25, 0.75)):
    put("fx", slam(), at, g)
    whoosh(at - 0.05, 0.3, 800, 5000, 0.35)
for at in (6.25, 6.74, 12.5):
    put("fx", click(), at, 0.8)
put("fx", pop(70), 6.8, 0.4)
whoosh(7.0, 0.6, 300, 1800, 0.3)
for i in range(28):
    put("fx", tick(), 7.2 + i * 0.86 / 28 + rng.random() * 0.006, 0.45 + 0.25 * rng.random(), 0.1)
put("fx", click(), 8.12, 0.8), put("fx", pop(76), 8.16, 0.35)
put("fx", noise_sweep(0.55, 500, 9000), 8.2, 0.5)
put("fx", slam(), 8.75, 0.75)  # the sun turns amber
for i, m in enumerate((77, 81, 84, 89, 93, 96)):
    put("keys", mallet(m, 0.4), 8.75 + i * 0.045, 0.24, -0.5 + i * 0.2)
whoosh(10.15, 0.75, 250, 2600, 0.6, -0.2), whoosh(10.45, 0.5, 500, 3000, 0.35, -0.5)
for i in range(6):
    put("fx", pop(62 if i < 3 else 74, 0.03), 10.96 + i * 0.055, 0.35, -0.4)
for i in range(10):
    put("fx", tick(), 11.88 + i * 0.042, 0.5, -0.3)
for m, at in ((84, 12.52), (89, 12.62)):
    put("keys", mallet(m, 0.3), at, 0.35)
whoosh(13.05, 0.4, 500, 4000, 0.5)
for i, at in enumerate((13.125, 13.4375, 13.75, 14.0625, 14.375, 14.6875)):
    put("fx", pop([65, 69, 72, 74, 77, 81][i], 0.07), at + 0.02, 0.5, -0.5 + i * 0.2)
    put("keys", mallet([65, 69, 72, 74, 77, 81][i], 0.25), at, 0.35, -0.5 + i * 0.2)
put("fx", click(), 14.12, 0.5, 0.2)
for i in range(16):
    put("fx", tick(), 14.5 + i * 0.6 / 16, 0.35)
put("fx", noise_sweep(0.75, 300, 9000), 15.3, 0.7)
logo(16.25)
write(sys.argv[1], 20)
