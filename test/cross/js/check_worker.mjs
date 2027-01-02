// `node js/check_worker.mjs path/to/library.worker.mjs`: the worker that `compile_shlib` writes for a library, and the client of it that a page has (`runtime/wasm/worker.mjs`), over the threads of Node,
// which stand for a Web Worker (Node has none): calls the functions of `library_tests.jl`, and exits with a status of 1 where one does not do what it should
import { Worker as Thread, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';

if (!isMainThread) {
  // (the global scope of a worker: what the file of the worker looks at. A message that comes before the file has set `onmessage` waits for it)
  globalThis.WorkerGlobalScope = class {};
  globalThis.self = new WorkerGlobalScope();
  globalThis.onmessage = null;
  globalThis.postMessage = (message, transfer = []) => parentPort.postMessage(message, transfer);
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (url, ...rest) => (String(url).startsWith('file:') ? new Response(readFileSync(fileURLToPath(url))) : realFetch(url, ...rest));
  const waiting = [];
  parentPort.on('message', (data) => (globalThis.onmessage ? globalThis.onmessage({ data }) : waiting.push(data)));
  await import(workerData.target);
  for (const data of waiting.splice(0)) globalThis.onmessage({ data });
} else {
  // (the `Worker` of a page)
  const started = [];
  globalThis.Worker = class {
    constructor(url) {
      started.push(this);
      this.thread = new Thread(fileURLToPath(import.meta.url), { workerData: { target: String(url) } });
      this.thread.on('message', (data) => this.onmessage?.({ data }));
      this.thread.on('error', (e) => this.onerror?.(e));
    }
    postMessage(message) { this.thread.postMessage(message); }
    terminate() { this.thread.terminate(); }
  };
  const { Julia } = await import(pathToFileURL(process.argv[2]));
  let failed = false;
  const check = (what, got, want) => { if (String(got) !== String(want)) { failed = true; console.log(`FAILED ${what}: got ${got}, want ${want}`); } };
  const rejected = async (promise) => { try { await promise; return 'no error'; } catch (e) { return e; } };

  const seen = [];
  const julia = new Julia({ path: (...given) => seen.push(given) });
  check('the functions of the library are methods', ['send', 'total', 'shout'].every((name) => typeof julia[name] === 'function'), true);
  const total = await julia.total(new Float64Array([1, 2, 3.5]), 3);
  check('a value, and how long it took', [total.value, typeof total.seconds], '6.5,number');
  // (an array that is given is filled by the function, as it is in the page: the worker has a copy, and sends it back)
  const unsorted = new Float64Array([3, 1, 2]);
  await julia.sorted_(unsorted, 3);
  check('an array is written into', Array.from(unsorted), '1,2,3');
  const whole = new Float64Array([5, 4, 3, 2, 1]);
  await julia.sorted_(whole.subarray(1, 4), 3);
  check('and a part of one', Array.from(whole), '5,2,3,4,1');
  const reading = new Float64Array([1, 2, 3.5]);
  await julia.total(reading, 3);
  check('one that is only read is as it was', Array.from(reading), '1,2,3.5');
  check('a string for a pointer', (await julia.shout('héllo')).value, 5);
  check('the same by its name', (await julia.call('total', new Float64Array([4]), 1)).value, 4);
  await julia.send(3);
  check('what the library calls on the page', seen.length, 2);
  check('arrays, and a text', [seen[0][0].constructor.name, seen[0][0][0], seen[0][1].constructor.name, String(seen[0][1][2]), seen[0][2].constructor.name, seen[0][3].constructor.name, seen[0][4]],
        'Float64Array,0.5,BigInt64Array,3,Uint8Array,Float32Array,påth 3');
  check('empty ones', [seen[1][0].length, seen[1][1].length, seen[1][4]], '3,0,');

  // (each call has a library of its own, unless `keep`: then what a call leaves in it, as `remember` does in a dictionary, is there for the next, until an error stops it)
  check('a library for each call', [(await julia.remember(1)).value, (await julia.remember(2)).value], '3,3');
  const keeper = new Julia({}, { keep: true });
  check('one library for the calls', [(await keeper.remember(1)).value, (await keeper.remember(2)).value, (await keeper.remember(2)).value], '3,6,6');
  check('an error stops it', (await rejected(keeper.checked(-1))).message.includes('negative'), true);
  check('and it is made again', [(await keeper.remember(7)).value, (await keeper.remember(8)).value], '3,6');
  keeper.terminate();

  // (a worker that the engine stops, or that does not start, fails what waits for it, and the next call starts another: the page is not left with a library that does not answer)
  const fragile = new Julia({}, { keep: true });
  await fragile.total(new Float64Array([1]), 1);
  const before = started.length;
  const waiting = rejected(fragile.total(new Float64Array([1]), 1));
  started.at(-1).onerror(new Error('the worker stopped'));
  check('a worker that stops fails the call', (await waiting).message, 'the worker stopped');
  check('and the next call starts another', [(await fragile.total(new Float64Array([4]), 1)).value, started.length - before], '4,1');
  fragile.terminate();
  check('but not after terminate', (await rejected(fragile.total(new Float64Array([1]), 1))).stopped, true);

  // (the files given by their addresses, as a page does that has them under other names: here the ones next to the worker, by their full paths)
  const where = pathToFileURL(process.argv[2]).href.replace(/\.worker\.mjs$/, '');
  const placed = new Julia({}, { files: { browser: where + '.browser.mjs', wasm: where + '.wasm' } });
  check('files given by their addresses', (await placed.total(new Float64Array([2, 3]), 2)).value, 5);
  placed.terminate();

  // (`latest`: one call at a time, and of those made while it runs only the last is made next; the others are answered with `superseded`)
  const slider = new Julia({}, { keep: true });
  const answers = await Promise.all([3, 1, 4, 1, 5].map((x) => slider.latest('total', new Float64Array([x]), 1)));
  check('the first call is made, those replaced are superseded, and the last is made', answers.map((r) => (r.superseded ? 's' : r.value)).join(''), '3sss5');
  check('a call after them', (await slider.latest('total', new Float64Array([7]), 1)).value, 7);
  check('an error is passed on', (await rejected(slider.latest('nothing_here'))).message, 'the library has no function nothing_here');
  check('and the next call is made', (await slider.latest('total', new Float64Array([2]), 1)).value, 2);
  // (`bind`: a function that is called again when an input changes, with the value that it has then)
  const input = Object.assign(new EventTarget(), { value: '2' });
  const data = new Float64Array([1, 2, 3, 4]);
  const drawn = [];
  const bound = slider.bind('total', [data, input], { render: (result, ...given) => drawn.push([result.value, given[1]]) });
  await new Promise((r) => setTimeout(r, 300));
  input.value = '3';
  input.dispatchEvent(new Event('input'));
  await new Promise((r) => setTimeout(r, 300));
  check('a bound function is called at first, and when the input changes', JSON.stringify(drawn), '[[3,2],[6,3]]');
  bound.stop();
  input.value = '4';
  input.dispatchEvent(new Event('input'));
  await new Promise((r) => setTimeout(r, 200));
  check('and not after it is stopped', drawn.length, 2);
  slider.terminate();

  check('the wrong number of arguments', (await rejected(julia.total(1))).message, 'total takes 2 arguments, not 1');
  check('a function that is not there', (await rejected(julia.call('nothing_here'))).message, 'the library has no function nothing_here');
  const stopped = julia.total(new Float64Array([1]), 1);
  julia.terminate();
  check('what waits when it is stopped', (await rejected(stopped)).stopped, true);
  check('a call after it was stopped', (await rejected(julia.total(new Float64Array([1]), 1))).stopped, true);
  console.log(failed ? 'failed' : 'ok');
  process.exit(failed ? 1 : 0);
}
