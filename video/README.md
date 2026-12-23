# Teaser video

The 20-second "Coming soon" film, 60 fps with sound:

- `kann-was-coming-soon.mp4` is 1920 × 1080.
- `kann-was-coming-soon-vertical.mp4` is 1080 × 1920, for Reels, Shorts and TikTok. Its headlines stay clear of what those apps lay over a video.

`film.js` animates `index.html` on one timeline. `P(wide, vertical)` holds what differs between the two layouts. `music.py` synthesizes the soundtrack, so a change to the timing in one needs the same change in the other. The editor in the film is a simplified copy drawn in HTML, not a recording of the app.

To render both again you need Node, [uv](https://docs.astral.sh/uv/), ffmpeg and Chrome, which Amp orbs have. Elsewhere, set `CHROME` to the browser's path:

```sh
cd video
npm ci
./render.sh kann-was-coming-soon.mp4
VERTICAL=1 ./render.sh kann-was-coming-soon-vertical.mp4
```

To look at single moments, `node render.mjs stills 5.4 17.6` writes them to `out/wide/stills/`.
