# Films

Both are 60 fps with sound, on one 96 BPM beat, with the same look and ending.

The 20-second "Coming soon" teaser, `index.html`, `film.js` and `music.py`:

- `kann-was-coming-soon.mp4` is 1920 × 1080.
- `kann-was-coming-soon-vertical.mp4` is 1080 × 1920, for Reels, Shorts and TikTok.

The 25-second boarding pass film, `boarding-pass.html`, `boarding-pass.js` and `boarding-pass.py`, imports a Figma file, changes it in the AI chat and commits it:

- `kann-was-boarding-pass.mp4` is 1920 × 1080.
- `kann-was-boarding-pass-vertical.mp4` is 1080 × 1920.

The headlines of the vertical films stay clear of what Reels, Shorts and TikTok lay over a video. `P(wide, vertical)` in a film's `.js` file holds what differs between its two layouts.

The `.js` file of a film animates its page on one timeline and the `.py` file synthesizes its soundtrack, so a change to the timing in one needs the same change in the other. `film.css`, `kit.js` and `kit.py` hold what the films share. The editor in the films is a simplified copy drawn in HTML, not a recording of the app.

`boarding-pass.svg` is `examples/Boarding Pass.fig` as kann-was imports and exports it, with one difference: the airline's logo, plane and flight number are replaced with neutral ones, because the film is advertising and the airline isn't part of it. The chat's two edits, the lines of the diff and their count come from making the same edits in the app, with mock replies instead of a live model.

To render them again you need Node, [uv](https://docs.astral.sh/uv/), ffmpeg and Chrome, which Amp orbs have. Elsewhere, set `CHROME` to the browser's path:

```sh
cd video
pnpm install
./render.sh kann-was-coming-soon.mp4
VERTICAL=1 ./render.sh kann-was-coming-soon-vertical.mp4
FILM=boarding-pass ./render.sh kann-was-boarding-pass.mp4
FILM=boarding-pass VERTICAL=1 ./render.sh kann-was-boarding-pass-vertical.mp4
```

To look at single moments, `node render.mjs stills 5.4 17.6` writes them to `out/wide/stills/`, and with `FILM=boarding-pass` to `out/boarding-pass/stills/`.
