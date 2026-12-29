'use strict';

const fs = require('fs');
const path = require('path');
const { pathToFileURL } = require('url');

// Standard LSP Semantic Token legend
const TOKEN_TYPES = [
  'keyword',      // 0: headers, expression keywords, voice/mod keywords
  'class',        // 1: sound definitions & references
  'variable',     // 2: instrument declarations, part tracks, local music params
  'function',     // 3: user bindings & prelude functions
  'parameter',    // 4: #number and music parameters
  'string',       // 5: quoted .sfz / .wav paths
  'number',       // 6: numeric literals & step pitches
  'operator',     // 7: ->, &, *, +, :, =
  'comment',      // 8: -- line comments
  'property',     // 9: instrument/reverb/master/sound attributes
  'enumMember',   // 10: built-in presets, rest `_`, wave names
];

const TOKEN_MODIFIERS = [
  'declaration',    // 0 (bit 1)
  'defaultLibrary', // 1 (bit 2)
  'readonly',       // 2 (bit 4)
];

const TYPE_IDX = Object.fromEntries(TOKEN_TYPES.map((t, i) => [t, i]));
const MOD_DECL = 1 << 0;
const MOD_STDLIB = 1 << 1;

// LSP SymbolKind constants
const SymbolKind = {
  Module: 2,
  Namespace: 3,
  Class: 5,
  Property: 7,
  Function: 12,
  Variable: 13,
  Constant: 14,
  Event: 24,
};

// LSP DiagnosticSeverity
const DiagnosticSeverity = {
  Error: 1,
  Warning: 2,
  Information: 3,
  Hint: 4,
};

const HEADERS = new Set(['tempo', 'tuning', 'meter', 'key', 'sound', 'instrument', 'reverb', 'master']);

const RESERVED = new Set([
  'tempo', 'tuning', 'meter', 'key', 'instrument', 'sound', 'reverb', 'master',
  'stretch', 'rev', 'inv', 'gate', 'pedal', 'speed', 'cycle', 'pitch', 'level',
  'strength', 'dynamics', 'across', 'glide', 'sine', 'square', 'noise', 'start', 'lag',
]);

const RESERVED_PARAMS = new Set([...RESERVED, 'cents']);

const EXPR_KEYWORDS = new Set([
  'stretch', 'rev', 'inv', 'gate', 'pedal', 'speed', 'cycle', 'pitch', 'level',
  'strength', 'dynamics', 'across', 'glide', 'lag', 'sine', 'square', 'noise', 'start', 'cents',
]);

const VOICE_WORDS = new Set([
  'tone', 'noise', 'plucked', 'sampled', 'releases', 'sung', 'gain', 'bend',
  'lowpass', 'highpass', 'bandpass', 'drive', 'unison', 'pan', 'bus',
]);

const MOD_WORDS = new Set([
  'velocity', 'key', 'adsr', 'linear', 'approach', 'then', 'release', 'lfo', 'hz', 'filter',
]);

const WAVE_WORDS = new Set(['sine', 'saw', 'square', 'triangle', 'noise']);

const CLASSIC_SOUND_PARTS = new Set([
  'from', 'osc', 'amp', 'pitch', 'cutoff', 'resonance', 'highpass', 'width', 'up', 'gain', 'unison', 'detune',
]);

const INSTRUMENT_ATTRS = new Set(['staff', 'pitch', 'gain', 'pan', 'send', 'choke', 'mono']);
const REVERB_ATTRS = new Set(['space', 'hall', 'none', 'room', 'damping', 'width', 'wet', 'predelay']);
const MASTER_ATTRS = new Set(['drive', 'peak', 'tail', 'rate', 'bits', 'normalize']);
const VALID_KEYS = new Set(['C', 'G', 'D', 'A', 'E', 'B', 'F#', 'C#', 'F', 'Bb', 'Eb', 'Ab', 'Db', 'Gb', 'Cb']);

const PRESETS = {
  basic: 'Built-in basic subtractive synth patch (single saw oscillator, gentle ADSR).',
  piano: 'Built-in synthesized piano patch.',
  sine: 'Built-in pure sine wave synth patch (`amp = velocity * adsr 0.005 0 1 0.015`).',
  saw: 'Built-in sawtooth wave synth patch.',
  square: 'Built-in square wave synth patch.',
  pluck: 'Built-in plucked synth patch.',
  supersaw: 'Built-in detuned unison supersaw pad/lead patch.',
  reeseBass: 'Built-in detuned Reese bass synth patch.',
  subBass: 'Built-in sub-octave sine bass synth patch.',
  kick: 'Built-in synthesized kick drum patch.',
  snare: 'Built-in synthesized snare drum patch.',
  hat: 'Built-in synthesized hi-hat patch.',
  noiseSweep: 'Built-in filtered noise sweep patch.',
};

const PRELUDE = {
  vel: { params: ['#v', 'x'], def: 'strength v [x]', doc: 'Set attack strength (velocity) to `v` (0..1).' },
  swell: { params: ['#s', 'x'], def: 'level s [x]', doc: 'Apply a loudness expression shape per note, e.g. `swell 1/4 -> 1`.' },
  cresc: { params: ['#a', '#b', 'x'], def: 'dynamics across a -> b [x]', doc: 'Crescendo across the entire group from `a` to `b` (scales velocity and level).' },
  dim: { params: ['#a', '#b', 'x'], def: 'dynamics across a -> b [x]', doc: 'Diminuendo across the entire group from `a` to `b` (scales velocity and level).' },
  bend: { params: ['#s', 'x'], def: 'pitch s [x]', doc: 'Add pitch bend signal `s` (in steps), e.g. `bend 0 -> 1`.' },
  vibrato: { params: ['#d', 'x'], def: 'pitch (d * sine 3) [x]', doc: 'Add pitch vibrato of depth `d` steps at 3 cycles per beat.' },
  cents: { params: ['#c', 'x'], def: 'pitch (cents c) [x]', doc: 'Fine pitch offset by `c` cents in any tuning.' },
  hold: { params: ['#k', 'x'], def: 'speed 1/k [x]', doc: 'Fermata: hold `x` for `k` times its written duration.' },
  rit: { params: ['#r', 'x'], def: 'speed 1 -> r [x]', doc: 'Ritardando: ramp tempo smoothly from `1` to `r`.' },
  accel: { params: ['#r', 'x'], def: 'speed 1 -> r [x]', doc: 'Accelerando: ramp tempo smoothly from `1` to `r`.' },
  swing: { params: ['#s', 'x'], def: 'speed cycle {1/2:(1/(2*s)) 1/2:(1/(2*(1 - s)))} [x]', doc: 'Swing eighth notes with long-note share `s` (e.g. `swing 0.6` or `swing 2/3`).' },
  swingPer: { params: ['#p', '#s', 'x'], def: 'speed cycle {(p/2):(1/(2*s)) (p/2):(1/(2*(1 - s)))} [x]', doc: 'Swing over period `p` beats with long share `s`.' },
  staccato: { params: ['x'], def: 'gate 1/2 [x]', doc: 'Shorten each note gate to half its written length.' },
  legato: { params: ['x'], def: 'gate 3/2 [x]', doc: 'Extend each note gate to 1.5x so notes overlap into the next.' },
  up: { params: ['#n', 'x'], def: '[x + n]', doc: 'Transpose `x` up by `n` tuning steps (negative transposes down).' },
  octave: { params: ['x'], def: 'up 12 [x]', doc: 'Transpose up one octave (12 steps in 12-EDO).' },
  vary: { params: ['#seed', '#a', 'x'], def: 'strength across (1 - a * (1 - start (noise seed 3)) / 2) [x]', doc: 'Repeatable per-note velocity humanization up to `a` softer.' },
  loose: { params: ['#seed', '#b', 'x'], def: 'lag across (b * (1 + noise (seed + 7919) 3) / 2) [x]', doc: 'Repeatable per-note timing micro-lag up to `b` beats late.' },
  drift: { params: ['#seed', '#c', 'x'], def: 'pitch across (cents (c * noise (seed + 15838) 1/2)) [x]', doc: 'Repeatable intonation drift within `c` cents.' },
  humanize: { params: ['#seed', 'x'], def: 'loose seed 1/48 [vary seed 0.15 [x]]', doc: 'Gentle repeatable timing and velocity humanization keyed by `seed`.' },
  twice: { params: ['x'], def: '[x]*2', doc: 'Repeat `x` twice.' },
  echo: { params: ['#n', '#v', 'x'], def: '[x vel v [x]]*n', doc: 'Play `x` followed by a quieter copy at velocity `v`, repeated `n` times.' },
};

