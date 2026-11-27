'use strict';

const path = require('path');
const { spawn } = require('child_process');
const vscode = require('vscode');
const { TOKEN_TYPES, TOKEN_MODIFIERS } = require('./server/analyzer');

class StdioLspClient {
  constructor(serverPath, diagnostics, outputChannel) {
    this.serverPath = serverPath;
    this.diagnostics = diagnostics;
    this.output = outputChannel;
    this.proc = null;
    this.nextId = 1;
    this.pending = new Map();
    this.buffer = Buffer.alloc(0);
    this.ready = null;
  }

  start() {
    this.proc = spawn(process.execPath, [this.serverPath, '--stdio'], {
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    this.proc.stdout.on('data', (chunk) => this.onData(chunk));
    this.proc.stderr.on('data', (chunk) => this.output.appendLine(chunk.toString('utf8')));
    this.proc.on('exit', (code) => {
      this.output.appendLine(`neomusic-lsp exited with code ${code}`);
      for (const [, { reject }] of this.pending) {
        reject(new Error('Language server exited'));
      }
      this.pending.clear();
    });

    const cfg = vscode.workspace.getConfiguration('neomusic');
    const folders = (vscode.workspace.workspaceFolders || []).map((f) => ({
      uri: f.uri.toString(),
      name: f.name,
    }));

    this.ready = this.sendRequest('initialize', {
      processId: process.pid,
      workspaceFolders: folders,
      rootUri: folders[0] ? folders[0].uri : null,
      capabilities: {},
      initializationOptions: {
        executablePath: cfg.get('executablePath', ''),
        samplesDir: cfg.get('samplesDir', ''),
        enableCliDiagnostics: cfg.get('enableCliDiagnostics', true),
      },
    }).then((res) => {
      this.sendNotification('initialized', {});
      return res;
    });

    return this.ready;
  }

  onData(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    while (true) {
      const headerEnd = this.buffer.indexOf('\r\n\r\n');
      if (headerEnd === -1) break;
      const headerText = this.buffer.slice(0, headerEnd).toString('ascii');
      const match = headerText.match(/Content-Length:\s*(\d+)/i);
      if (!match) {
        this.buffer = this.buffer.slice(headerEnd + 4);
        continue;
      }
      const len = parseInt(match[1], 10);
      const total = headerEnd + 4 + len;
      if (this.buffer.length < total) break;
      const body = this.buffer.slice(headerEnd + 4, total).toString('utf8');
      this.buffer = this.buffer.slice(total);

      let msg;
      try {
        msg = JSON.parse(body);
      } catch (_) {
        continue;
      }

      if (typeof msg.id !== 'undefined' && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(msg.error.message));
        else resolve(msg.result);
      } else if (msg.method === 'textDocument/publishDiagnostics') {
        this.handleDiagnostics(msg.params);
      }
    }
  }

  handleDiagnostics(params) {
    if (!params || !params.uri) return;
    const uri = vscode.Uri.parse(params.uri);
    const diags = (params.diagnostics || []).map((d) => {
      const range = new vscode.Range(
        d.range.start.line,
        d.range.start.character,
        d.range.end.line,
        d.range.end.character
      );
      const sevMap = {
        1: vscode.DiagnosticSeverity.Error,
        2: vscode.DiagnosticSeverity.Warning,
        3: vscode.DiagnosticSeverity.Information,
        4: vscode.DiagnosticSeverity.Hint,
      };
      const diag = new vscode.Diagnostic(range, d.message, sevMap[d.severity] ?? vscode.DiagnosticSeverity.Error);
      diag.source = d.source || 'neomusic';
      return diag;
    });
    this.diagnostics.set(uri, diags);
  }

  writeMessage(msg) {
    if (!this.proc || !this.proc.stdin.writable) return;
    const json = JSON.stringify(msg);
    const bytes = Buffer.byteLength(json, 'utf8');
    this.proc.stdin.write(`Content-Length: ${bytes}\r\n\r\n${json}`);
  }

  sendRequest(method, params) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.writeMessage({ jsonrpc: '2.0', id, method, params });
    });
  }

  sendNotification(method, params) {
    this.writeMessage({ jsonrpc: '2.0', method, params });
  }

  async stop() {
    if (!this.proc) return;
    try {
      await this.sendRequest('shutdown', null);
      this.sendNotification('exit', null);
    } catch (_) {}
    this.proc.kill();
    this.proc = null;
  }
}

function toVsRange(r) {
  return new vscode.Range(r.start.line, r.start.character, r.end.line, r.end.character);
}

function toVsSymbol(sym) {
  const s = new vscode.DocumentSymbol(
    sym.name,
    sym.detail || '',
    sym.kind - 1, // LSP SymbolKind is 1-based; VS Code SymbolKind is 0-based
    toVsRange(sym.range),
    toVsRange(sym.selectionRange)
  );
  if (Array.isArray(sym.children)) {
    s.children = sym.children.map(toVsSymbol);
  }
  return s;
}

