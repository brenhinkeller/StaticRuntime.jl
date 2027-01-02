// The worker, and the client of it, for the library `mandelbrot` that Julia has made: written by `compile_shlib` next to the module and the host that loads it, and the same file for both
// (the page imports it, and it is the script of the worker that the page starts). The page does not have to know how the library is called, or how what Julia sends is passed to it:
//
//   import { Julia } from './mandelbrot.worker.mjs';
//   const julia = new Julia({ progress(n, total) { bar.value = n / total; } });   // the functions of the page that Julia calls (`@jsimport`), by their names
//   const julia = new Julia(handlers, { keep: true });                            // the same library for every call, so that what a call leaves in it (globals, the heap) is there for the next
//   const { value, seconds } = await julia.f(a, b);                               // a function of the library, by its name; `julia.call('f', a, b)` is the same
//   await julia.sort_(x, x.length);                                               // a typed array that is given is filled by the function, as it is when the library is loaded in the page: `x` is sorted when the call is done
//   const { value } = await julia.latest('f', a, b);                              // the same, for a page that asks faster than the library answers (a slider): one call runs at a time, and of the calls that are made
//                                                                                 // while it runs only the last is made next, and the others are answered with `{ superseded: true }`
//   const sliders = julia.bind('f', [sigma, rho, array], { render(result, ...given) { draw(array); } });   // calls it when `sigma` or `rho` (elements of a form) change, with `latest`
//   julia.terminate();                                                            // stops what is running, and fails what waits
//
// The files are found next to this one, by their names. Where they are somewhere else (a page made by a framework that names its files by what is in them, as Bonito does), say where:
//   new Julia(handlers, { keep: true, files: { browser: urlOfTheModule, wasm: urlOfTheWasm } });
//
// The library runs in a Web Worker, so the page does not freeze. The module is compiled once, and each call has a library of its own (one that stopped on an error is not used again), unless `keep` is given: then there is one, which each call uses, and that is made again after an error. What Julia
// calls on the page has to return `Nothing`: it is called from where Julia is running, and the page is not (an `Int` is passed on as a number, a `Vector` as a typed array, a `String` as a text).
const EXPORTS = { "render_": 7, "render_threads_": 7 };   // the functions of the library, and how many arguments each takes

if (typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope) {
  // ---- the worker
  // (`onmessage` is set before anything is waited for: a message that comes while a module worker waits at its top level may be lost)
  let files = {};
  let loading = null;
  const loaded = () => (loading ??= import(files.browser ?? './mandelbrot.browser.mjs'));
  let compiling = null;
  const compiled = () => (compiling ??= fetch(files.wasm ?? new URL('./mandelbrot.wasm', import.meta.url)).then((r) => { if (!r.ok) throw new Error(`could not load mandelbrot.wasm (${r.status})`); return r.arrayBuffer(); }).then(async (bytes) => {
    (await loaded()).checkRelaxedFma(new Uint8Array(bytes));
    const module = await WebAssembly.compile(bytes);
    // (a library that has threads imports its memory, and how large that has to be is only in the bytes: see `memoryLimits`)
    return WebAssembly.Module.imports(module).some(({ kind }) => kind === 'memory') ? new Uint8Array(bytes) : module;
  }));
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
      // (the workers of the threads of a library that is not kept are stopped when the call is done, with its result or with its error: each call has a library of its own)
      const stop = () => { if (!keep) library[Symbol.for('StaticRuntime.stop')]?.(); };
      let value, t;
      try {
        if (typeof library[name] !== 'function') throw new Error(`the library has no function ${name}`);
        t = performance.now();
        value = library[name](...args);
      } finally { stop(); }
      // (the typed arrays that were given are sent back with the result, which moves their memory and does not copy it; where two of them are views of one buffer, it is moved once)
      const arrays = args.map((a) => (ArrayBuffer.isView(a) ? a : null));
      postMessage({ type: 'result', id, value, seconds: (performance.now() - t) / 1000, arrays }, [...new Set(arrays.filter(Boolean).map((a) => a.buffer))]);
    } catch (e) {
      kept?.[Symbol.for('StaticRuntime.stop')]?.(); // (a library that stopped is not used again, and its threads are not left)
      kept = null;
      const error = said.slice(said.lastIndexOf('ERROR')).trim();
      postMessage({ type: 'error', id, message: error.startsWith('ERROR') ? `${e.message}\n${error}` : e.message });
    }
  };
}

// ---- the page
export class Julia {
  #worker; #stopped = false; #handlers; #keep; #files; #pending = new Map(); #next = 1; #queue = null;
  constructor(handlers = {}, { keep = false, files = undefined } = {}) {
    this.#handlers = handlers;
    this.#keep = keep;
    this.#files = files;
    this.#start();
    for (const name of Object.keys(EXPORTS)) if (!(name in this)) this[name] = (...args) => this.call(name, ...args);
  }
  // (a worker that could not be started, or that the engine stopped, fails the calls that wait for it, and is made again by the next call: the page stays usable, unless it was stopped with `terminate`)
  #start() {
    const worker = new Worker(import.meta.url, { type: 'module' });
    this.#worker = worker;
    worker.onmessage = ({ data: m }) => {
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
    worker.onerror = (e) => {
      if (this.#worker === worker) this.#worker = null;
      worker.terminate();
      this.#fail(new Error(e.message || 'the library of Julia could not be started: is it built?'));
    };
  }
  call(name, ...args) {
    if (this.#stopped) return Promise.reject(Object.assign(new Error('stopped'), { stopped: true }));
    if (!this.#worker) this.#start();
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
  // A function of the library that is called again when an input of the page changes. `args` are its arguments: a number, an array, or an input that is read at each call (an element of a form, or an `Observable` of Bonito: anything that has
  // a `value`, and `addEventListener` or `on`), or a function that gives the value. The call is `latest`, so that a slider that moves faster than the library answers is followed, and `render(result, ...values)` is given each result that is
  // not replaced (`values` are what it was called with, the arrays among them written into). `on` are what makes a call, by default the inputs of `args` (and `onerror` is given an error of a call). It returns `{ update(), stop() }`.
  bind(name, args, { render = () => {}, on = undefined, onerror = (e) => console.error(e) } = {}) {
    const input = (a) => a !== null && typeof a === 'object' && !ArrayBuffer.isView(a) && 'value' in a && (typeof a.addEventListener === 'function' || typeof a.on === 'function');
    const number = (v) => (typeof v === 'string' && v.trim() !== '' && Number.isFinite(Number(v)) ? Number(v) : v);
    const read = (a) => (typeof a === 'function' ? a() : input(a) ? number(a.value) : a);
    let stopped = false;
    const update = async () => {
      if (stopped) return;
      const values = args.map(read);
      try {
        const result = await this.latest(name, ...values);
        if (!result.superseded && !stopped) render(result, ...values);
      } catch (e) {
        if (!stopped && !e.stopped) onerror(e);
      }
    };
    const removals = [];
    for (const source of on ?? args.filter(input)) {
      if (typeof source.addEventListener === 'function') {
        for (const event of ['input', 'change']) {
          source.addEventListener(event, update);
          removals.push(() => source.removeEventListener(event, update));
        }
      } else source.on(update);
    }
    update();
    return { update, stop() { stopped = true; removals.forEach((remove) => remove()); } };
  }
  terminate() {
    this.#stopped = true;
    this.#worker?.terminate();
    this.#worker = null;
    this.#fail(Object.assign(new Error('stopped'), { stopped: true }));
  }
  #fail(error) {
    for (const call of this.#pending.values()) call.reject(error);
    this.#pending.clear();
  }
}
