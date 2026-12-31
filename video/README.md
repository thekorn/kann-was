# Films

All are 60 fps with sound, on one 96 BPM beat, with the same look. They end on the logo over "Coming soon", and the Rex film on the logo over www.kann-was.design.

The 20-second "Coming soon" teaser, `index.html`, `film.js` and `music.py`:

- `kann-was-coming-soon.mp4` is 1920 × 1080.
- `kann-was-coming-soon-vertical.mp4` is 1080 × 1920, for Reels, Shorts and TikTok.

The 25-second boarding pass film, `boarding-pass.html`, `boarding-pass.js` and `boarding-pass.py`, imports a Figma file, changes it in the AI chat and commits it:

- `kann-was-boarding-pass.mp4` is 1920 × 1080.
- `kann-was-boarding-pass-vertical.mp4` is 1080 × 1920.

The 42-second Rex film, `rex.html`, `rex.js` and `rex.py`, shows the boarding pass with `kann-was-cli terminal` in [Rex](https://superlogical.com/rex): in a split on any side, drawn again after an edit, as a single frame, changed by an agent, and opened from the file browser as a block that is back after Rex restarts:

- `kann-was-rex.mp4` is 1920 × 1080.
- `kann-was-rex-vertical.mp4` is 1080 × 1920. Rex's window is tall there, so the design opens under the prompt, with `--split down`.

The headlines of the vertical films stay clear of what Reels, Shorts and TikTok lay over a video. `P(wide, vertical)` in a film's `.js` file holds what differs between its two layouts.

The `.js` file of a film animates its page on one timeline and the `.py` file synthesizes its soundtrack, so a change to the timing in one needs the same change in the other. `film.css`, `kit.js` and `kit.py` hold what the films share, and `pass.js` the boarding pass and the edits made to it. The editor and Rex's window in the films are simplified copies drawn in HTML, not recordings of the apps.

`boarding-pass.svg` is `examples/Boarding Pass.fig` as kann-was imports and exports it, with one difference: the airline's logo, plane and flight number are replaced with neutral ones, because the film is advertising and the airline isn't part of it. The chat's two edits, the lines of the diff and their count come from making the same edits in the app, with mock replies instead of a live model.

Everything `kann-was-cli terminal` does in the Rex film was run first in Rex 1.0.2 for Mac with Rex Server 1.1.0-preview.4, on that design: the panes and their sizes, the lines under the page, the file browser, the command palette and the restart match what it showed. The splits, the frame, Open Design and the restart were run again in a window of 620 × 1000 for the vertical film, with `direction = "vertical"` in the [Open Design action](../docs/terminal.md#from-rexs-file-browser). The agent's chat is made up; its edits were made there through `kann-was-mcp`, without a live model.

To render them again you need Node, [uv](https://docs.astral.sh/uv/), ffmpeg and Chrome, which Amp orbs have. Elsewhere, set `CHROME` to the browser's path:

```sh
cd video
pnpm install
./render.sh kann-was-coming-soon.mp4
VERTICAL=1 ./render.sh kann-was-coming-soon-vertical.mp4
FILM=boarding-pass ./render.sh kann-was-boarding-pass.mp4
FILM=boarding-pass VERTICAL=1 ./render.sh kann-was-boarding-pass-vertical.mp4
FILM=rex ./render.sh kann-was-rex.mp4
FILM=rex VERTICAL=1 ./render.sh kann-was-rex-vertical.mp4
```

To look at single moments, `node render.mjs stills 5.4 17.6` writes them to `out/wide/stills/`, and with `FILM=boarding-pass` or `FILM=rex` to `out/boarding-pass/stills/` or `out/rex/stills/`.
