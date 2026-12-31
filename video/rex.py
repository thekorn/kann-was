# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "scipy==1.18.1"]
# ///
"""Synthesizes the Rex film's soundtrack, in the teaser's key, tempo and instruments:

    uv run rex.py music.wav

96 BPM like rex.js: a beat is 0.625 s, a bar 2.5 s, the film 17 bars.
"""
import sys
from kit import *

# The drums rest where the panes close and while Rex is quit.
groove(42.5, lambda t: 2.5 <= t < 20 or 21.25 <= t < 34 or 35.6 <= t < 38.3 or 40 <= t < 41.8, [0, 1, 2, 3] * 4)
for t, m in ((0.02, 65), (0.32, 69), (0.62, 72), (0.9375, 77)):
    put("keys", mallet(m), t, 0.4)
    put("keys", mallet(m - 12), t, 0.3)
put("keys", mallet(76), 1.25, 0.4, -0.3)
put("keys", mallet(74), 1.5625, 0.4, 0.3)
riff = [(0, 72), (0.75, 74), (1.5, 77), (2, 76), (2.5, 72), (3.25, 69)]
high = [(0, 77), (0.5, 76), (1.5, 72), (2.25, 74), (3, 76)]
for bar in [*range(1, 13), 14]:
    if bar == 4:  # the pane on every side has its own notes
        continue
    for off, m in high if bar in (6, 7, 10, 11) else riff[: 6 if bar % 2 else 4]:
        m2 = m - 2 if bar % 4 == 3 and m in (76, 69) else m
        put("keys", mallet(m2, 0.22), bar * 2.5 + off * B, 0.3, 0.3)
        put("keys", mallet(m2, 0.18), bar * 2.5 + off * B + B * 0.75, 0.08, -0.5)


# ---- sounds on the picture; times from rex.js
def typing(at, d, n, pan=0.1):
    for i in range(n):
        put("fx", tick(), at + i * d / n + rng.random() * 0.006, 0.45 + 0.25 * rng.random(), pan)


def ran(at):
    """Enter."""
    put("fx", click(), at, 0.8), put("fx", pop(65, 0.04), at + 0.01, 0.35)


def recolored(at):
    put("fx", slam(), at, 0.8)
    for i, m in enumerate((77, 81, 84, 89, 93, 96)):
        put("keys", mallet(m, 0.4), at + i * 0.045, 0.24, -0.5 + i * 0.2)


put("fx", K, 0.02, 0.5), put("fx", K, 0.32, 0.5), put("fx", K, 0.62, 0.5), put("fx", slam(), 0.94, 0.65)
whoosh(1.98, 0.6, 400, 3500, 0.5, -0.4), put("fx", noise_sweep(0.6, 250, 7000), 1.9, 0.6)
put("fx", slam(), 2.5, 0.8), whoosh(2.7, 0.5, 300, 3000, 0.4)
for at in (3.05, 6.35, 12.5, 16.25, 20.15, 22.25, 25.15, 29.6):  # the camera, in
    whoosh(at, 0.6, 300, 1800, 0.3)
for at in (4.6, 8.3, 14, 17.65, 21.45, 23.8, 28.2, 31.75):  # and out
    whoosh(at, 0.6, 1800, 300, 0.3)
typing(3.32, 0.88, 40), ran(4.375)
for i in range(12):  # the picture comes in, row by row
    put("fx", pop(60 + 2 * i, 0.025), 4.58 + i * 0.034, 0.16, -0.5)
typing(6.74, 1.21, 60), ran(8.125)
whoosh(8.3, 0.5, 400, 3000, 0.5, 0.5)
for at in (5.0, 8.75, 15.3125, 18.75, 28.125, 32.1875, 35.9375):  # stickers
    put("fx", slam(), at, 0.75)
    whoosh(at - 0.05, 0.3, 800, 5000, 0.35)
put("fx", pop(74), 9.86, 0.35)
for (at, side), notes in zip(((10, -0.6), (10.625, 0), (11.25, 0), (11.875, 0.6)), ((65, 72, 77), (69, 76, 81), (62, 69, 74), (72, 77, 84))):
    put("fx", slam(), at, 0.45, side), whoosh(at + 0.05, 0.3, 500, 4000, 0.45, side)
    for i, m in enumerate(notes):
        put("keys", mallet(m, 0.35), at + i * 0.05, 0.34, side)
typing(12.85, 0.75, 34), ran(13.75), recolored(14.375)
typing(16.5, 0.85, 54), ran(17.5)
put("fx", pop(70, 0.09), 17.53, 0.45), whoosh(17.95, 0.5, 500, 4500, 0.5, -0.3)
put("fx", slam(), 18.125, 0.7, -0.4), put("keys", mallet(84, 0.35), 18.125, 0.35, -0.4), put("keys", mallet(89, 0.35), 18.2, 0.3, -0.4)
whoosh(20.05, 0.6, 3500, 300, 0.5)
put("fx", tick(), 20.46, 0.8), typing(20.7, 0.3, 6), ran(21.25)
put("fx", slam(), 21.27, 0.6), put("fx", pop(77), 21.65, 0.4)
typing(22.5, 0.75, 20, -0.2), ran(23.4375)
for at, m in ((23.65, 72), (24.0625, 77), (26.875, 74), (28.4375, 77)):  # the agent's tools
    put("fx", pop(m, 0.05), at, 0.4, -0.4)
recolored(24.375)
typing(25.45, 0.95, 37, -0.2), ran(26.5625)
for at, m in ((27.1875, 81), (27.5, 84)):  # First, then 1A
    put("fx", pop(m - 12, 0.09), at, 0.55), put("fx", K, at, 0.45)
    put("keys", mallet(m, 0.4), at, 0.35), put("keys", mallet(m + 5, 0.4), at + 0.07, 0.3)
whoosh(29.35, 0.5, 400, 3500, 0.5)
for at, m in ((30, 69), (30.3125, 72)):
    put("fx", tick(), at, 0.9), put("fx", pop(m, 0.03), at, 0.4, -0.3)
put("fx", pop(79), 30.64, 0.4)
typing(30.8, 0.5, 11), ran(31.5)
whoosh(31.7, 0.5, 400, 3000, 0.5, 0.5), put("fx", slam(), 31.875, 0.6)
put("fx", pop(67), 33.62, 0.3), put("fx", pop(70), 33.67, 0.3)
for at in (33.75, 34.0625):
    put("fx", click(), at, 0.9), put("fx", K, at, 0.7)
t = tt(0.36)
put("fx", sweep(900 - 700 * t / 0.36) * (t / 0.36) * 0.4, 34.06, 0.3)  # the window shuts
put("fx", slam(), 34.4, 0.8)
put("fx", click(), 35, 0.9), put("fx", pop(77, 0.08), 35.03, 0.5)
put("fx", noise_sweep(0.55, 300, 8000), 35.06, 0.5)
put("fx", slam(), 35.625, 0.9)
for i, m in enumerate((65, 72, 77, 81, 84)):
    put("keys", mallet(m, 0.5), 35.625 + i * 0.05, 0.3, -0.4 + i * 0.2)
put("fx", noise_sweep(0.75, 300, 9000), 37.8, 0.7)
logo(38.75)
write(sys.argv[1], 42.5)
