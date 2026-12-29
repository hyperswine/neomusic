'use strict';

const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const { pathToFileURL } = require('url');
const { analyzeDocument, findRefAt, TOKEN_TYPES, RESERVED, VOICE_WORDS } = require('../server/analyzer');

const REPO_ROOT = path.resolve(__dirname, '..', '..');
const EXAMPLES = path.join(REPO_ROOT, 'examples', 'neomusic');
// The room impulse sigil-boss names is part of the downloaded sample
// libraries, not the repository. Stand in an empty placeholder at the same
// relative path so "Asset not found" warnings do not depend on whether the
// libraries happen to be installed (they are not on CI runners). The
// analyzer only checks that the file exists, and the placeholder lives in a
// temp dir, so a missing asset in the score itself is still reported.
const os = require('os');
const FIXTURE_SAMPLES = fs.mkdtempSync(path.join(os.tmpdir(), 'neomusic-lsp-samples-'));
fs.mkdirSync(path.join(FIXTURE_SAMPLES, 'rooms', 'jack-lyons'), { recursive: true });
fs.writeFileSync(path.join(FIXTURE_SAMPLES, 'rooms', 'jack-lyons', 'jack-lyons-lp2-stereo.wav'), '');
process.on('exit', () => fs.rmSync(FIXTURE_SAMPLES, { recursive: true, force: true }));

const SAMPLES_DIRS = [
  process.env.NEOMUSIC_SAMPLES || '',
  '/Users/jasonqin/Documents/GitHub/neomusic-samples',
  EXAMPLES,
  FIXTURE_SAMPLES,
].filter((d) => d && fs.existsSync(d));

function testRealScoresZeroErrors() {
  // Every example, so a score that uses a new word can't be left out.
  const files = fs.readdirSync(EXAMPLES).filter((f) => f.endsWith('.neomusic'));
  assert.ok(files.includes('harbour-lights.neomusic'), 'the sung example is covered');
  for (const name of files) {
    const full = path.join(EXAMPLES, name);
    const text = fs.readFileSync(full, 'utf8');
    const uri = pathToFileURL(full).toString();
    const res = analyzeDocument(text, uri, { filePath: full, sampleDirs: SAMPLES_DIRS });

    const errors = res.diagnostics.filter((d) => d.severity === 1);
    assert.strictEqual(
      errors.length,
      0,
      `Expected 0 static errors in ${name}, got: ${JSON.stringify(errors, null, 2)}`
    );
    assert.ok(res.semanticTokensData.length > 0 && res.semanticTokensData.length % 5 === 0, `${name}: invalid semantic token encoding`);
    for (let i = 0; i < res.semanticTokensData.length; i += 5) {
      assert.ok(res.semanticTokensData[i] >= 0, `${name}: negative deltaLine`);
      assert.ok(res.semanticTokensData[i + 1] >= 0, `${name}: negative deltaStart`);
      assert.ok(res.semanticTokensData[i + 2] > 0, `${name}: non-positive token length`);
      assert.ok(res.semanticTokensData[i + 3] >= 0 && res.semanticTokensData[i + 3] < TOKEN_TYPES.length, `${name}: invalid tokenType`);
    }
    const groups = res.documentSymbols.map((s) => s.name);
    // presets.neomusic only defines sounds; a score with parts also has headers and instruments.
    assert.ok(groups.length >= (groups.includes('Parts') ? 3 : 1), `${name}: expected grouped documentSymbols`);
  }
  console.log(`✓ static analysis passed with 0 errors across ${files.length} real .neomusic scores`);
}

// The language decides which words exist. Read them from its source, so adding
// one there fails here until the editor knows it too.
function testWordsMatchTheLanguage() {
  const language = fs.readFileSync(path.join(REPO_ROOT, 'src', 'NeoMusic', 'Language.hs'), 'utf8');
  const list = (name) => {
    const m = language.match(new RegExp(`^${name} = \\[(.*)\\]$`, 'm'));
    assert.ok(m, `Language.hs defines ${name} on one line`);
    return m[1].split(',').map((w) => w.trim().replace(/"/g, '')).sort();
  };
  assert.deepStrictEqual([...VOICE_WORDS].sort(), list('voiceWords'), 'voice words match Language.hs');
  assert.deepStrictEqual([...RESERVED].sort(), list('reserved'), 'reserved words match Language.hs');

  const grammar = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'syntaxes', 'neomusic.tmLanguage.json'), 'utf8'));
  const coloured = new RegExp(`^${grammar.repository.keyword.match}$`);
  const plain = [...VOICE_WORDS].filter((w) => !coloured.test(w));
  assert.deepStrictEqual(plain, [], 'every voice word is highlighted');
  console.log('✓ voice and reserved words match the language');
}

