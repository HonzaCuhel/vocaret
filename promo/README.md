# Vocaret companion promo

Editable HyperFrames source for the current **36-second, silent, 1920×1080** companion film. See [BRIEF.md](BRIEF.md), [STORYBOARD.md](STORYBOARD.md), and [VERIFICATION.md](VERIFICATION.md).

```sh
npm run check
npm run render -- --quality high --fps 30 --workers 2 --output ../docs/assets/vocaret-companion-promo.mp4
```

If your default npm cache has permission errors, set `npm_config_cache` to a writable temporary directory. The project retains its tested HyperFrames pin.

The orbital sphere is original deterministic CSS 3D geometry animated by GSAP. The glass UI scenes are illustrative layouts with synthetic text, not recorded product interactions. Remember creates a local draft and requires Save; Codex/Claude are optional, explicit requests using a signed-in CLI account.

Assets: original Vocaret icon; Barlow Condensed font with bundled OFL; existing vendored GSAP. No stock media, private recordings, voiceover or music. Final web files live in `docs/assets/vocaret-companion-promo.mp4` and `docs/assets/vocaret-companion-poster.jpg`.

## Landing page and README demo

[landing-demo.html](compositions/landing-demo.html) is the editable 16-second HyperFrames
demo for the [website](../docs/index.html) and [project README](../README.md).
It uses synthetic text and illustrations of dictation and meeting transcription.

Install Node.js 22+ and FFmpeg, edit the composition, then run from this directory:

```sh
npm run render:landing
```

The command renders the MP4 and regenerates the poster at the stable paths used
by the website and README. Chapter links in `docs/index.html` match the scene
start times at 0 and 8 seconds.
