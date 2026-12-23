# NeoMusic VS Code Extension & Language Server

Zero-dependency LSP 3.17 language server (`server/server.js`) and VS Code extension (`extension.js`) for `.neomusic` scores.

## Features

- **Semantic Highlighting** — distinguishes headers, `sound` definitions, `instrument` declarations, part tracks, user bindings, `#number` and music parameters, prelude functions, built-in synth presets, voice/mod keywords, quoted SFZ/WAV paths, numbers, rests, and comments.
- **Go to Definition** (`F12` / Cmd+Click) — jumps to `sound` definitions, `instrument` declarations (from part tracks and `choke` targets), user bindings, local parameters, quoted `.sfz`/`.wav` asset files on disk, and the score inside a `sung` voice folder.
- **Hover Documentation** — shows signatures, definitions, and leading doc comments for user symbols, full docs for all language keywords, built-in synth presets, and prelude functions, plus resolution status for quoted `.sfz`/`.wav` paths.
- **Symbol Outline** (`Cmd+Shift+O` / Outline view) — structured outline of Headers, Sounds, Instruments, Bindings, and Parts.
- **Error Squiggles** — instant static diagnostics (duplicates, unknown sounds/instruments/bindings/choke targets, reserved names, unbalanced delimiters, missing sample files) supplemented by background `neomusic check` diagnostics.

## Usage in VS Code

Run directly from this repository without installing any npm packages:

```sh
code --extensionDevelopmentPath=/path/to/neomusic/lsp /path/to/neomusic
```

Or symlink it into your VS Code extensions folder:

```sh
ln -s /path/to/neomusic/lsp ~/.vscode/extensions/neomusic-lsp
```

The included Motif Matrix file icon is a fallback for `.neomusic` scores. A file icon theme can provide its own icon instead.

## Standalone LSP Server (Neovim, Helix, Zed, Emacs)

`server/server.js` speaks standard LSP 3.17 JSON-RPC 2.0 over stdio:

```sh
node /path/to/neomusic/lsp/server/server.js --stdio
```

## Tests

```sh
node test/test_lsp.js
```
