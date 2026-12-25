// `node js/check_threads.mjs path/to/name.browser.mjs path/to/name.wasm`: runs a program that has threads with the host for a browser, over the threads of Node, which stand for Web Workers (Node has none; `check_worker.mjs` does the
// same for the worker of a library), and says what it said (on the standard output and error, and as its status). The threads of the program are workers that the host starts, from the file that it is: `new Worker(import.meta.url, { type: 'module', name })`.
import { Worker as Thread, isMainThread, parentPort, workerData } from 'node:worker_threads';
import fs, { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

if (!isMainThread) {
  // (the global scope of a worker: what the file of the host looks at. A message that comes before the file has set `onmessage` waits for it)
  globalThis.WorkerGlobalScope = class {};
  globalThis.self = Object.assign(new WorkerGlobalScope(), { name: workerData.name });
  globalThis.postMessage = (message, transfer = []) => parentPort.postMessage(message, transfer);
  const waiting = [];
  parentPort.on('message', (data) => (self.onmessage ? self.onmessage({ data }) : waiting.push(data)));
  await import(workerData.target);
  for (const data of waiting.splice(0)) self.onmessage({ data });
} else {
  // (the `Worker` of a page)
  globalThis.Worker = class {
    constructor(url, { name } = {}) {
      this.thread = new Thread(fileURLToPath(import.meta.url), { workerData: { target: String(url), name } });
      this.thread.on('message', (data) => this.onmessage?.({ data }));
      this.thread.on('error', (e) => this.onerror?.(e));
    }
    postMessage(message) { this.thread.postMessage(message); }
    terminate() { this.thread.terminate(); }
  };
  if (process.env.BROWSER) await inBrowser(process.env.BROWSER, process.argv[2], process.argv[3]);
  const { run } = await import(pathToFileURL(process.argv[2]).href);
  let out = '', err = '';
  const result = await run(readFileSync(process.argv[3]), { stdout: (t) => { out += t; }, stderr: (t) => { err += t; } });
  process.stdout.write(out); process.stderr.write(err);
  process.exitCode = result.exitCode;
  process.exit();
}

// `BROWSER=/path/to/firefox`: the same in that browser, headless. A page that is isolated from other origins (the two headers below) has the memory that is shared; the program runs in a Worker of the page, which can wait
async function inBrowser(browserPath, hostFile, wasmFile) {
  const dir = path.dirname(path.resolve(hostFile)), host = path.basename(hostFile), wasm = path.basename(wasmFile);
  const page = `<!doctype html><meta charset=utf-8><script type=module>
const worker = new Worker('/runner.mjs', { type: 'module' });
worker.onmessage = async ({ data }) => { await fetch('/result', { method: 'POST', body: JSON.stringify(data) }); };
worker.onerror = async (e) => { await fetch('/result', { method: 'POST', body: JSON.stringify({ out: '', err: 'worker error: ' + e.message + ' ' + e.filename + ':' + e.lineno + ':' + e.colno, exitCode: -1 }) }); };
</script>`;
  const runner = `let out = '', err = '';
try {
  const { run } = await import('/${host}');
  const result = await run('/${wasm}', { stdout: (t) => { out += t; }, stderr: (t) => { err += t; } });
  postMessage({ out, err, exitCode: result.exitCode });
} catch (e) { const r = await fetch('/${host}'); postMessage({ out, err: err + String(e && e.stack || e) + ' (fetch: ' + r.status + ' ' + r.headers.get('content-type') + ' ' + (await r.text()).length + ')', exitCode: -1 }); }`;
  const types = { '.mjs': 'text/javascript', '.wasm': 'application/wasm', '.html': 'text/html' };
  let browser;
  const result = await new Promise((resolve) => {
    const server = http.createServer((req, res) => {
      if (!process.env.NOISOLATE) res.setHeader('Cross-Origin-Opener-Policy', 'same-origin');
      if (!process.env.NOISOLATE) res.setHeader('Cross-Origin-Embedder-Policy', 'require-corp');
      if (!process.env.NOISOLATE) res.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
      if (req.method === 'POST') { let body = ''; req.on('data', (c) => { body += c; }); req.on('end', () => { res.end('ok'); server.close(); resolve(JSON.parse(body)); }); return; }
      if (req.url === '/') { res.setHeader('content-type', 'text/html'); return res.end(page); }
      if (req.url === '/runner.mjs') { res.setHeader('content-type', 'text/javascript'); return res.end(runner); }
      const file = path.join(dir, decodeURIComponent(req.url.split('?')[0]));
      if (!file.startsWith(dir) || !fs.existsSync(file)) { res.statusCode = 404; return res.end('no'); }
      res.setHeader('content-type', types[path.extname(file)] || 'application/octet-stream'); res.end(fs.readFileSync(file));
    });
    server.listen(0, '127.0.0.1', () => {
      const url = `http://127.0.0.1:${server.address().port}/`;
      const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'browser-profile-'));
      const isFirefox = /firefox/i.test(browserPath);
      browser = spawn(browserPath, isFirefox ? ['--headless', '--no-remote', '--profile', profile, url] : ['--headless=new', `--user-data-dir=${profile}`, '--no-first-run', url], { stdio: 'ignore' });
      setTimeout(() => resolve({ out: '', err: 'timed out', exitCode: -2 }), 120000);
    });
  });
  browser.kill();
  process.stdout.write(result.out); process.stderr.write(result.err);
  process.exit(result.exitCode);
}
