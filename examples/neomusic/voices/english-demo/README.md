# English Demo Voice (`english-demo`)

Reference prompt matching SoulX-Singer's bundled English example (`example/audio/en_prompt.mp3` and `en_prompt.json`).

To populate `voice.wav` from a local SoulX-Singer install:

```sh
ffmpeg -y -i "${NEOMUSIC_SINGER_HOME:-$HOME/.local/share/soulx-singer}/SoulX-Singer/example/audio/en_prompt.mp3" \
  -ss 5.22 -t 5.06 -ar 24000 -ac 1 examples/neomusic/voices/english-demo/voice.wav
```

The bundled recording is 10.8 s long, but its score covers only the 5.06 s that
start at 5.22 s, so the command cuts out that passage. The singer hears
`voice.wav` from its start while it reads `voice.neomusic`; if their lengths
differ, `render` and `check --assets` stop and say so.

Then reference it from a score:

```neomusic
sound singer = sung "voices/english-demo"
```
