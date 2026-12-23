# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "scipy==1.18.1"]
# ///
"""Synthesizes the soundtrack from nothing but numpy, so there is no license to clear:

    uv run music.py music.wav

96 BPM like film.js: a beat is 0.625 s, a bar 2.5 s, the film 8 bars.
"""
import sys
import numpy as np
from scipy.signal import butter, sosfilt, fftconvolve
from scipy.io import wavfile

SR = 48000
B = 0.625
N = int(20 * SR)
rng = np.random.default_rng(7)
buses = {k: np.zeros((N + SR * 4, 2)) for k in ("drums", "bass", "keys", "fx")}


def env(n, a=0.002, d=0.2):
    t = np.arange(n) / SR
    return np.minimum(1, t / a) * np.exp(-t / d)


def pass_filter(x, kind, f):
    return sosfilt(butter(2, f, kind, fs=SR, output="sos"), x)


def put(bus, x, at, gain=1.0, pan=0.0):
    i = int(at * SR)
    if i < 0:
        x, i = x[-i:], 0
    a = (pan + 1) * np.pi / 4
    x = x[: len(buses[bus]) - i]
    buses[bus][i : i + len(x), 0] += x * gain * np.cos(a) * 1.414
    buses[bus][i : i + len(x), 1] += x * gain * np.sin(a) * 1.414


def tt(d):
    return np.arange(int(d * SR)) / SR


def sweep(f):
    return np.sin(2 * np.pi * np.cumsum(f) / SR)


def hz(m):
    return 440 * 2 ** ((m - 69) / 12)


# ---- instruments
def kick():
    t = tt(0.4)
    return np.tanh(1.8 * sweep(46 + 130 * np.exp(-t / 0.028)) * np.exp(-t / 0.13)) + 0.2 * pass_filter(rng.normal(size=len(t)), "high", 2500) * np.exp(-t / 0.004)


def clap():
    t = tt(0.3)
    n = pass_filter(rng.normal(size=len(t)), "band", [900, 5200])
    e = sum(np.where(t >= o, np.exp(-(t - o) / 0.008), 0) for o in (0, 0.011, 0.022)) + 0.7 * np.where(t >= 0.03, np.exp(-(t - 0.03) / 0.075), 0)
    return n * e * 0.7


def hat(d=0.03):
    t = tt(0.2)
    return pass_filter(rng.normal(size=len(t)), "high", 7500) * np.exp(-t / d) * 0.4


def bass(m, d):
    t = tt(d)
    f = hz(m)
    x = np.sin(2 * np.pi * f * t) + 0.45 * np.sign(np.sin(2 * np.pi * f * t)) * np.exp(-t / 0.12)
    x = pass_filter(np.tanh(1.4 * x), "low", 480)
    return x * np.minimum(1, t / 0.004) * np.minimum(1, (d - t) / 0.03)


def mallet(m, d=0.35):
    """A round marimba-like note, the film's lead."""
    t = tt(d * 3)
    f = hz(m)
    return (np.sin(2 * np.pi * f * t) * np.exp(-t / d) + 0.24 * np.sin(2 * np.pi * 3.99 * f * t) * np.exp(-t / 0.05) + 0.05 * np.sin(2 * np.pi * 9.2 * f * t) * np.exp(-t / 0.02)) * np.minimum(1, t / 0.002)


def stab(notes, d=0.16):
    t = tt(0.7)
    x = sum(((hz(m + c) * t) % 1 * 2 - 1) for m in notes for c in (-0.06, 0.07))
    return pass_filter(pass_filter(x, "low", 2600), "high", 380) * env(len(t), 0.003, d) / len(notes)


def noise_sweep(d, f0, f1, up=True, res=0.6):
    """Band noise whose center glides from f0 to f1, built from short windows."""
    n = int(d * SR)
    x = rng.normal(size=n + 4096)
    out = np.zeros(n + 4096)
    w = 1024
    win = np.hanning(2 * w)
    for i in range(0, n, w):
        p = i / n
        f = f0 * (f1 / f0) ** p
        seg = x[i : i + 2 * w]
        if len(seg) < 2 * w:
            break
        out[i : i + 2 * w] += pass_filter(seg, "band", [f * (1 - res / 2), min(f * (1 + res), 20000)]) * win
    out = out[:n]
    p = np.arange(n) / n
    return out * (p**2.2 if up else np.sin(np.pi * p) ** 1.5)


def pop(m=72, d=0.05):
    t = tt(0.18)
    return sweep(hz(m) * (0.6 + 0.8 * np.minimum(1, t / 0.03))) * env(len(t), 0.001, d)


def slam():
    t = tt(0.7)
    return np.tanh(2.2 * sweep(42 + 90 * np.exp(-t / 0.05)) * np.exp(-t / 0.2)) + 0.5 * pass_filter(rng.normal(size=len(t)), "band", [500, 2200]) * np.exp(-t / 0.04)


def tick():
    t = tt(0.04)
    return pass_filter(rng.normal(size=len(t)), "band", [2200 + 1500 * rng.random(), 7000]) * np.exp(-t / 0.005)


def click():
    t = tt(0.06)
    x = np.sin(2 * np.pi * 1900 * t) * np.exp(-t / 0.004) + 0.8 * pass_filter(rng.normal(size=len(t)), "high", 2500) * np.exp(-t / 0.003)
    return x


