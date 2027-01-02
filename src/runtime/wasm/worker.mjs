// The worker, and the client of it, for the library `__NAME__` that Julia has made: written by `compile_shlib` next to the module and the host that loads it, and the same file for both
// (the page imports it, and it is the script of the worker that the page starts). The page does not have to know how the library is called, or how what Julia sends is passed to it:
//
//   import { Julia } from './__NAME__.worker.mjs';
//   const julia = new Julia({ progress(n, total) { bar.value = n / total; } });   // the functions of the page that Julia calls (`@jsimport`), by their names
//   const julia = new Julia(handlers, { keep: true });                            // the same library for every call, so that what a call leaves in it (globals, the heap) is there for the next
//   const { value, seconds } = await julia.f(a, b);                               // a function of the library, by its name; `julia.call('f', a, b)` is the same
//   await julia.sort_(x, x.length);                                               // a typed array that is given is filled by the function, as it is when the library is loaded in the page: `x` is sorted when the call is done
//   const { value } = await julia.latest('f', a, b);                              // the same, for a page that asks faster than the library answers (a slider): one call runs at a time, and of the calls that are made
//                                                                                 // while it runs only the last is made next, and the others are answered with `{ superseded: true }`
//   julia.terminate();                                                            // stops what is running, and fails what waits
//
// The files are found next to this one, by their names. Where they are somewhere else (a page made by a framework that names its files by what is in them, as Bonito does), say where:
//   new Julia(handlers, { keep: true, files: { browser: urlOfTheModule, wasm: urlOfTheWasm } });
//
// The library runs in a Web Worker, so the page does not freeze. The module is compiled once, and each call has a library of its own (one that stopped on an error is not used again), unless `keep` is given: then there is one, which each call uses, and that is made again after an error. What Julia
// calls on the page has to return `Nothing`: it is called from where Julia is running, and the page is not (an `Int` is passed on as a number, a `Vector` as a typed array, a `String` as a text).
const EXPORTS = __EXPORTS__;   // the functions of the library, and how many arguments each takes

if (typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope) {
  // ---- the worker
  // (`onmessage` is set before anything is waited for: a message that comes while a module worker waits at its top level may be lost)
  let files = {};
  let loading = null;
  const loaded = () => (loading ??= import(files.browser ?? './__NAME__.browser.mjs'));
  let compiling = null;
  const compiled = () => (compiling ??= fetch(files.wasm ?? new URL('./__NAME__.wasm', import.meta.url)).then((r) => { if (!r.ok) throw new Error(`could not load __NAME__.wasm (${r.status})`); return r.arrayBuffer(); }).then(async (bytes) => { (await loaded()).checkRelaxedFma(new Uint8Array(bytes)); return WebAssembly.compile(bytes); }));
  const plain = (x) => (typeof x === 'bigint' && x >= BigInt(Number.MIN_SAFE_INTEGER) && x <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(x) : x);
  // each function of the page that the library calls is passed on to the page, with what it was given
  const imports = new Proxy({}, {
    get: (_, name) => (...args) => {
      const values = args.map(plain);
      postMessage({ type: 'import', name, args: values }, values.filter((v) => ArrayBuffer.isView(v)).map((v) => v.buffer));
    },
  });
  let said = '', kept = null;   // (what the library said on the error output, and the library that the calls share, if `keep`)
  onmessage = async ({ data: { id, name, args, keep, files: where } }) => {
    said = '';
    if (where) files = where;
    try {
      const { load } = await loaded();
      const make = async () => load(await compiled(), { imports, stdout: () => {}, stderr: (text) => { said = (said + text).slice(-2000); } });
      const library = keep ? (kept ??= await make()) : await make();
      if (typeof library[name] !== 'function') throw new Error(`the library has no function ${name}`);
      const t = performance.now();
      const value = library[name](...args);
      // (the typed arrays that were given are sent back with the result, which moves their memory and does not copy it; where two of them are views of one buffer, it is moved once)
      const arrays = args.map((a) => (ArrayBuffer.isView(a) ? a : null));
      postMessage({ type: 'result', id, value, seconds: (performance.now() - t) / 1000, arrays }, [...new Set(arrays.filter(Boolean).map((a) => a.buffer))]);
    } catch (e) {
      kept = null; // (a library that stopped is not used again)
      const error = said.slice(said.lastIndexOf('ERROR')).trim();
      postMessage({ type: 'error', id, message: error.startsWith('ERROR') ? `${e.message}\n${error}` : e.message });
    }
  };
}

// ---- the page
export class Julia {
  #worker; #handlers; #keep; #files; #pending = new Map(); #next = 1; #queue = null;
  constructor(handlers = {}, { keep = false, files = undefined } = {}) {
    this.#handlers = handlers;
    this.#keep = keep;
    this.#files = files;
    this.#worker = new Worker(import.meta.url, { type: 'module' });
    this.#worker.onmessage = ({ data: m }) => {
      if (m.type === 'import') return this.#handlers[m.name]?.(...m.args);
      const call = this.#pending.get(m.id);
      this.#pending.delete(m.id);
      if (m.type === 'result') {
        // (what the function wrote into the arrays that were given, which the worker had copies of, is written into them)
        m.arrays?.forEach((done, i) => done && call?.args[i].constructor === done.constructor && call.args[i].set(done));
        call?.resolve({ value: m.value, seconds: m.seconds });
      }
      else call?.reject(new Error(m.message));
    };
    this.#worker.onerror = (e) => this.#fail(new Error(e.message || 'the library of Julia could not be started: is it built?'));
    for (const name of Object.keys(EXPORTS)) if (!(name in this)) this[name] = (...args) => this.call(name, ...args);
  }
  call(name, ...args) {
    if (!this.#worker) return Promise.reject(Object.assign(new Error('stopped'), { stopped: true }));
    if (name in EXPORTS && args.length !== EXPORTS[name]) return Promise.reject(new TypeError(`${name} takes ${EXPORTS[name]} arguments, not ${args.length}`));
    return new Promise((resolve, reject) => {
      const id = this.#next++;
      this.#pending.set(id, { resolve, reject, args });
      this.#worker.postMessage({ id, name, args, keep: this.#keep, files: this.#files });
    });
  }
  // one call at a time, and of those that are made while it runs only the last one is made next (the others are answered, at once, with `{ superseded: true }`)
  latest(name, ...args) {
    const queue = (this.#queue ??= { running: false, next: null });
    if (queue.next) queue.next.resolve({ superseded: true });
    return new Promise((resolve, reject) => {
      queue.next = { name, args, resolve, reject };
      if (queue.running) return;
      queue.running = true;
      (async () => {
        while (queue.next) {
          const { name, args, resolve, reject } = queue.next;
          queue.next = null;
          await this.call(name, ...args).then(resolve, reject);
        }
        queue.running = false;
      })();
    });
  }
  terminate() {
    this.#worker?.terminate();
    this.#worker = undefined;
    this.#fail(Object.assign(new Error('stopped'), { stopped: true }));
  }
  #fail(error) {
    for (const call of this.#pending.values()) call.reject(error);
    this.#pending.clear();
  }
}