let client;

async function activate(context) {
  const output = vscode.window.createOutputChannel('NeoMusic LSP');
  const diagnostics = vscode.languages.createDiagnosticCollection('neomusic');
  const serverPath = context.asAbsolutePath(path.join('server', 'server.js'));

  const startClient = async () => {
    client = new StdioLspClient(serverPath, diagnostics, output);
    await client.start();
    for (const doc of vscode.workspace.textDocuments) {
      if (doc.languageId === 'neomusic') {
        client.sendNotification('textDocument/didOpen', {
          textDocument: {
            uri: doc.uri.toString(),
            languageId: doc.languageId,
            version: doc.version,
            text: doc.getText(),
          },
        });
      }
    }
  };

  await startClient();

  const selector = { language: 'neomusic', scheme: 'file' };
  const legend = new vscode.SemanticTokensLegend(TOKEN_TYPES, TOKEN_MODIFIERS);

  context.subscriptions.push(
    output,
    diagnostics,

    vscode.workspace.onDidOpenTextDocument((doc) => {
      if (doc.languageId !== 'neomusic' || !client) return;
      client.sendNotification('textDocument/didOpen', {
        textDocument: { uri: doc.uri.toString(), languageId: doc.languageId, version: doc.version, text: doc.getText() },
      });
    }),

    vscode.workspace.onDidChangeTextDocument((e) => {
      if (e.document.languageId !== 'neomusic' || !client) return;
      client.sendNotification('textDocument/didChange', {
        textDocument: { uri: e.document.uri.toString(), version: e.document.version },
        contentChanges: [{ text: e.document.getText() }],
      });
    }),

    vscode.workspace.onDidSaveTextDocument((doc) => {
      if (doc.languageId !== 'neomusic' || !client) return;
      client.sendNotification('textDocument/didSave', {
        textDocument: { uri: doc.uri.toString() },
        text: doc.getText(),
      });
    }),

    vscode.workspace.onDidCloseTextDocument((doc) => {
      if (doc.languageId !== 'neomusic' || !client) return;
      client.sendNotification('textDocument/didClose', {
        textDocument: { uri: doc.uri.toString() },
      });
    }),

    vscode.workspace.onDidChangeConfiguration((e) => {
      if (!e.affectsConfiguration('neomusic') || !client) return;
      const cfg = vscode.workspace.getConfiguration('neomusic');
      client.sendNotification('workspace/didChangeConfiguration', {
        settings: {
          neomusic: {
            executablePath: cfg.get('executablePath', ''),
            samplesDir: cfg.get('samplesDir', ''),
            enableCliDiagnostics: cfg.get('enableCliDiagnostics', true),
          },
        },
      });
    }),

    vscode.languages.registerDocumentSemanticTokensProvider(
      selector,
      {
        async provideDocumentSemanticTokens(doc) {
          if (!client) return null;
          await client.ready;
          const res = await client.sendRequest('textDocument/semanticTokens/full', {
            textDocument: { uri: doc.uri.toString() },
          });
          return new vscode.SemanticTokens(new Uint32Array(res.data || []));
        },
      },
      legend
    ),

    vscode.languages.registerHoverProvider(selector, {
      async provideHover(doc, pos) {
        if (!client) return null;
        await client.ready;
        const res = await client.sendRequest('textDocument/hover', {
          textDocument: { uri: doc.uri.toString() },
          position: { line: pos.line, character: pos.character },
        });
        if (!res || !res.contents) return null;
        const md = new vscode.MarkdownString(res.contents.value || '');
        return new vscode.Hover(md, res.range ? toVsRange(res.range) : undefined);
      },
    }),

    vscode.languages.registerDefinitionProvider(selector, {
      async provideDefinition(doc, pos) {
        if (!client) return null;
        await client.ready;
        const res = await client.sendRequest('textDocument/definition', {
          textDocument: { uri: doc.uri.toString() },
          position: { line: pos.line, character: pos.character },
        });
        if (!res || !res.uri) return null;
        return new vscode.Location(vscode.Uri.parse(res.uri), toVsRange(res.range));
      },
    }),

    vscode.languages.registerDocumentSymbolProvider(selector, {
      async provideDocumentSymbols(doc) {
        if (!client) return [];
        await client.ready;
        const res = await client.sendRequest('textDocument/documentSymbol', {
          textDocument: { uri: doc.uri.toString() },
        });
        return (res || []).map(toVsSymbol);
      },
    }),

    vscode.commands.registerCommand('neomusic.restartServer', async () => {
      if (client) await client.stop();
      await startClient();
      vscode.window.showInformationMessage('NeoMusic Language Server restarted.');
    })
  );
}

async function deactivate() {
  if (client) await client.stop();
}

module.exports = { activate, deactivate };
