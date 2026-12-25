// The host of a program for wasm64 on Node.js 24 or later: `node name.mjs arguments...` (this file and `core.js`, as `write_wasm_hosts` joins them).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker, isMainThread, workerData } from 'node:worker_threads';

const here = fileURLToPath(import.meta.url);
const wasmPath = process.env.STATIC_RUNTIME_WASM || path.join(path.dirname(here), path.basename(here, '.mjs') + '.wasm');
const sleepCell = new Int32Array(new SharedArrayBuffer(4));
const platform = {
  fs, os,
  process: { platform: process.platform, env: process.env, pid: process.pid, cwd: () => process.cwd(), chdir: (d) => process.chdir(d), hrtime: { bigint: () => process.hrtime.bigint() }, onExit: (f) => process.on('exit', f) },
  sleep: (ms) => { Atomics.wait(sleepCell, 0, 0, ms); },
  // a thread of the program: a worker that runs this file (it is given the module, the memory and the block of the thread: see `runThread`)
  spawn: (data) => { new Worker(here, { workerData: data }).unref(); }, // (a library does not keep the process alive for its threads)
};

// where a thread of the program begins (a worker that this file made: the file is run in it, as it is for the program and for a library that has threads)
function threadMain() {
  if (isMainThread || !workerData || workerData.block === undefined) return false;
  instantiate(platform, workerData.module, undefined, workerData).runThread(workerData.block);
  return true;
}

// what a program does: the line that is appended for one calls this
function runMain() {
  if (threadMain()) return;
  process.exitCode = runProgram(platform, fs.readFileSync(wasmPath), [wasmPath, ...process.argv.slice(2)]);
  // (the program ends when its first thread does: the threads that are still running end with it)
  if (platform.spawned) process.exit(process.exitCode);
}

// for a library, which exports it: the functions of a library, `const library = await load(); library.name(...)`
async function load({ imports } = {}) {
  const host = instantiate(platform, fs.readFileSync(wasmPath), imports);
  host.instance.exports.__static_init();
  return wrapLibrary(host, SIGNATURES);
}
