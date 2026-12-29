#!/usr/bin/env node
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFile } = require('child_process');
const { fileURLToPath } = require('url');
const {
  DiagnosticSeverity,
  TOKEN_TYPES,
  TOKEN_MODIFIERS,
  analyzeDocument,
  findRefAt,
  parseCliDiagnostics,
} = require('./analyzer');

const documents = new Map(); // uri -> { text, version, analysis, cliTimer }
let config = {
  executablePath: '',
  samplesDir: process.env.NEOMUSIC_SAMPLES || '',
  enableCliDiagnostics: true,
};
let workspaceFolders = [];
let shutdownRequested = false;

function uriToPath(uri) {
  try {
    if (uri.startsWith('file://')) return fileURLToPath(uri);
  } catch (_) {}
  return null;
}

function discoverSampleDirs(docPath) {
  const dirs = [];
  if (config.samplesDir) dirs.push(config.samplesDir);
  if (process.env.NEOMUSIC_SAMPLES) {
    for (const d of process.env.NEOMUSIC_SAMPLES.split(path.delimiter)) {
      if (d) dirs.push(d);
    }
  }
  const home = os.homedir();
  for (const candidate of [
    path.join(home, 'neomusic-samples'),
    path.join(home, 'Documents', 'GitHub', 'neomusic-samples'),
  ]) {
    if (fs.existsSync(candidate)) dirs.push(candidate);
  }
  if (docPath) {
    let cur = path.dirname(docPath);
    for (let depth = 0; depth < 6; depth++) {
      const ex = path.join(cur, 'examples', 'neomusic');
      if (fs.existsSync(ex)) dirs.push(ex);
      const parent = path.dirname(cur);
      if (parent === cur) break;
      cur = parent;
    }
  }
  return [...new Set(dirs)];
}

/** The singer's folder, by the rule of `neomusic singer path`. */
function singerHome() {
  if (process.env.NEOMUSIC_SINGER_HOME) return process.env.NEOMUSIC_SINGER_HOME;
  const xdg = process.env.XDG_DATA_HOME;
  return path.join(xdg && path.isAbsolute(xdg) ? xdg : path.join(os.homedir(), '.local', 'share'), 'soulx-singer');
}

function findNeoMusicBinary(docPath) {
  if (config.executablePath && fs.existsSync(config.executablePath)) {
    return config.executablePath;
  }
  const roots = [...workspaceFolders];
  if (docPath) {
    let cur = path.dirname(docPath);
    for (let depth = 0; depth < 6; depth++) {
      if (fs.existsSync(path.join(cur, 'neomusic.cabal'))) {
        roots.push(cur);
        break;
      }
      const parent = path.dirname(cur);
      if (parent === cur) break;
      cur = parent;
    }
  }
  // Look inside dist-newstyle for the newest built neomusic binary
  const found = [];
  for (const root of roots) {
    const dist = path.join(root, 'dist-newstyle', 'build');
    if (!fs.existsSync(dist)) continue;
    const queue = [dist];
    while (queue.length > 0) {
      const dir = queue.shift();
      let entries;
      try {
        entries = fs.readdirSync(dir, { withFileTypes: true });
      } catch (_) {
        continue;
      }
      for (const e of entries) {
        const full = path.join(dir, e.name);
        if (e.isDirectory()) {
          queue.push(full);
        } else if (e.isFile() && e.name === 'neomusic') {
          try {
            fs.accessSync(full, fs.constants.X_OK);
            const stat = fs.statSync(full);
            found.push({ full, mtime: stat.mtimeMs });
          } catch (_) {}
        }
      }
    }
  }
  if (found.length > 0) {
    found.sort((a, b) => b.mtime - a.mtime);
    return found[0].full;
  }
  return 'neomusic';
}

// JSON-RPC 2.0 Framing over stdio
function sendMessage(msg) {
  const json = JSON.stringify(msg);
  const bytes = Buffer.byteLength(json, 'utf8');
  process.stdout.write(`Content-Length: ${bytes}\r\n\r\n${json}`);
}

