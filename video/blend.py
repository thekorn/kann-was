# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "pillow==13.0.0"]
# ///
"""Averages each frame's samples into motion blur and encodes the film with ffmpeg:

    uv run blend.py music.wav film.mp4    # FILM and VERTICAL as for render.mjs
"""
import os, subprocess, sys
from multiprocessing import Pool
import numpy as np
from PIL import Image

V = bool(os.environ.get("VERTICAL"))  # the 9:16 film
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "out", (os.environ["FILM"] + "-vertical" * V) if os.environ.get("FILM") else "vertical" if V else "wide")
W, H = (1080, 1920) if V else (1920, 1080)
D = f"{OUT}/frames"


def frame(f):
    names = [f"{D}/{f * 8 + k:06d}.jpg" for k in range(8)]
    if os.stat(names[0]).st_ino == os.stat(names[7]).st_ino:
        return np.asarray(Image.open(names[0]).convert("RGB")).tobytes()
    smooth = [f"{OUT}/smooth/{f}-{k}.jpg" for k in range(32)]
    if os.path.exists(smooth[31]):
        names = smooth
    acc = np.zeros((H, W, 3), np.float32)
    for n in names:
        acc += np.asarray(Image.open(n).convert("RGB"), np.float32) ** 2  # gamma 2, so blur keeps its brightness
    return (np.sqrt(acc / len(names)) + 0.5).clip(0, 255).astype(np.uint8).tobytes()


if __name__ == "__main__":
    n = len(os.listdir(D)) // 8
    cmd = ["ffmpeg", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-r", "60", "-i", "-", "-i", sys.argv[1],
           "-vf", "scale=out_range=tv:out_color_matrix=bt709:flags=accurate_rnd+full_chroma_int,format=yuv420p", "-c:v", "libx264", "-preset", "medium", "-crf", "15", "-profile:v", "high",
           "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv", "-c:a", "aac", "-b:a", "256k", "-t", str(n / 60), "-movflags", "+faststart", sys.argv[2]]
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    with Pool(4) as pool:
        for b in pool.imap(frame, range(n), 4):
            p.stdin.write(b)
    p.stdin.close()
    sys.exit(p.wait())