const KEYWORD_DOCS = {
  tempo: '**`tempo <bpm>`**\n\nSets the base tempo in beats per minute (e.g. `tempo 120`).',
  tuning: '**`tuning <edo> at <pitch>`** or **`tuning <baseHz> hz <ratio>`**\n\nDefines the pitch grid, e.g. `tuning 12 at C4` (12-EDO anchored at C4 = 261.63 Hz).',
  meter: '**`meter <beats>`**\n\nSets the number of beats per bar for sheet views and `--bars` / `--sections` analysis.',
  key: '**`key <majorKey>`**\n\nKey signature hint for staff/LilyPond notation (`C`, `G`, `D`, `F`, `Bb`, etc.).',
  sound: '**`sound <name> = <voice>`** or **`sound <name> [from <base>] <parts...>`**\n\nDefines a voice signal graph or classic synthesizer patch.',
  instrument: '**`instrument <name> = <sound> [gain g] [pan p] [send s] [pitch ...] [staff treble|bass] [choke a,b] [mono strings]`**\n\nDeclares an ensemble instrument bound to a `sound` or preset.',
  reverb: '**`reverb space "<ir.wav>" [wet w] [predelay s]`** or **`reverb [hall|none] [room r] [damping d] [width w] [wet x] [predelay s]`**\n\nConfigures the shared room convolution or algorithmic reverb.',
  master: '**`master [drive d] [peak p] [tail s] [rate hz] [bits 16|24] [normalize on|off]`**\n\nConfigures mastering normalization, optional soft-clip `drive`, tail length, and PCM format.',
  conductor: '**`conductor: <tempo-expr>`**\n\nReserved silence-only track that owns shared tempo changes (`speed`, `rit`, `accel`, `hold`, `swing`) for the ensemble.',
  speak: '**`speak <beats> "words"`**\n\nPlace natural speech inside a timed span.',
  syllabify: '**`syllabify "words" <music>`**\n\nAssign notes using the pinned English pronunciation dictionary.',
  per: '**`per <beats> <function> <music>`**\n\nApply a function separately to each group of written beats.',
  fill: '**`fill <beats> <music>`**\n\nPads a short group with silence. A longer group is an error.',
  stretch: '**`stretch <factor> <music>`**\n\nScales durations by `<factor>`. Shorthand: `<music>:<factor>`.',
  rev: '**`rev <music>`**\n\nReverses the sequence of events in `<music>`.',
  inv: '**`inv <music>`**\n\nInverts pitches around step `0`.',
  gate: '**`gate <ratio> <music>`**\n\nScales note gate duration relative to written beat length.',
  pedal: '**`pedal <music>`**\n\nHolds all notes in `<music>` until the end of the pedaled span.',
  speed: '**`speed <shape> <music>`**\n\nApplies a tempo shape: constant `r`, linear ramp `a -> b`, or `cycle {len:shape ...}`.',
  cycle: '**`cycle {len:shape ...}`**\n\nRepeating periodic tempo shape used inside `speed` (e.g. for swing).',
  pitch: '**`pitch [across] <signal> <music>`**\n\nAdds a pitch signal (in steps, or `cents c`) per note or across a group. In `instrument`, sets `pitched`, `unpitched`, or MIDI percussion key.',
  level: '**`level [across] <signal> <music>`**\n\nScales continuous loudness expression per note or across a group.',
  strength: '**`strength [across] <signal> <music>`**\n\nScales note attack velocity (`0..1`) per note or across a group.',
  dynamics: '**`dynamics across <signal> <music>`**\n\nScales both velocity (`strength`) and continuous expression (`level`) across a group.',
  across: '**`across`**\n\nModifier for `pitch`, `level`, `strength`, `dynamics`, and `lag` that evaluates the signal continuously across the entire group.',
  glide: '**`glide <fraction> <music>`**\n\nPortamento: glides pitch between consecutive notes over `<fraction>` (`0..1`) of each note.',
  lag: '**`lag [across] <beats> <music>`**\n\nShifts note onset timing by `<beats>` (positive = late, negative = early).',
  sampled: '**`sampled "<path.sfz>"`**\n\nVoice source that plays attack/sustain regions from an SFZ sample map.',
  releases: '**`releases "<path.sfz>"`**\n\nVoice source that plays `trigger=release` regions from an SFZ sample map at note-off (e.g. piano dampers).',
  sung: '**`sung "<folder>"`**\n\nVoice source that sings the quoted words in front of its notes (`"ooh_ ahh" [7 9 12]`), in the voice of the folder\'s `voice.wav` and `voice.neomusic`. Audio needs SoulX-Singer; `check` and the exports do not.',
  bus: '**`bus <voice>`**\n\nSums all simultaneous notes of this voice before applying outer shapers (e.g. shared guitar amp `drive`).',
  drive: '**`drive <amount> <voice>`**\n\nAntialiased waveshaper saturation/overdrive. Usually placed outside `bus`.',
  choke: '**`choke <inst1[,inst2,...]>`**\n\nInstrument attribute: when this instrument plays a note, any ringing notes of the named instrument(s) end immediately (e.g. closed hi-hat choking open hi-hat).',
  mono: '**`mono strings`**\n\nInstrument attribute: a new note ends any ringing note of this same instrument on the same SFZ `group` (e.g. guitar strings).',
  adsr: '**`adsr <attack> <decay> <sustain> <release>`**\n\nADSR envelope in seconds (sustain is level `0..1`).',
  lowpass: '**`lowpass <cutoffMod> <resonance> <voice>`**\n\nResonant low-pass filter shaper.',
  highpass: '**`highpass <cutoffMod> <voice>`**\n\nHigh-pass filter shaper.',
  bandpass: '**`bandpass <cutoffMod> <width> <voice>`**\n\nBand-pass formant filter shaper.',
  unison: '**`unison <voices> <detuneCents> <stereoWidth> <voice>`**\n\nDetuned stereo unison voice shaper.',
  tone: '**`tone <sine|saw|square|triangle|noise>`**\n\nPrimitive oscillator voice source.',
  plucked: '**`plucked <damping> <brightness>`**\n\nKarplus-Strong plucked string voice source.',
  gain: '**`gain <mod> <voice>`** (voice) / **`gain <num>`** (instrument)\n\nScales amplitude by a modulation signal or scalar.',
  pan: '**`pan <mod> <voice>`** (voice) / **`pan <num>`** (instrument)\n\nStereo panning from `-1` (left) to `+1` (right).',
  send: '**`send <num>`**\n\nInstrument reverb send level (`0..1`).',
  hz: '**`hz <freq>`**\n\nConverts a frequency in Hertz to filter cutoff modulation units.',
  filter: '**`filter <baseHz> <keyTrack> <envMod> <envOctaves> <velOctaves>`**\n\nClassic velocity- and key-tracked filter cutoff modulation.',
  lfo: '**`lfo <wave> <rateHz>`**\n\nLow-frequency oscillator modulation signal in Hertz.',
  linear: '**`linear <start> <end> <seconds>`**\n\nLinear ramp modulation signal over `<seconds>`.',
  approach: '**`approach <start> <target> <timeConst>`**\n\nExponential approach modulation signal.',
  velocity: '**`velocity`**\n\nNote velocity modulation signal (`0..1`) inside a `sound` definition.',
};