function sendResponse(id, result) {
  sendMessage({ jsonrpc: '2.0', id, result });
}

function sendError(id, code, message) {
  sendMessage({ jsonrpc: '2.0', id, error: { code, message } });
}

function sendNotification(method, params) {
  sendMessage({ jsonrpc: '2.0', method, params });
}

function publishDiagnostics(uri, diags) {
  sendNotification('textDocument/publishDiagnostics', {
    uri,
    diagnostics: diags,
  });
}

function runCliCheck(uri, entry) {
  if (!config.enableCliDiagnostics) return;
  const docPath = uriToPath(uri);
  const bin = findNeoMusicBinary(docPath);
  const sampleDirs = discoverSampleDirs(docPath);

  // Write current buffer to a temp file beside the document (or /tmp) so unsaved edits are checked
  const baseDir = docPath ? path.dirname(docPath) : os.tmpdir();
  const tmpFile = path.join(os.tmpdir(), `neomusic-lsp-${process.pid}-${Date.now()}.neomusic`);
  try {
    fs.writeFileSync(tmpFile, entry.text, 'utf8');
  } catch (_) {
    return;
  }

  const env = { ...process.env };
  const envSamples = [baseDir, ...sampleDirs].filter(Boolean).join(path.delimiter);
  if (envSamples) env.NEOMUSIC_SAMPLES = envSamples;

  const versionAtStart = entry.version;
  execFile(bin, ['check', tmpFile], { env, timeout: 15000 }, (err, _stdout, stderr) => {
    try { fs.unlinkSync(tmpFile); } catch (_) {}
    const current = documents.get(uri);
    if (!current || current.version !== versionAtStart) return;
    if (err && (err.code === 'ENOENT' || err.killed)) return;
    const cliDiags = err
      ? parseCliDiagnostics(stderr || err.message, current.text)
      : stderr.split(/\r?\n/).filter((line) => line.startsWith('warning: ')).map((line) => ({
          range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
          severity: DiagnosticSeverity.Warning,
          source: 'neomusic check',
          message: line.slice('warning: '.length),
        }));
    // Merge static diagnostics + CLI diagnostics (dedupe by line + message prefix)
    const merged = [...current.analysis.diagnostics];
    for (const d of cliDiags) {
      const dup = merged.some(
        (m) => m.range.start.line === d.range.start.line && m.message.toLowerCase() === d.message.toLowerCase()
      );
      if (!dup) merged.push(d);
    }
    publishDiagnostics(uri, merged);
  });
}

function updateDocument(uri, text, version) {
  const prev = documents.get(uri);
  if (prev && prev.cliTimer) clearTimeout(prev.cliTimer);

  const filePath = uriToPath(uri);
  const sampleDirs = discoverSampleDirs(filePath);
  const analysis = analyzeDocument(text, uri, { filePath, sampleDirs, singerHome: singerHome() });
  const entry = { text, version, analysis, cliTimer: null };
  documents.set(uri, entry);

  // Immediate static diagnostics
  publishDiagnostics(uri, analysis.diagnostics);

  // Debounced compiler check
  if (config.enableCliDiagnostics) {
    entry.cliTimer = setTimeout(() => runCliCheck(uri, entry), 300);
  }
}

