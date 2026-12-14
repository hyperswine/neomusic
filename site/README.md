# site/: the GitHub Pages site

`python3 site/build.py` builds `_site/` (needs `pandoc` on PATH or `--pandoc PATH`).
`.github/workflows/pages.yml` runs it and deploys on every push to main. On a PR that
touches the site it only builds.

- `index.html`: landing, install and quickstart, hand-written. Keep it in step with the README.
- `examples.html`: generated from the scores listed in `build.py` (`EXAMPLES`).
- `reference.html`: generated from `docs/REFERENCE.md`, with repository-relative links pointed at GitHub.
- `audio/`: short clips, all rendered by neomusic from the asset-free examples (about 620 KB in total):

```sh
for f in twinkle voices signals tempo forest; do
  neomusic render examples/neomusic/$f.neomusic -o site/audio/$f.mp3 --mp3-quality 6
done
```

Re-render them when a score or the renderer changes how they sound.
