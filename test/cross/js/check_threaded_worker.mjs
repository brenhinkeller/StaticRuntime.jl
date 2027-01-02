// `node js/check_threaded_worker.mjs path/to/threaded.worker.mjs`: a library that has threads, called by the client that a page has of it (`runtime/wasm/worker.mjs`), over the threads of Node, which stand for Web Workers:
// the client starts a worker, and the library in that one starts the workers of its threads. Prints what the calls gave.
import { Worker as Thread, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';

// (how many of the workers for threads are running, for all the threads of Node: a word that they share)
const live = isMainThread ? new Int32Array(new SharedArrayBuffer(4)) : workerData.live;

// (the `Worker` of a page, and of a worker)
globalThis.Worker = class {
  constructor(url, { name = '' } = {}) {
    this.name = name;
    if (name) Atomics.add(live, 0, 1);
    this.thread = new Thread(fileURLToPath(import.meta.url), { workerData: { target: String(url), name, live } });
    this.thread.on('message', (data) => this.onmessage?.({ data }));
    this.thread.on('error', (e) => this.onerror?.(e));
  }
  postMessage(message) { this.thread.postMessage(message); }
  terminate() {
    if (this.name && !this.ended) Atomics.sub(live, 0, 1);
    this.ended = true;
    this.thread.terminate();
  }
};

if (isMainThread) {
  const { Julia } = await import(pathToFileURL(process.argv[2]));
  const julia = new Julia({}, { keep: true });
  const given = [];
  for (const [name, n] of [['par_sum', 1000], ['spawned_ids', 3], ['par_sum', 10]]) given.push((await julia.call(name, n)).value);
  console.log(given.join(' '));
  // a client that does not keep the library: each call has one, and its threads are stopped when the call is done
  const once = new Julia();
  for (const [name, n] of [['par_sum', 1000], ['spawned_ids', 3]]) await once.call(name, n);
  await new Promise((resolve) => setTimeout(resolve, 200));
  console.log(`left after calls that did not keep: ${Atomics.load(live, 0) - 3}`); // (the three of the library that was kept)
  process.exit();
} else {
  // (the global scope of a worker. A message that comes before the file has set `onmessage` waits for it)
  globalThis.WorkerGlobalScope = class { static [Symbol.hasInstance]() { return true; } };
  globalThis.self = globalThis;
  globalThis.name = workerData.name;
  globalThis.onmessage = null;
  globalThis.postMessage = (message, transfer = []) => parentPort.postMessage(message, transfer);
  globalThis.fetch = async (url) => new Response(readFileSync(fileURLToPath(url)));
  const waiting = [];
  parentPort.on('message', (data) => (globalThis.onmessage ? globalThis.onmessage({ data }) : waiting.push(data)));
  await import(workerData.target);
  for (const data of waiting.splice(0)) globalThis.onmessage({ data });
}