def whoosh(at, d=0.5, f0=400, f1=3500, gain=0.5, pan=0.0):
    put("fx", noise_sweep(d, f0, f1, up=False), at - d * 0.55, gain, pan)


# ---- arrangement. F major: F, Dm, B♭, C
K, C = kick(), clap()
chords = [(53, [57, 60, 65, 69]), (50, [57, 60, 62, 65]), (46, [58, 62, 65, 70]), (48, [58, 60, 64, 67])]
on = lambda t: 2.5 <= t < 15.9 or 17.5 <= t < 19.3
beats = np.arange(0, 20, B)
for i, t in enumerate(beats):
    if on(t):
        if i % 4 == 0:
            put("drums", K, t, 0.95)
        if i % 4 == 1:
            put("drums", K, t + B * 0.5, 0.7)
        if i % 4 == 2:
            put("drums", K, t + B * 0.25, 0.75)
        if i % 2 == 1:
            put("drums", C, t, 0.62)
        for k in range(4):
            swing = 0.03 if k % 2 else 0
            put("drums", hat(0.07 if (i % 4 == 3 and k == 2) else 0.022), t + k * B / 4 + swing, [0.42, 0.2, 0.55, 0.24][k], 0.25)
for bar in range(1, 8):
    root, ch = chords[(bar - 1) % 4]
    if bar == 7:
        root, ch = chords[0]
    t0 = bar * 2.5
    for off, d, o in ((0, 0.5, 0), (0.75, 0.2, 0), (1.5, 0.35, 0), (2.25, 0.3, 12), (3.0, 0.3, 7), (3.5, 0.25, 0)):
        t = t0 + off * B
        if on(t):
            put("bass", bass(root - 12 + o, d * 1.1), t, 0.6)
    for off in (0.5, 1.75, 2.5, 3.25):
        t = t0 + off * B
        if on(t):
            put("keys", stab(ch), t, 0.36, -0.2)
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
# The drop out, then the logo.
put("fx", slam(), 16.25, 0.6), put("fx", pop(67, 0.12), 16.27, 0.55)
put("keys", mallet(72), 16.42, 0.45), put("keys", mallet(76), 16.62, 0.45)
t = tt(0.27)
put("fx", sweep(1700 - 1200 * t / 0.27) * (t / 0.27) * 0.5, 16.605, 0.3)
put("fx", slam(), 16.875, 0.9), put("drums", C, 16.875, 0.5)
for i in range(8):
    put("fx", pop(65 + [0, 4, 7, 9, 12, 16, 19, 24][i], 0.05), 17.06 + i * 0.045, 0.33, -0.5 + i / 7)
put("fx", noise_sweep(0.3, 800, 8000), 17.2, 0.5)
put("fx", slam(), 17.5, 1.0)
t = tt(2.2)
put("fx", pass_filter(rng.normal(size=len(t)), "high", 4500) * np.exp(-t / 0.55), 17.5, 0.2)  # crash
for m in (53, 57, 60, 65, 69, 72, 77):
    put("keys", mallet(m, 0.9), 17.5, 0.3, (m - 65) / 20)
for i, m in enumerate((77, 81, 84, 89)):
    put("keys", mallet(m, 0.3), 18.75 + i * 0.08, 0.28, -0.3 + 0.2 * i)
# "Kann was." Two last notes.
put("keys", mallet(72, 0.5), 19.375 - B / 2, 0.45), put("keys", mallet(65, 0.9), 19.375, 0.55), put("keys", mallet(53, 0.9), 19.375, 0.5), put("drums", K, 19.375, 0.8)

# ---- mix: the kick ducks bass and keys, keys and effects share a small room
t = tt(1.1)
ir = np.stack([pass_filter(rng.normal(size=len(t)), "band", [600, 6000]) * np.exp(-t / 0.22) for _ in range(2)], 1)
ir /= np.sqrt((ir**2).sum(0))
low = np.abs(pass_filter(buses["drums"][:, 0], "low", 120))
duck = 1 - 0.75 * np.clip(pass_filter(low, "low", 12) * 3.2, 0, 1)
buses["bass"] *= duck[:, None]
buses["keys"] *= (0.35 + 0.65 * duck)[:, None]
send = buses["keys"] * 0.22 + buses["fx"] * 0.1
wet = np.stack([fftconvolve(send[:, c], ir[:, c])[: len(send)] for c in (0, 1)], 1)
mix = buses["drums"] * 0.9 + buses["bass"] * 0.75 + buses["keys"] * 0.95 + buses["fx"] * 0.7 + wet
mix = mix[:N]
mix = np.stack([pass_filter(mix[:, c], "high", 28) for c in (0, 1)], 1)
mix = np.stack([mix[:, c] - 0.3 * sosfilt(butter(1, [220, 420], "band", fs=SR, output="sos"), mix[:, c]) for c in (0, 1)], 1)  # less mud
mix = np.tanh(mix * 0.62 / np.percentile(np.abs(mix), 99.7))
mix /= np.abs(mix).max()
f = int(0.35 * SR)
mix[-f:] *= np.linspace(1, 0, f)[:, None] ** 1.5
wavfile.write(sys.argv[1], SR, (mix * 0.84 * 32767).astype(np.int16))