function handleMessage(msg) {
  const { id, method, params } = msg;

  if (method === 'initialize') {
    if (params && Array.isArray(params.workspaceFolders)) {
      workspaceFolders = params.workspaceFolders
        .map((f) => uriToPath(f.uri))
        .filter(Boolean);
    } else if (params && params.rootUri) {
      const p = uriToPath(params.rootUri);
      if (p) workspaceFolders = [p];
    }
    if (params && params.initializationOptions) {
      config = { ...config, ...params.initializationOptions };
    }
    sendResponse(id, {
      capabilities: {
        textDocumentSync: 1, // Full sync
        hoverProvider: true,
        definitionProvider: true,
        documentSymbolProvider: true,
        semanticTokensProvider: {
          legend: {
            tokenTypes: TOKEN_TYPES,
            tokenModifiers: TOKEN_MODIFIERS,
          },
          full: true,
        },
      },
      serverInfo: {
        name: 'neomusic-lsp',
        version: '0.1.0',
      },
    });
    return;
  }

  if (method === 'initialized') return;

  if (method === 'shutdown') {
    shutdownRequested = true;
    sendResponse(id, null);
    return;
  }

  if (method === 'exit') {
    process.exit(shutdownRequested ? 0 : 1);
  }

  if (method === 'workspace/didChangeConfiguration') {
    if (params && params.settings && params.settings.neomusic) {
      config = { ...config, ...params.settings.neomusic };
      for (const [uri, entry] of documents.entries()) {
        updateDocument(uri, entry.text, entry.version);
      }
    }
    return;
  }

  if (method === 'textDocument/didOpen') {
    const td = params.textDocument;
    updateDocument(td.uri, td.text, td.version);
    return;
  }

  if (method === 'textDocument/didChange') {
    const td = params.textDocument;
    const change = params.contentChanges && params.contentChanges[params.contentChanges.length - 1];
    if (change) updateDocument(td.uri, change.text, td.version);
    return;
  }

  if (method === 'textDocument/didSave') {
    const td = params.textDocument;
    const entry = documents.get(td.uri);
    if (entry) {
      if (typeof params.text === 'string') {
        updateDocument(td.uri, params.text, entry.version);
      } else {
        runCliCheck(td.uri, entry);
      }
    }
    return;
  }

  if (method === 'textDocument/didClose') {
    const td = params.textDocument;
    const prev = documents.get(td.uri);
    if (prev && prev.cliTimer) clearTimeout(prev.cliTimer);
    documents.delete(td.uri);
    publishDiagnostics(td.uri, []);
    return;
  }

  if (method === 'textDocument/semanticTokens/full') {
    const entry = documents.get(params.textDocument.uri);
    sendResponse(id, { data: entry ? entry.analysis.semanticTokensData : [] });
    return;
  }

  if (method === 'textDocument/documentSymbol') {
    const entry = documents.get(params.textDocument.uri);
    sendResponse(id, entry ? entry.analysis.documentSymbols : []);
    return;
  }

  if (method === 'textDocument/hover') {
    const entry = documents.get(params.textDocument.uri);
    if (!entry) {
      sendResponse(id, null);
      return;
    }
    const ref = findRefAt(entry.analysis, params.position);
    if (!ref || !ref.hover) {
      sendResponse(id, null);
      return;
    }
    sendResponse(id, {
      contents: { kind: 'markdown', value: ref.hover },
      range: {
        start: { line: ref.line, character: ref.start },
        end: { line: ref.line, character: ref.end },
      },
    });
    return;
  }

  if (method === 'textDocument/definition') {
    const entry = documents.get(params.textDocument.uri);
    if (!entry) {
      sendResponse(id, null);
      return;
    }
    const ref = findRefAt(entry.analysis, params.position);
    sendResponse(id, ref && ref.defTarget ? ref.defTarget : null);
    return;
  }

  if (typeof id !== 'undefined') {
    sendError(id, -32601, `Method not found: ${method}`);
  }
}

// Stream parser for Content-Length framed JSON-RPC messages
let buffer = Buffer.alloc(0);

process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const headerEnd = buffer.indexOf('\r\n\r\n');
    if (headerEnd === -1) break;
    const headerText = buffer.slice(0, headerEnd).toString('ascii');
    const match = headerText.match(/Content-Length:\s*(\d+)/i);
    if (!match) {
      buffer = buffer.slice(headerEnd + 4);
      continue;
    }
    const contentLength = parseInt(match[1], 10);
    const totalLen = headerEnd + 4 + contentLength;
    if (buffer.length < totalLen) break;

    const body = buffer.slice(headerEnd + 4, totalLen).toString('utf8');
    buffer = buffer.slice(totalLen);
    try {
      const msg = JSON.parse(body);
      handleMessage(msg);
    } catch (_) {}
  }
});

process.stdin.on('end', () => process.exit(0));