/**
 * Tokenize a single physical line (preserving exact line/col offsets).
 */
function tokenizeLine(lineText, lineIndex) {
  const tokens = [];
  let i = 0;
  const n = lineText.length;

  while (i < n) {
    const ch = lineText[i];

    // Whitespace
    if (ch === ' ' || ch === '\t' || ch === '\r') {
      i++;
      continue;
    }

    // Comment `-- ...`
    if (ch === '-' && i + 1 < n && lineText[i + 1] === '-') {
      tokens.push({ kind: 'comment', text: lineText.slice(i), line: lineIndex, start: i, end: n });
      break;
    }

    // Quoted string `"..."`
    if (ch === '"') {
      const start = i;
      i++;
      while (i < n && lineText[i] !== '"') i++;
      const closed = i < n && lineText[i] === '"';
      if (closed) i++;
      tokens.push({
        kind: 'string',
        text: lineText.slice(start, i),
        value: closed ? lineText.slice(start + 1, i - 1) : lineText.slice(start + 1),
        unclosed: !closed,
        line: lineIndex,
        start,
        end: i,
      });
      continue;
    }

    // Arrow `->`
    if (ch === '-' && i + 1 < n && lineText[i + 1] === '>') {
      tokens.push({ kind: 'op', text: '->', line: lineIndex, start: i, end: i + 2 });
      i += 2;
      continue;
    }

    // Number param `#ident`
    if (ch === '#' && i + 1 < n && /[A-Za-z]/.test(lineText[i + 1])) {
      const start = i;
      i += 2;
      while (i < n && /[A-Za-z0-9_-]/.test(lineText[i])) i++;
      tokens.push({
        kind: 'numParam',
        text: lineText.slice(start, i),
        name: lineText.slice(start + 1, i),
        line: lineIndex,
        start,
        end: i,
      });
      continue;
    }

    // Negative number or positive number
    if (
      /[0-9]/.test(ch) ||
      (ch === '-' && i + 1 < n && /[0-9]/.test(lineText[i + 1]))
    ) {
      const start = i;
      if (ch === '-') i++;
      while (i < n && /[0-9]/.test(lineText[i])) i++;
      if (i < n && lineText[i] === '.' && i + 1 < n && /[0-9]/.test(lineText[i + 1])) {
        i++;
        while (i < n && /[0-9]/.test(lineText[i])) i++;
      }
      if (i < n && (lineText[i] === 'e' || lineText[i] === 'E')) {
        let j = i + 1;
        if (j < n && (lineText[j] === '+' || lineText[j] === '-')) j++;
        if (j < n && /[0-9]/.test(lineText[j])) {
          i = j;
          while (i < n && /[0-9]/.test(lineText[i])) i++;
        }
      }
      tokens.push({ kind: 'number', text: lineText.slice(start, i), line: lineIndex, start, end: i });
      continue;
    }

    // Rest `_`
    if (ch === '_') {
      tokens.push({ kind: 'rest', text: '_', line: lineIndex, start: i, end: i + 1 });
      i++;
      continue;
    }

    // Identifier `[A-Za-z][A-Za-z0-9_-]*` (note: stop before `--` comment)
    if (/[A-Za-z]/.test(ch)) {
      const start = i;
      i++;
      while (i < n && /[A-Za-z0-9_-]/.test(lineText[i])) {
        if (lineText[i] === '-' && i + 1 < n && lineText[i + 1] === '-') break;
        i++;
      }
      // Allow sharp/flat key suffixes like F#, Bb, C# when followed by separator
      if (i < n && lineText[i] === '#' && /^[A-G]$/.test(lineText.slice(start, i))) {
        i++;
        while (i < n && /[0-9]/.test(lineText[i])) i++;
      }
      tokens.push({ kind: 'ident', text: lineText.slice(start, i), line: lineIndex, start, end: i });
      continue;
    }

    // Delimiters and operators
    if ('[](){}'.includes(ch)) {
      tokens.push({ kind: 'delim', text: ch, line: lineIndex, start: i, end: i + 1 });
      i++;
      continue;
    }

    if ('=:&*+/-,'.includes(ch)) {
      tokens.push({ kind: 'op', text: ch, line: lineIndex, start: i, end: i + 1 });
      i++;
      continue;
    }

    // Fallback single char
    tokens.push({ kind: 'other', text: ch, line: lineIndex, start: i, end: i + 1 });
    i++;
  }

  return tokens;
}

/**
 * Group physical lines into logical NeoMusic statements (indented lines continue the previous statement).
 */
