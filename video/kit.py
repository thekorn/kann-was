"""The instruments, groove, logo sounds and mix the films' soundtracks share."""
import numpy as np
from scipy.signal import butter, sosfilt, fftconvolve
from scipy.io import wavfile

SR = 48000
B = 0.625
rng = np.random.default_rng(7)
buses = {k: np.zeros((SR * 64, 2)) for k in ("drums", "bass", "keys", "fx")}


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


# ---- the groove. F major: F, Dm, B♭, C
K, C = kick(), clap()
chords = [(53, [57, 60, 65, 69]), (50, [57, 60, 62, 65]), (46, [58, 62, 65, 70]), (48, [58, 60, 64, 67])]


def groove(seconds, on, bars):
    """Drums while `on(t)`, with bass and stabs on the chord `bars` names for each bar after the first."""
    for i, t in enumerate(np.arange(0, seconds, B)):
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
    for bar in range(1, len(bars) + 1):
        root, ch = chords[bars[bar - 1]]
        t0 = bar * 2.5
        for off, d, o in ((0, 0.5, 0), (0.75, 0.2, 0), (1.5, 0.35, 0), (2.25, 0.3, 12), (3.0, 0.3, 7), (3.5, 0.25, 0)):
            t = t0 + off * B
            if on(t):
                put("bass", bass(root - 12 + o, d * 1.1), t, 0.6)
        for off in (0.5, 1.75, 2.5, 3.25):
            t = t0 + off * B
            if on(t):
                put("keys", stab(ch), t, 0.36, -0.2)


def logo(at):
    """The logo landing at `at`, as kit.js draws it."""
    put("fx", slam(), at, 0.6), put("fx", pop(67, 0.12), at + 0.02, 0.55)
    put("keys", mallet(72), at + 0.17, 0.45), put("keys", mallet(76), at + 0.37, 0.45)
    t = tt(0.27)
    put("fx", sweep(1700 - 1200 * t / 0.27) * (t / 0.27) * 0.5, at + 0.355, 0.3)
    put("fx", slam(), at + 0.625, 0.9), put("drums", C, at + 0.625, 0.5)
    for i in range(8):
        put("fx", pop(65 + [0, 4, 7, 9, 12, 16, 19, 24][i], 0.05), at + 0.81 + i * 0.045, 0.33, -0.5 + i / 7)
    put("fx", noise_sweep(0.3, 800, 8000), at + 0.95, 0.5)
    put("fx", slam(), at + 1.25, 1.0)
    t = tt(2.2)
    put("fx", pass_filter(rng.normal(size=len(t)), "high", 4500) * np.exp(-t / 0.55), at + 1.25, 0.2)  # crash
    for m in (53, 57, 60, 65, 69, 72, 77):
        put("keys", mallet(m, 0.9), at + 1.25, 0.3, (m - 65) / 20)
    for i, m in enumerate((77, 81, 84, 89)):
        put("keys", mallet(m, 0.3), at + 2.5 + i * 0.08, 0.28, -0.3 + 0.2 * i)
    # "Kann was." Two last notes.
    put("keys", mallet(72, 0.5), at + 3.125 - B / 2, 0.45), put("keys", mallet(65, 0.9), at + 3.125, 0.55), put("keys", mallet(53, 0.9), at + 3.125, 0.5), put("drums", K, at + 3.125, 0.8)


def write(path, seconds):
    """Mixes the first `seconds`: the kick ducks bass and keys, keys and effects share a small room."""
    n = int(seconds * SR)
    for k in buses:
        buses[k] = buses[k][: n + SR * 4]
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
    mix = mix[:n]
    mix = np.stack([pass_filter(mix[:, c], "high", 28) for c in (0, 1)], 1)
    mix = np.stack([mix[:, c] - 0.3 * sosfilt(butter(1, [220, 420], "band", fs=SR, output="sos"), mix[:, c]) for c in (0, 1)], 1)  # less mud
    mix = np.tanh(mix * 0.62 / np.percentile(np.abs(mix), 99.7))
    mix /= np.abs(mix).max()
    f = int(0.35 * SR)
    mix[-f:] *= np.linspace(1, 0, f)[:, None] ** 1.5
    wavfile.write(path, SR, (mix * 0.84 * 32767).astype(np.int16))