function testSungVoice() {
  const text = [
    'sound alto = gain 0.9 (sung "voices/english-demo")',
    'sound lost = sung "voices/nobody"',
    'sound sung = sine',
    'instrument singer = alto',
    'singer: "ooh_ ahh" [7 9 12]',
  ].join('\n');
  const file = path.join(EXAMPLES, 'sung-test.neomusic');
  const res = analyzeDocument(text, pathToFileURL(file).toString(), { filePath: file, sampleDirs: [] });
  const at = (line, word) => findRefAt(res, { line, character: text.split('\n')[line].indexOf(word) + 1 });

  assert.deepStrictEqual(
    res.diagnostics.map((d) => [d.range.start.line, d.severity, d.message.split(' (')[0]]),
    [[2, 1, "A sound cannot be named 'sung'"], [1, 2, 'Asset not found: "voices/nobody"']],
    'only the reserved name and the missing folder are reported'
  );
  assert.ok(at(0, 'sung').hover.includes('voice.neomusic'), 'hover doc on `sung`');
  assert.ok(
    at(0, 'voices/english-demo').defTarget.uri.endsWith('/voices/english-demo/voice.neomusic'),
    'goto definition opens the score in a voice folder'
  );

  // From a score anywhere else, the demo voice is the one in the singer's folder; and
  // there it wins over the example's own, which has no recording.
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'neomusic-lsp-singer-'));
  try {
    const singerHome = path.join(tmp, 'singer');
    const demo = path.join(singerHome, 'voices', 'english-demo');
    fs.mkdirSync(demo, { recursive: true });
    for (const f of ['voice.wav', 'voice.neomusic']) fs.writeFileSync(path.join(demo, f), '');
    const col = { line: 0, character: text.indexOf('voices/english-demo') + 1 };
    for (const filePath of [path.join(tmp, 'song.neomusic'), file]) {
      const found = analyzeDocument(text, pathToFileURL(filePath).toString(), { filePath, sampleDirs: [], singerHome });
      assert.strictEqual(
        findRefAt(found, col).defTarget.uri,
        pathToFileURL(path.join(demo, 'voice.neomusic')).toString(),
        "the demo voice in the singer's folder is found"
      );
      const missing = found.diagnostics.filter((d) => d.message.startsWith('Asset not found'));
      assert.deepStrictEqual(missing.map((d) => d.range.start.line), [1], 'only the missing voice is reported');
      assert.ok(missing[0].message.includes("the singer's folder"), 'the warning says where it looked');
    }
    // A recording is not looked for there.
    const sampled = 'sound a = sampled "voices/english-demo/voice.wav"';
    const filePath = path.join(tmp, 'song.neomusic');
    const res2 = analyzeDocument(sampled, pathToFileURL(filePath).toString(), { filePath, sampleDirs: [], singerHome });
    assert.strictEqual(res2.diagnostics.length, 1, 'only sung voices are looked for in the singer\'s folder');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
  console.log('✓ sung voices and lyrics passed');
}

function testHoverGotoAndDiagnostics() {
  const sample = [
    'tempo 148',
    'tempo 120',
    'key Z',
    '-- My lead sound',
    'sound lead = gain 0.5 tone saw',
    'instrument hat = missingSound choke ghost',
    'sig #r = [r [r + 6]]',
    'unknownInst: humanize 7 [sig 2 missingFn (0 4]',
  ].join('\n');

  const res = analyzeDocument(sample, 'file:///tmp/test.neomusic');
  const msgs = res.diagnostics.map((d) => d.message);
  assert.ok(msgs.some((m) => m.includes('Duplicate header: tempo')), 'detects duplicate header');
  assert.ok(msgs.some((m) => m.includes('Unsupported major key hint: Z')), 'detects bad key');
  assert.ok(msgs.some((m) => m.includes('Unknown sound: missingSound')), 'detects unknown sound');
  assert.ok(msgs.some((m) => m.includes('Chokes an undeclared instrument: ghost')), 'detects bad choke target');
  assert.ok(msgs.some((m) => m.includes('Unknown instrument: unknownInst')), 'detects unknown instrument');
  assert.ok(msgs.some((m) => m.includes('Unknown binding: missingFn')), 'detects unknown binding');
  assert.ok(msgs.some((m) => m.includes("Unmatched ']'") || m.includes("Unclosed '('")), 'detects mismatched brackets');

  // Hover on `humanize` (line 7, col 15)
  const hoverHumanize = findRefAt(res, { line: 7, character: 15 });
  assert.ok(hoverHumanize && hoverHumanize.hover.includes('prelude `humanize'), 'hover doc for prelude function');

  // Goto on `sig` call (line 7, col 26) -> line 6
  const gotoSig = findRefAt(res, { line: 7, character: 26 });
  assert.ok(gotoSig && gotoSig.defTarget && gotoSig.defTarget.range.start.line === 6, 'goto definition for binding');

  // Goto on `#r` usage inside `sig` body (line 6, col 10) -> line 6, col 4
  const gotoParam = findRefAt(res, { line: 6, character: 10 });
  assert.ok(gotoParam && gotoParam.defTarget && gotoParam.defTarget.range.start.character === 4, 'goto definition for #param');

  console.log('✓ hover, go-to-definition, and static error diagnostics passed');
}