function parseStatements(text) {
  const rawLines = text.split(/\r?\n/);
  const allLineTokens = rawLines.map((line, idx) => tokenizeLine(line, idx));
  const statements = [];
  let sectionIndent = null;

  for (let i = 0; i < rawLines.length; i++) {
    const raw = rawLines[i];
    const lineTokens = allLineTokens[i];
    const codeTokens = lineTokens.filter((t) => t.kind !== 'comment');
    if (codeTokens.length === 0) continue;

    const startsIndented = /^[ \t]/.test(raw);
    if (!startsIndented) {
      sectionIndent = codeTokens[0].text === 'section' && codeTokens.length === 2 && codeTokens[1].kind === 'ident' ? -1 : null;
    } else if (sectionIndent === -1) {
      sectionIndent = codeTokens[0].start;
    }
    if (startsIndented && statements.length > 0 && codeTokens[0].start !== sectionIndent) {
      const prev = statements[statements.length - 1];
      prev.tokens.push(...codeTokens);
      prev.endLine = i;
      prev.endCol = raw.length;
    } else {
      // Collect contiguous comment lines immediately preceding this statement
      const docLines = [];
      for (let j = i - 1; j >= 0; j--) {
        const trimmed = rawLines[j].trim();
        if (trimmed.startsWith('--')) {
          docLines.unshift(trimmed.replace(/^--\s?/, ''));
        } else {
          break;
        }
      }
      statements.push({
        startLine: i,
        endLine: i,
        startCol: codeTokens[0].start,
        endCol: raw.length,
        tokens: [...codeTokens],
        doc: docLines.join('\n'),
      });
    }
  }

  return { rawLines, allLineTokens, statements };
}

function makeRange(line, start, end) {
  return {
    start: { line, character: start },
    end: { line, character: end },
  };
}

function stmtRange(stmt) {
  return {
    start: { line: stmt.startLine, character: stmt.startCol },
    end: { line: stmt.endLine, character: stmt.endCol },
  };
}

function resolveAssetPath(assetRel, docFilePath, sampleDirs) {
  const candidates = [];
  if (docFilePath) {
    candidates.push(path.resolve(path.dirname(docFilePath), assetRel));
  }
  for (const dir of sampleDirs) {
    if (dir) candidates.push(path.resolve(dir, assetRel));
  }
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  return null;
}

/**
 * The folder meant by `sung "path"`, as NeoMusic.VoiceFolder finds it: also in the
 * singer's folder, where `neomusic singer fetch` puts the demo voice, and a voice
 * with a recording wins over an earlier one without.
 */
function resolveVoicePath(voiceRel, docFilePath, sampleDirs, singerHome) {
  const bases = [docFilePath && path.dirname(docFilePath), ...sampleDirs, singerHome].filter(Boolean);
  const found = bases
    .map((dir) => path.resolve(dir, voiceRel))
    .filter((p) => fs.existsSync(p) && fs.statSync(p).isDirectory());
  const whole = (p) => ['voice.wav', 'voice.neomusic'].every((f) => fs.existsSync(path.join(p, f)));
  return found.find(whole) || found[0] || null;
}

/**
 * The file to open for a resolved asset. A sung voice is a folder, which an
 * editor can't show, so open the score inside it.
 */
function assetFile(resolved) {
  const score = path.join(resolved, 'voice.neomusic');
  return fs.existsSync(score) ? score : resolved;
}

/**
 * Full static analysis of a .neomusic document.
 */
