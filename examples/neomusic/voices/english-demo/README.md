# English Demo Voice (`english-demo`)

Reference prompt matching SoulX-Singer's bundled English example (`example/audio/en_prompt.mp3` and `en_prompt.json`).

To populate `voice.wav` from a local SoulX-Singer install:

```sh
ffmpeg -y -i "${NEOMUSIC_SINGER_HOME:-$HOME/.local/share/soulx-singer}/SoulX-Singer/example/audio/en_prompt.mp3" \
  -ar 24000 -ac 1 examples/neomusic/voices/english-demo/voice.wav
```

Then reference it from a score:

```neomusic
sound singer = sung "voices/english-demo"
```