function testSectionReferences() {
  const lines = [
    'instrument lead = sine',
    'fill = 0',
    'section verse',
    '  lead: fill',
    'form: verse verse missing',
    'wrap lead: sectionMusic',
  ];
  const result = analyzeDocument(lines.join('\n'), 'file:///tmp/sections.neomusic');
  const ref = (line, word) => findRefAt(result, {
    line, character: lines[line].lastIndexOf(word) + 1,
  });
  assert.strictEqual(ref(3, 'fill').defTarget.range.start.line, 1);
  assert.strictEqual(ref(4, 'verse').defTarget.range.start.line, 2);
  assert.ok(ref(4, 'verse').hover.includes('section'));
  assert.strictEqual(ref(5, 'lead').defTarget.range.start.line, 0);
  assert.deepStrictEqual(result.diagnostics.map((d) => d.message), ['Unknown section: missing.']);
}

function testLspStdioRoundTrip() {
  return new Promise((resolve, reject) => {
    const serverPath = path.resolve(__dirname, '..', 'server', 'server.js');
    const proc = spawn(process.execPath, [serverPath, '--stdio'], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...process.env, NEOMUSIC_SAMPLES: SAMPLES_DIRS.join(path.delimiter) },
    });

    let buf = Buffer.alloc(0);
    const pending = new Map();
    const publishedDiags = new Map();
    let nextId = 1;

    function send(msg) {
      const json = JSON.stringify(msg);
      proc.stdin.write(`Content-Length: ${Buffer.byteLength(json, 'utf8')}\r\n\r\n${json}`);
    }

    function request(method, params) {
      const id = nextId++;
      return new Promise((res, rej) => {
        pending.set(id, { res, rej });
        send({ jsonrpc: '2.0', id, method, params });
      });
    }

    proc.stdout.on('data', (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      while (true) {
        const end = buf.indexOf('\r\n\r\n');
        if (end === -1) break;
        const m = buf.slice(0, end).toString('ascii').match(/Content-Length:\s*(\d+)/i);
        const len = parseInt(m[1], 10);
        if (buf.length < end + 4 + len) break;
        const body = buf.slice(end + 4, end + 4 + len).toString('utf8');
        buf = buf.slice(end + 4 + len);
        const msg = JSON.parse(body);
        if (typeof msg.id !== 'undefined' && pending.has(msg.id)) {
          const { res, rej } = pending.get(msg.id);
          pending.delete(msg.id);
          if (msg.error) rej(new Error(msg.error.message));
          else res(msg.result);
        } else if (msg.method === 'textDocument/publishDiagnostics') {
          publishedDiags.set(msg.params.uri, msg.params.diagnostics);
        }
      }
    });

    proc.on('error', reject);

    (async () => {
      const init = await request('initialize', {
        processId: process.pid,
        rootUri: pathToFileURL(REPO_ROOT).toString(),
        capabilities: {},
      });
      assert.ok(init.capabilities.hoverProvider, 'hoverProvider advertised');
      assert.ok(init.capabilities.definitionProvider, 'definitionProvider advertised');
      assert.ok(init.capabilities.documentSymbolProvider, 'documentSymbolProvider advertised');
      assert.ok(init.capabilities.semanticTokensProvider, 'semanticTokensProvider advertised');
      send({ jsonrpc: '2.0', method: 'initialized', params: {} });

      // Open sigil-boss.neomusic
      const bossPath = path.join(EXAMPLES, 'sigil-boss.neomusic');
      const bossUri = pathToFileURL(bossPath).toString();
      const bossText = fs.readFileSync(bossPath, 'utf8');
      send({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri: bossUri, languageId: 'neomusic', version: 1, text: bossText } },
      });

      const sem = await request('textDocument/semanticTokens/full', { textDocument: { uri: bossUri } });
      assert.ok(sem.data.length > 500, 'semantic tokens populated for sigil-boss');

      const syms = await request('textDocument/documentSymbol', { textDocument: { uri: bossUri } });
      assert.strictEqual(syms.length, 5, '5 symbol outline groups (Headers, Sounds, Instruments, Bindings, Parts)');

      // Find `instrument hat ... choke open` line and test go-to-definition on `open`
      const lines = bossText.split(/\r?\n/);
      const hatLine = lines.findIndex((l) => l.startsWith('instrument hat') && l.includes('choke open'));
      const openCol = lines[hatLine].indexOf('choke open') + 'choke '.length + 1;
      const def = await request('textDocument/definition', {
        textDocument: { uri: bossUri },
        position: { line: hatLine, character: openCol },
      });
      assert.ok(def && def.uri === bossUri, 'goto definition on choke target `open`');

      // Test hover on `releases` in piano-releases.neomusic
      const prPath = path.join(EXAMPLES, 'piano-releases.neomusic');
      const prUri = pathToFileURL(prPath).toString();
      const prText = fs.readFileSync(prPath, 'utf8');
      send({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri: prUri, languageId: 'neomusic', version: 1, text: prText } },
      });
      const prLines = prText.split(/\r?\n/);
      const relLine = prLines.findIndex((l) => l.includes('releases "acoustic/salamander.sfz"'));
      const relCol = prLines[relLine].indexOf('releases') + 2;
      const hov = await request('textDocument/hover', {
        textDocument: { uri: prUri },
        position: { line: relLine, character: relCol },
      });
      assert.ok(hov && hov.contents.value.includes('trigger=release'), 'hover doc on `releases`');

      // Test go-to-definition on quoted SFZ path `"acoustic/salamander.sfz"`
      const sfzCol = prLines[relLine].indexOf('"acoustic/salamander.sfz"') + 5;
      const sfzDef = await request('textDocument/definition', {
        textDocument: { uri: prUri },
        position: { line: relLine, character: sfzCol },
      });
      assert.ok(sfzDef && sfzDef.uri.endsWith('salamander.sfz'), 'goto definition jumps to .sfz file on disk');

      // Wait briefly for debounced CLI check to verify clean diagnostics
      await new Promise((r) => setTimeout(r, 1500));
      const bossDiags = publishedDiags.get(bossUri) || [];
      assert.strictEqual(bossDiags.length, 0, `Expected 0 CLI+static diagnostics on sigil-boss, got: ${JSON.stringify(bossDiags)}`);

      // Verify CLI diagnostics catch a semantic tempo-conflict error
      const badUri = 'file:///tmp/neomusic-lsp-tempo-conflict.neomusic';
      const badText = [
        'tempo 120',
        'instrument a = sine',
        'instrument b = sine',
        'a: rit 0.8 [0 2 4 5]',
        'b: rit 0.9 [0 2 4 5]',
      ].join('\n');
      send({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri: badUri, languageId: 'neomusic', version: 1, text: badText } },
      });
      await new Promise((r) => setTimeout(r, 1200));
      const badDiags = publishedDiags.get(badUri) || [];
      assert.ok(
        badDiags.some((d) => d.source === 'neomusic check' && d.message.includes('tempo')),
        `Expected neomusic check tempo conflict diagnostic, got: ${JSON.stringify(badDiags)}`
      );

      const lyricUri = 'file:///tmp/neomusic-lsp-dictionary.neomusic';
      send({
        jsonrpc: '2.0',
        method: 'textDocument/didOpen',
        params: { textDocument: { uri: lyricUri, languageId: 'neomusic', version: 1,
          text: 'instrument lead = sine\nlead: syllabify "flibzorg" [0]' } },
      });
      await new Promise((r) => setTimeout(r, 1200));
      assert.ok((publishedDiags.get(lyricUri) || []).some((d) =>
        d.severity === 2 && d.message.includes('unknown dictionary word "flibzorg"')));

      await request('shutdown', null);
      send({ jsonrpc: '2.0', method: 'exit', params: null });
      console.log('✓ LSP stdio JSON-RPC round-trip tests passed');
      resolve();
    })().catch((e) => {
      proc.kill();
      reject(e);
    });
  });
}

(async () => {
  testRealScoresZeroErrors();
  testWordsMatchTheLanguage();
  testSungVoice();
  testHoverGotoAndDiagnostics();
  testSectionReferences();
  await testLspStdioRoundTrip();
  console.log('All NeoMusic LSP tests passed.');
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