function analyzeDocument(text, uri, options = {}) {
  const docFilePath = options.filePath || null;
  const sampleDirs = options.sampleDirs || [];
  const singerHome = options.singerHome || null;
  const { rawLines, allLineTokens, statements } = parseStatements(text);

  const diagnostics = [];
  const sounds = new Map();       // name -> { name, tok, stmt, mode, base, doc }
  const instruments = new Map();  // name -> { name, tok, stmt, soundRef, attrs, doc }
  const bindings = new Map();     // name -> { name, tok, stmt, params, eqIdx, doc }
  const parts = [];               // [{ name, tok, stmt }]
  const headers = [];             // [{ name, tok, stmt, detail }]
  const seenSingletonHeaders = new Map();

  // Check unclosed strings & unbalanced brackets per statement
  for (const lineTokens of allLineTokens) {
    for (const tok of lineTokens) {
      if (tok.kind === 'string' && tok.unclosed) {
        diagnostics.push({
          range: makeRange(tok.line, tok.start, tok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: 'Unclosed string literal.',
        });
      }
    }
  }

  for (const stmt of statements) {
    const stack = [];
    const match = { ']': '[', ')': '(', '}': '{' };
    for (const tok of stmt.tokens) {
      if (tok.kind !== 'delim') continue;
      if (tok.text === '[' || tok.text === '(' || tok.text === '{') {
        stack.push(tok);
      } else {
        if (stack.length === 0 || stack[stack.length - 1].text !== match[tok.text]) {
          diagnostics.push({
            range: makeRange(tok.line, tok.start, tok.end),
            severity: DiagnosticSeverity.Error,
            source: 'neomusic',
            message: `Unmatched '${tok.text}'.`,
          });
        } else {
          stack.pop();
        }
      }
    }
    for (const open of stack) {
      diagnostics.push({
        range: makeRange(open.line, open.start, open.end),
        severity: DiagnosticSeverity.Error,
        source: 'neomusic',
        message: `Unclosed '${open.text}'.`,
      });
    }
  }

  // Pass 1: classify statements & collect declarations
  const classified = [];
  const sectionNames = new Map(statements.filter(({tokens}) =>
    tokens.length === 2 && tokens[0].text === 'section' && tokens[1].kind === 'ident'
  ).map(({tokens}) => [tokens[1].text, tokens[1]]));

  for (const stmt of statements) {
    const toks = stmt.tokens;
    const first = toks[0];
    if (!first) continue;

    if (sectionNames.size && first.text === 'form' && toks[1]?.text === ':') {
      classified.push({kind: 'form', stmt});
      continue;
    }
    if (first.text === 'section' && toks.length === 2 && sectionNames.has(toks[1].text)) {
      classified.push({kind: 'section', stmt});
      continue;
    }
    if (sectionNames.size && first.text === 'wrap' && toks[2]?.text === ':') {
      classified.push({kind: 'wrapper', info: {name: toks[1].text, tok: toks[1]}, stmt});
      continue;
    }
    // Singleton headers: tempo, tuning, meter, key, reverb, master
    if (
      first.kind === 'ident' &&
      ['tempo', 'tuning', 'meter', 'key', 'reverb', 'master'].includes(first.text)
    ) {
      if (seenSingletonHeaders.has(first.text)) {
        diagnostics.push({
          range: makeRange(first.line, first.start, first.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Duplicate header: ${first.text}.`,
        });
      } else {
        seenSingletonHeaders.set(first.text, first);
      }

      const detail = toks.slice(1).map((t) => t.text).join(' ');
      if (first.text === 'key' && toks[1] && !VALID_KEYS.has(toks[1].text)) {
        diagnostics.push({
          range: makeRange(toks[1].line, toks[1].start, toks[1].end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Unsupported major key hint: ${toks[1].text}.`,
        });
      }
      if (first.text === 'tuning' && instruments.size > 0) {
        diagnostics.push({
          range: makeRange(first.line, first.start, first.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: 'Global tuning must precede instrument declarations.',
        });
      }

      headers.push({ name: first.text, tok: first, stmt, detail });
      classified.push({ kind: 'header', headerKind: first.text, stmt });
      continue;
    }

    // sound NAME = ... | sound NAME [from BASE] ...
    if (first.kind === 'ident' && first.text === 'sound') {
      const nameTok = toks[1];
      if (!nameTok || nameTok.kind !== 'ident') {
        diagnostics.push({
          range: makeRange(first.line, first.start, first.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: 'Expected sound name after `sound`.',
        });
        classified.push({ kind: 'unknown', stmt });
        continue;
      }
      if (VOICE_WORDS.has(nameTok.text)) {
        diagnostics.push({
          range: makeRange(nameTok.line, nameTok.start, nameTok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `A sound cannot be named '${nameTok.text}' (reserved voice word).`,
        });
      }
      if (sounds.has(nameTok.text)) {
        diagnostics.push({
          range: makeRange(nameTok.line, nameTok.start, nameTok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Duplicate sound: ${nameTok.text}.`,
        });
      }
      const isVoice = toks[2] && toks[2].kind === 'op' && toks[2].text === '=';
      let baseTok = null;
      if (!isVoice && toks[2] && toks[2].kind === 'ident' && toks[2].text === 'from' && toks[3]) {
        baseTok = toks[3];
      }
      const info = {
        name: nameTok.text,
        tok: nameTok,
        stmt,
        mode: isVoice ? 'voice' : 'classic',
        baseTok,
        doc: stmt.doc,
      };
      sounds.set(nameTok.text, info);
      classified.push({ kind: 'sound', info, stmt });
      continue;
    }

    // instrument NAME = SOUND [attrs...]
    if (first.kind === 'ident' && first.text === 'instrument') {
      const nameTok = toks[1];
      const eqTok = toks[2];
      const soundTok = toks[3];
      if (!nameTok || nameTok.kind !== 'ident' || !eqTok || eqTok.text !== '=' || !soundTok) {
        diagnostics.push({
          range: makeRange(first.line, first.start, first.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: 'Expected `instrument <name> = <sound> [attributes...]`.',
        });
        classified.push({ kind: 'unknown', stmt });
        continue;
      }
      if (nameTok.text === 'conductor') {
        diagnostics.push({
          range: makeRange(nameTok.line, nameTok.start, nameTok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: '`conductor` is reserved for the tempo track.',
        });
      }
      if (instruments.has(nameTok.text)) {
        diagnostics.push({
          range: makeRange(nameTok.line, nameTok.start, nameTok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Duplicate instrument: ${nameTok.text}.`,
        });
      }
      const info = {
        name: nameTok.text,
        tok: nameTok,
        stmt,
        soundTok,
        doc: stmt.doc,
      };
      instruments.set(nameTok.text, info);
      classified.push({ kind: 'instrument', info, stmt });
      continue;
    }

    // Binding: `name [params...] = expr`
    const eqIdx = toks.findIndex((t) => t.kind === 'op' && t.text === '=');
    if (eqIdx > 0) {
      const nameTok = toks[0];
      const params = [];
      const seenParams = new Set([nameTok.text]);
      if (RESERVED.has(nameTok.text)) {
        diagnostics.push({
          range: makeRange(nameTok.line, nameTok.start, nameTok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Reserved binding name: ${nameTok.text}.`,
        });
      }
      if (bindings.has(nameTok.text)) {
        diagnostics.push({
          range: makeRange(nameTok.line, nameTok.start, nameTok.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Duplicate binding: ${nameTok.text}.`,
        });
      }
      for (let p = 1; p < eqIdx; p++) {
        const pt = toks[p];
        if (pt.kind === 'numParam') {
          if (seenParams.has(pt.name) || RESERVED_PARAMS.has(pt.name)) {
            diagnostics.push({
              range: makeRange(pt.line, pt.start, pt.end),
              severity: DiagnosticSeverity.Error,
              source: 'neomusic',
              message: `Duplicate or reserved parameter: ${pt.text}.`,
            });
          }
          seenParams.add(pt.name);
          params.push({ name: pt.name, isNumber: true, tok: pt });
        } else if (pt.kind === 'ident') {
          if (seenParams.has(pt.text) || RESERVED_PARAMS.has(pt.text)) {
            diagnostics.push({
              range: makeRange(pt.line, pt.start, pt.end),
              severity: DiagnosticSeverity.Error,
              source: 'neomusic',
              message: `Duplicate or reserved parameter: ${pt.text}.`,
            });
          }
          seenParams.add(pt.text);
          params.push({ name: pt.text, isNumber: false, tok: pt });
        }
      }
      const info = { name: nameTok.text, tok: nameTok, stmt, params, eqIdx, doc: stmt.doc };
      bindings.set(nameTok.text, info);
      classified.push({ kind: 'binding', info, stmt });
      continue;
    }

    // Part track: `name: expr`
    if (first.kind === 'ident' && toks[1] && toks[1].kind === 'op' && toks[1].text === ':') {
      const info = { name: first.text, tok: first, stmt };
      parts.push(info);
      classified.push({ kind: 'part', info, stmt });
      continue;
    }

    classified.push({ kind: 'unknown', stmt });
  }

  // Pass 2: semantic tokens, references (for goto & hover), and cross-reference diagnostics
  const semTokens = [];   // { line, start, length, type, mods }
  const refEntries = [];  // { line, start, end, hover, defTarget }

  function pushSem(tok, typeName, mods = 0) {
    if (!tok) return;
    semTokens.push({
      line: tok.line,
      start: tok.start,
      length: tok.end - tok.start,
      type: TYPE_IDX[typeName],
      mods,
    });
  }

  function addRef(tok, hover, defTarget = null) {
    if (!tok) return;
    refEntries.push({
      line: tok.line,
      start: tok.start,
      end: tok.end,
      hover,
      defTarget,
    });
  }

  function formatSoundHover(info) {
    const snippet = rawLines.slice(info.stmt.startLine, info.stmt.endLine + 1).join('\n');
    const docPart = info.doc ? `\n\n${info.doc}` : '';
    return `**sound \`${info.name}\`** (${info.mode})\n\n\`\`\`neomusic\n${snippet}\n\`\`\`${docPart}`;
  }

  function formatInstrumentHover(info) {
    const snippet = rawLines.slice(info.stmt.startLine, info.stmt.endLine + 1).join('\n');
    const docPart = info.doc ? `\n\n${info.doc}` : '';
    return `**instrument \`${info.name}\`**\n\n\`\`\`neomusic\n${snippet}\n\`\`\`${docPart}`;
  }

  function formatBindingHover(info) {
    const sig = [info.name, ...info.params.map((p) => (p.isNumber ? `#${p.name}` : p.name))].join(' ');
    const snippet = rawLines.slice(info.stmt.startLine, info.stmt.endLine + 1).join('\n');
    const docPart = info.doc ? `\n\n${info.doc}` : '';
    return `**binding \`${sig}\`**\n\n\`\`\`neomusic\n${snippet}\n\`\`\`${docPart}`;
  }

  function formatPreludeHover(name) {
    const p = PRELUDE[name];
    const sig = [name, ...p.params].join(' ');
    return `**prelude \`${sig}\`**\n\n\`\`\`neomusic\n${sig} = ${p.def}\n\`\`\`\n\n${p.doc}`;
  }

  function handleQuotedAsset(tok, isVoice = false) {
    pushSem(tok, 'string', 0);
    if (tok.unclosed) return;
    const resolved = isVoice
      ? resolveVoicePath(tok.value, docFilePath, sampleDirs, singerHome)
      : resolveAssetPath(tok.value, docFilePath, sampleDirs);
    if (resolved) {
      addRef(
        tok,
        `**asset** \`${tok.value}\`\n\nResolved: \`${resolved}\``,
        { uri: pathToFileURL(assetFile(resolved)).toString(), range: makeRange(0, 0, 0) }
      );
    } else {
      addRef(tok, `**asset** \`${tok.value}\`\n\n*Not found relative to score${isVoice ? ', ' : ' or '}\`NEOMUSIC_SAMPLES\`${isVoice ? " or the singer's folder" : ''}.*`, null);
      if (docFilePath) {
        diagnostics.push({
          range: makeRange(tok.line, tok.start, tok.end),
          severity: DiagnosticSeverity.Warning,
          source: 'neomusic',
          message: `Asset not found: "${tok.value}" (checked relative to score${isVoice ? ', ' : ' and '}NEOMUSIC_SAMPLES${isVoice ? " and the singer's folder" : ''}).`,
        });
      }
    }
  }

  // Emit comment tokens from all physical lines
  for (const lineTokens of allLineTokens) {
    for (const tok of lineTokens) {
      if (tok.kind === 'comment') pushSem(tok, 'comment', 0);
    }
  }

  // Inspect each classified statement
  for (const item of classified) {
    const toks = item.stmt.tokens;

    if (item.kind === 'header') {
      pushSem(toks[0], 'keyword', 0);
      addRef(toks[0], KEYWORD_DOCS[toks[0].text] || `**\`${toks[0].text}\`**`);
      for (let i = 1; i < toks.length; i++) {
        const t = toks[i];
        if (t.kind === 'string') {
          handleQuotedAsset(t);
        } else if (t.kind === 'number') {
          pushSem(t, 'number', 0);
        } else if (t.kind === 'op') {
          pushSem(t, 'operator', 0);
        } else if (t.kind === 'ident') {
          if (
            (item.headerKind === 'reverb' && REVERB_ATTRS.has(t.text)) ||
            (item.headerKind === 'master' && MASTER_ATTRS.has(t.text)) ||
            (item.headerKind === 'tuning' && (t.text === 'at' || t.text === 'hz'))
          ) {
            pushSem(t, 'property', 0);
            if (KEYWORD_DOCS[t.text]) addRef(t, KEYWORD_DOCS[t.text]);
          } else {
            pushSem(t, 'enumMember', 0);
          }
        }
      }
      continue;
    }

    if (item.kind === 'sound') {
      const info = item.info;
      pushSem(toks[0], 'keyword', 0);
      addRef(toks[0], KEYWORD_DOCS.sound);
      pushSem(info.tok, 'class', MOD_DECL);
      addRef(info.tok, formatSoundHover(info), { uri, range: makeRange(info.tok.line, info.tok.start, info.tok.end) });

      for (let i = 2; i < toks.length; i++) {
        const t = toks[i];
        if (t.kind === 'string') {
          handleQuotedAsset(t, toks[i - 1].text === 'sung');
        } else if (t.kind === 'number') {
          pushSem(t, 'number', 0);
        } else if (t.kind === 'op') {
          pushSem(t, 'operator', 0);
        } else if (t.kind === 'ident') {
          if (info.mode === 'voice' && VOICE_WORDS.has(t.text)) {
            pushSem(t, 'keyword', 0);
            if (KEYWORD_DOCS[t.text]) addRef(t, KEYWORD_DOCS[t.text]);
          } else if (info.mode === 'classic' && CLASSIC_SOUND_PARTS.has(t.text)) {
            pushSem(t, 'property', 0);
            if (KEYWORD_DOCS[t.text]) addRef(t, KEYWORD_DOCS[t.text]);
          } else if (MOD_WORDS.has(t.text)) {
            pushSem(t, 'keyword', 0);
            if (KEYWORD_DOCS[t.text]) addRef(t, KEYWORD_DOCS[t.text]);
          } else if (WAVE_WORDS.has(t.text)) {
            pushSem(t, 'enumMember', MOD_STDLIB);
          } else if (sounds.has(t.text)) {
            const target = sounds.get(t.text);
            pushSem(t, 'class', 0);
            addRef(t, formatSoundHover(target), { uri, range: makeRange(target.tok.line, target.tok.start, target.tok.end) });
          } else if (PRESETS[t.text]) {
            pushSem(t, 'enumMember', MOD_STDLIB);
            addRef(t, `**preset \`${t.text}\`**\n\n${PRESETS[t.text]}`);
          } else {
            pushSem(t, 'class', 0);
            diagnostics.push({
              range: makeRange(t.line, t.start, t.end),
              severity: DiagnosticSeverity.Error,
              source: 'neomusic',
              message: `Unknown sound or keyword in sound definition: ${t.text}.`,
            });
          }
        }
      }
      continue;
    }

    if (item.kind === 'instrument') {
      const info = item.info;
      pushSem(toks[0], 'keyword', 0);
      addRef(toks[0], KEYWORD_DOCS.instrument);
      pushSem(info.tok, 'variable', MOD_DECL);
      addRef(info.tok, formatInstrumentHover(info), { uri, range: makeRange(info.tok.line, info.tok.start, info.tok.end) });
      pushSem(toks[2], 'operator', 0);

      // Sound reference
      const st = info.soundTok;
      if (sounds.has(st.text)) {
        const target = sounds.get(st.text);
        pushSem(st, 'class', 0);
        addRef(st, formatSoundHover(target), { uri, range: makeRange(target.tok.line, target.tok.start, target.tok.end) });
      } else if (PRESETS[st.text]) {
        pushSem(st, 'enumMember', MOD_STDLIB);
        addRef(st, `**preset \`${st.text}\`**\n\n${PRESETS[st.text]}`);
      } else {
        pushSem(st, 'class', 0);
        diagnostics.push({
          range: makeRange(st.line, st.start, st.end),
          severity: DiagnosticSeverity.Error,
          source: 'neomusic',
          message: `Unknown sound: ${st.text}.`,
        });
      }

      // Attributes
      let expectChokeTargets = false;
      let expectMonoValue = false;
      for (let i = 4; i < toks.length; i++) {
        const t = toks[i];
        if (expectChokeTargets) {
          if (t.kind === 'op' && t.text === ',') {
            pushSem(t, 'operator', 0);
            continue;
          }
          if (t.kind === 'ident') {
            if (instruments.has(t.text)) {
              const target = instruments.get(t.text);
              pushSem(t, 'variable', 0);
              addRef(t, formatInstrumentHover(target), { uri, range: makeRange(target.tok.line, target.tok.start, target.tok.end) });
            } else {
              pushSem(t, 'variable', 0);
              diagnostics.push({
                range: makeRange(t.line, t.start, t.end),
                severity: DiagnosticSeverity.Error,
                source: 'neomusic',
                message: `Chokes an undeclared instrument: ${t.text}.`,
              });
            }
            // Only keep expecting choke targets if next token is a comma
            expectChokeTargets = Boolean(toks[i + 1] && toks[i + 1].kind === 'op' && toks[i + 1].text === ',');
            continue;
          }
          expectChokeTargets = false;
        }
        if (expectMonoValue) {
          expectMonoValue = false;
          pushSem(t, 'enumMember', 0);
          if (t.text !== 'strings') {
            diagnostics.push({
              range: makeRange(t.line, t.start, t.end),
              severity: DiagnosticSeverity.Error,
              source: 'neomusic',
              message: '`mono` must be `strings`.',
            });
          }
          continue;
        }
        if (t.kind === 'ident' && INSTRUMENT_ATTRS.has(t.text)) {
          pushSem(t, 'property', 0);
          if (KEYWORD_DOCS[t.text]) addRef(t, KEYWORD_DOCS[t.text]);
          if (t.text === 'choke') expectChokeTargets = true;
          if (t.text === 'mono') expectMonoValue = true;
        } else if (t.kind === 'number') {
          pushSem(t, 'number', 0);
        } else if (t.kind === 'op') {
          pushSem(t, 'operator', 0);
        } else if (t.kind === 'ident') {
          pushSem(t, 'enumMember', 0);
        }
      }
      continue;
    }

    if (item.kind === 'form' || item.kind === 'section') {
      pushSem(toks[0], 'keyword', 0);
      for (const tok of toks.slice(item.kind === 'form' ? 2 : 1)) {
        const definition = sectionNames.get(tok.text);
        pushSem(tok, 'variable', item.kind === 'section' ? MOD_DECL : 0);
        if (definition) addRef(tok, `**section \`${tok.text}\`**`, {
          uri, range: makeRange(definition.line, definition.start, definition.end)
        });
        else diagnostics.push({range: makeRange(tok.line, tok.start, tok.end),
          severity: DiagnosticSeverity.Error, source: 'neomusic', message: `Unknown section: ${tok.text}.`});
      }
      continue;
    }
    if (item.kind === 'binding' || item.kind === 'part' || item.kind === 'wrapper') {
      let exprStartIdx = 0;
      const localParams = new Map();

      if (item.kind === 'binding') {
        const info = item.info;
        pushSem(info.tok, 'function', MOD_DECL);
        addRef(info.tok, formatBindingHover(info), { uri, range: makeRange(info.tok.line, info.tok.start, info.tok.end) });
        for (const p of info.params) {
          localParams.set(p.name, p);
          pushSem(p.tok, 'parameter', MOD_DECL);
          addRef(
            p.tok,
            `**${p.isNumber ? 'number' : 'music'} parameter \`${p.tok.text}\`** of \`${info.name}\``,
            { uri, range: makeRange(p.tok.line, p.tok.start, p.tok.end) }
          );
        }
        pushSem(toks[info.eqIdx], 'operator', 0);
        exprStartIdx = info.eqIdx + 1;
      } else {
        const info = item.info;
        if (info.name === 'conductor') {
          pushSem(info.tok, 'keyword', 0);
          addRef(info.tok, KEYWORD_DOCS.conductor);
        } else if (instruments.has(info.name)) {
          const target = instruments.get(info.name);
          pushSem(info.tok, 'variable', 0);
          addRef(info.tok, formatInstrumentHover(target), { uri, range: makeRange(target.tok.line, target.tok.start, target.tok.end) });
        } else {
          pushSem(info.tok, 'variable', 0);
          diagnostics.push({
            range: makeRange(info.tok.line, info.tok.start, info.tok.end),
            severity: DiagnosticSeverity.Error,
            source: 'neomusic',
            message: `Unknown instrument: ${info.name}.`,
          });
        }
        pushSem(toks[item.kind === 'wrapper' ? 2 : 1], 'operator', 0);
        exprStartIdx = item.kind === 'wrapper' ? 3 : 2;
        if (item.kind === 'wrapper') {
          pushSem(toks[0], 'keyword', 0);
          localParams.set('sectionMusic', {tok: toks[0], isNumber: false});
        }
      }

      // Walk expression tokens
      for (let i = exprStartIdx; i < toks.length; i++) {
        const t = toks[i];
        if (t.kind === 'number') {
          pushSem(t, 'number', 0);
        } else if (t.kind === 'rest') {
          pushSem(t, 'enumMember', 0);
        } else if (t.kind === 'op') {
          pushSem(t, 'operator', 0);
        } else if (t.kind === 'string') {
          pushSem(t, 'string', 0);
        } else if (t.kind === 'ident') {
          if (localParams.has(t.text)) {
            const p = localParams.get(t.text);
            pushSem(t, 'parameter', 0);
            addRef(
              t,
              `**${p.isNumber ? 'number' : 'music'} parameter \`${p.tok.text}\`**`,
              { uri, range: makeRange(p.tok.line, p.tok.start, p.tok.end) }
            );
          } else if (EXPR_KEYWORDS.has(t.text) || (['fill', 'per', 'syllabify', 'speak'].includes(t.text) && !bindings.has(t.text))) {
            pushSem(t, 'keyword', 0);
            if (KEYWORD_DOCS[t.text]) addRef(t, KEYWORD_DOCS[t.text]);
          } else if (bindings.has(t.text)) {
            const target = bindings.get(t.text);
            pushSem(t, 'function', 0);
            addRef(t, formatBindingHover(target), { uri, range: makeRange(target.tok.line, target.tok.start, target.tok.end) });
          } else if (PRELUDE[t.text]) {
            pushSem(t, 'function', MOD_STDLIB);
            addRef(t, formatPreludeHover(t.text));
          } else {
            pushSem(t, 'function', 0);
            diagnostics.push({
              range: makeRange(t.line, t.start, t.end),
              severity: DiagnosticSeverity.Error,
              source: 'neomusic',
              message: `Unknown binding: ${t.text}.`,
            });
          }
        }
      }
    }
  }

  // Build hierarchical DocumentSymbols
  const documentSymbols = [];
  if (headers.length > 0) {
    documentSymbols.push({
      name: 'Headers',
      kind: SymbolKind.Namespace,
      range: { start: stmtRange(headers[0].stmt).start, end: stmtRange(headers[headers.length - 1].stmt).end },
      selectionRange: makeRange(headers[0].tok.line, headers[0].tok.start, headers[0].tok.end),
      children: headers.map((h) => ({
        name: h.name,
        detail: h.detail,
        kind: SymbolKind.Property,
        range: stmtRange(h.stmt),
        selectionRange: makeRange(h.tok.line, h.tok.start, h.tok.end),
      })),
    });
  }
  if (sounds.size > 0) {
    const arr = [...sounds.values()];
    documentSymbols.push({
      name: 'Sounds',
      kind: SymbolKind.Namespace,
      range: { start: stmtRange(arr[0].stmt).start, end: stmtRange(arr[arr.length - 1].stmt).end },
      selectionRange: makeRange(arr[0].tok.line, arr[0].tok.start, arr[0].tok.end),
      children: arr.map((s) => ({
        name: s.name,
        detail: s.mode,
        kind: SymbolKind.Class,
        range: stmtRange(s.stmt),
        selectionRange: makeRange(s.tok.line, s.tok.start, s.tok.end),
      })),
    });
  }
  if (instruments.size > 0) {
    const arr = [...instruments.values()];
    documentSymbols.push({
      name: 'Instruments',
      kind: SymbolKind.Namespace,
      range: { start: stmtRange(arr[0].stmt).start, end: stmtRange(arr[arr.length - 1].stmt).end },
      selectionRange: makeRange(arr[0].tok.line, arr[0].tok.start, arr[0].tok.end),
      children: arr.map((inst) => ({
        name: inst.name,
        detail: inst.soundTok.text,
        kind: SymbolKind.Variable,
        range: stmtRange(inst.stmt),
        selectionRange: makeRange(inst.tok.line, inst.tok.start, inst.tok.end),
      })),
    });
  }
  if (bindings.size > 0) {
    const arr = [...bindings.values()];
    documentSymbols.push({
      name: 'Bindings',
      kind: SymbolKind.Namespace,
      range: { start: stmtRange(arr[0].stmt).start, end: stmtRange(arr[arr.length - 1].stmt).end },
      selectionRange: makeRange(arr[0].tok.line, arr[0].tok.start, arr[0].tok.end),
      children: arr.map((b) => ({
        name: b.name,
        detail: b.params.map((p) => (p.isNumber ? `#${p.name}` : p.name)).join(' '),
        kind: SymbolKind.Function,
        range: stmtRange(b.stmt),
        selectionRange: makeRange(b.tok.line, b.tok.start, b.tok.end),
      })),
    });
  }
  if (parts.length > 0) {
    documentSymbols.push({
      name: 'Parts',
      kind: SymbolKind.Module,
      range: { start: stmtRange(parts[0].stmt).start, end: stmtRange(parts[parts.length - 1].stmt).end },
      selectionRange: makeRange(parts[0].tok.line, parts[0].tok.start, parts[0].tok.end),
      children: parts.map((p) => ({
        name: p.name,
        detail: 'track',
        kind: SymbolKind.Event,
        range: stmtRange(p.stmt),
        selectionRange: makeRange(p.tok.line, p.tok.start, p.tok.end),
      })),
    });
  }

  // Sort & encode semantic tokens
  semTokens.sort((a, b) => (a.line - b.line) || (a.start - b.start));
  const encoded = [];
  let prevLine = 0;
  let prevStart = 0;
  for (const t of semTokens) {
    if (t.length <= 0) continue;
    // Skip duplicates/overlaps at exact same position
    if (encoded.length > 0 && t.line === prevLine && t.start === prevStart) continue;
    const deltaLine = t.line - prevLine;
    const deltaStart = deltaLine === 0 ? t.start - prevStart : t.start;
    encoded.push(deltaLine, deltaStart, t.length, t.type, t.mods);
    prevLine = t.line;
    prevStart = t.start;
  }

  return {
    diagnostics,
    semanticTokensData: encoded,
    documentSymbols,
    refEntries,
    sounds,
    instruments,
    bindings,
    parts,
  };
}

function findRefAt(analysis, position) {
  for (const r of analysis.refEntries) {
    if (r.line === position.line && position.character >= r.start && position.character <= r.end) {
      return r;
    }
  }
  return null;
}

/**
 * Parse error output from `neomusic check` into LSP Diagnostic objects.
 */
function parseCliDiagnostics(stderr, rawText) {
  const trimmed = (stderr || '').trim();
  if (!trimmed) return [];
  const lines = rawText.split(/\r?\n/);

  // Format 1: `".neomusic line 45" (line 1, column 70):\n...`
  const parsecMatch = trimmed.match(/\.neomusic line (\d+)"\s*\(line \d+,\s*column (\d+)\):\s*([\s\S]*)/);
  if (parsecMatch) {
    const lineIdx = Math.max(0, parseInt(parsecMatch[1], 10) - 1);
    const colIdx = Math.max(0, parseInt(parsecMatch[2], 10) - 1);
    const lineLen = (lines[lineIdx] || '').length;
    const startCol = Math.min(colIdx, lineLen);
    return [{
      range: makeRange(lineIdx, startCol, Math.max(startCol + 1, lineLen)),
      severity: DiagnosticSeverity.Error,
      source: 'neomusic check',
      message: parsecMatch[3].trim().replace(/\s+/g, ' '),
    }];
  }

  // Format 2: `line 12, sound foo: ...` or `line 12: ...`
  const lineMatch = trimmed.match(/^line (\d+)[,:]\s*(.*)/i);
  if (lineMatch) {
    const lineIdx = Math.max(0, parseInt(lineMatch[1], 10) - 1);
    const lineLen = (lines[lineIdx] || '').length;
    return [{
      range: makeRange(lineIdx, 0, Math.max(1, lineLen)),
      severity: DiagnosticSeverity.Error,
      source: 'neomusic check',
      message: trimmed,
    }];
  }

  // Format 3: generic semantic error (e.g., `piano and hat both set the tempo...`)
  return [{
    range: makeRange(0, 0, Math.max(1, (lines[0] || '').length)),
    severity: DiagnosticSeverity.Error,
    source: 'neomusic check',
    message: trimmed,
  }];
}

module.exports = {
  TOKEN_TYPES,
  TOKEN_MODIFIERS,
  SymbolKind,
  DiagnosticSeverity,
  RESERVED,
  VOICE_WORDS,
  analyzeDocument,
  findRefAt,
  parseCliDiagnostics,
};
