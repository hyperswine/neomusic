#!/usr/bin/env python3
"""Build the neomusic GitHub Pages site into _site/.

    python3 site/build.py [--pandoc PANDOC] [--out DIR]

Plain HTML from three sources, so the site can't drift from the repository:
  - site/index.html, hand-written (landing, install, quickstart);
  - examples.html, generated from the scores in examples/neomusic/, embedding
    each score's text next to a clip that neomusic rendered (site/audio/);
  - reference.html, docs/REFERENCE.md converted by pandoc.

A static generator (Docusaurus, as hyperswine.github.io uses, or Jekyll) would
add a Node or Ruby toolchain for three pages; pandoc plus this script is the
smallest thing that renders REFERENCE.md's tables faithfully.
"""
import argparse
import html
import posixpath
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SITE = ROOT / "site"
REPO = "https://github.com/hyperswine/neomusic"
BLOB = REPO + "/blob/main/"

# Scores that need no sample libraries, each with a clip in site/audio/
# rendered by neomusic itself (see site/README.md for the command).
EXAMPLES = [
    ("twinkle", "Twinkle", "Two hands of piano; the left hand reuses the right hand's shape."),
    ("voices", "Phrases", "A phrase is a function of notes: `phrase x = x [x + 7]` doubles a line a fifth up."),
    ("signals", "Signals", "Tremolo and pitch movement within a note: pitch adds, level multiplies."),
    ("tempo", "Tempo", "A conductor line slows down, swings and holds; the notes stay as written."),
    ("forest", "Forest Path", "A 24-second game theme: two sounds defined in the score, a hall, a little drive."),
]

# Longer pieces rendered with the recorded libraries; too big to copy into
# the site, so they link to the MP3s in the repository.
LISTEN = [
    ("last-train-blue-hour", "Last Train, Blue Hour"),
    ("emberfall", "Emberfall"),
    ("canopy-lights", "Canopy Lights"),
    ("terra-front-line", "Terra: Front Line"),
]


def page(title, body, active, extra_class=""):
    nav = []
    for href, label in [("index.html", "Home"), ("index.html#install", "Install"),
                        ("index.html#quickstart", "Quickstart"), ("examples.html", "Examples"),
                        ("reference.html", "Reference")]:
        cls = ' class="active"' if label == active else ""
        nav.append(f'<a href="{href}"{cls}>{label}</a>')
    nav.append(f'<a href="{REPO}">GitHub</a>')
    full = "neomusic" if title == "neomusic" else f"{title} · neomusic"
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(full)}</title>
<meta name="description" content="neomusic: algebraic music notation that renders to audio, MIDI and sheets.">
<link rel="stylesheet" href="style.css">
</head>
<body class="{extra_class}">
<header class="top"><div class="wrap">
<a class="brand" href="index.html">neomusic</a>
<nav>{' '.join(nav)}</nav>
</div></header>
<main class="wrap">
{body}
</main>
<footer><div class="wrap">
neomusic is MIT-licensed · by <a href="https://hyperswine.github.io/">Jasen Qin</a> ·
<a href="{BLOB}CHANGELOG.md">changelog</a> · <a href="{REPO}/issues">issues</a>
</div></footer>
</body>
</html>
"""


def rewrite_links(markdown):
    """Point REFERENCE.md's repository-relative links at GitHub, since the
    site only carries the reference, not the dated docs or the sources."""
    def fix(m):
        target = m.group(2)
        if re.match(r"[a-z]+:|#", target):
            return m.group(0)
        path, _, anchor = target.partition("#")
        url = BLOB + posixpath.normpath(posixpath.join("docs", path))
        return f"{m.group(1)}({url}{'#' + anchor if anchor else ''})"
    return re.sub(r"(\]\s*)\(([^)\s]+)\)", fix, markdown)


def reference(pandoc):
    src = rewrite_links((ROOT / "docs" / "REFERENCE.md").read_text())
    template = SITE / "reference.pandoc.html"
    out = subprocess.run(
        [pandoc, "-f", "gfm", "-t", "html5", "--toc", "--toc-depth=2",
         "--standalone", "--template", str(template), "--metadata", "title=Reference"],
        input=src, capture_output=True, text=True, check=True).stdout
    return page("Reference", out, "Reference", "reference")


def examples():
    parts = ['<h1>Examples</h1>',
             '<p class="lede">Each score below is in the repository under '
             f'<a href="{REPO}/tree/main/examples/neomusic">examples/neomusic</a> and needs no sample '
             'libraries. The clips were rendered from these exact files with '
             '<code>neomusic render</code>.</p>']
    for name, title, blurb in EXAMPLES:
        score = (ROOT / "examples" / "neomusic" / f"{name}.neomusic").read_text()
        clip = SITE / "audio" / f"{name}.mp3"
        if not clip.exists():
            sys.exit(f"missing clip {clip}; see site/README.md")
        lines = score.count("\n")
        pre = f'<pre><code>{html.escape(score)}</code></pre>'
        if lines > 30:
            pre = f'<details><summary>Score ({lines} lines)</summary>{pre}</details>'
        parts.append(f"""<section class="example" id="{name}">
<h2>{html.escape(title)}</h2>
<p>{re.sub(r"`([^`]+)`", r"<code>\1</code>", html.escape(blurb))}</p>
<audio controls preload="none" src="audio/{name}.mp3"></audio>
<p class="file"><a href="{BLOB}examples/neomusic/{name}.neomusic">{name}.neomusic</a></p>
{pre}
</section>""")
    parts.append('<h2 id="listen">Longer pieces</h2>')
    parts.append('<p>Compositions that use the recorded instruments '
                 '(<code>neomusic samples fetch</code>), rendered by neomusic:</p><ul class="listen">')
    for name, title in LISTEN:
        parts.append(f'<li><a href="{BLOB}examples/neomusic/audio/{name}.mp3">{html.escape(title)}</a> '
                     f'· <a href="{BLOB}examples/neomusic/{name}.neomusic">score</a></li>')
    parts.append("</ul>")
    return page("Examples", "\n".join(parts), "Examples")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pandoc", default="pandoc")
    ap.add_argument("--out", default=str(ROOT / "_site"))
    args = ap.parse_args()
    out = Path(args.out)
    if out.exists():
        shutil.rmtree(out)
    (out / "audio").mkdir(parents=True)
    shutil.copy(SITE / "style.css", out / "style.css")
    for clip in (SITE / "audio").glob("*.mp3"):
        shutil.copy(clip, out / "audio" / clip.name)
    body = (SITE / "index.html").read_text()
    (out / "index.html").write_text(page("neomusic", body, "Home", "home"))
    (out / "examples.html").write_text(examples())
    (out / "reference.html").write_text(reference(args.pandoc))
    (out / ".nojekyll").write_text("")
    print(f"built {out}: " + ", ".join(sorted(p.name for p in out.iterdir())))


if __name__ == "__main__":
    main()
