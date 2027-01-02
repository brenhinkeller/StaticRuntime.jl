# ## The page
#
# `build.jl` compiles the library, writes a page of plain HTML and JavaScript, and puts both in a folder, `site/`, that is served as it is.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once: the StaticRuntime of this repository (nothing else is needed)
# julia --project=. build.jl
# cd site && python3 -m http.server                      # then open http://localhost:8000
# ```
#
# It needs a browser with `memory64`, which is Firefox 134 or Chrome 133 or later (not Safari yet).
#
#md # ```@raw html
#md # <p><strong><a href="../../live/web/index.html">Open the page</a></strong>, as this documentation builds it (the rules of the game run in your browser).</p>
#md # ```
#
# ### Compiling the library
#
# `WasmLibrary(joinpath(@__DIR__, "life.jl"))` reads the script and compiles the functions of its `SIGNATURES` to WebAssembly, as in the [Bonito example](bonito.md).
# It makes `life.wasm` and the modules that load it: `life.browser.mjs` (for the main thread of a page), `life.worker.mjs` (a client that runs the library in a Web Worker),
# and `life.mjs` (for Node.js). It also writes `life.d.mts`, `life.browser.d.mts` and `life.worker.d.mts`, the TypeScript types of the functions, with the names that their
# arguments have in Julia.
#
# The page needs three of them, which are copied into `site/` (the client looks for the other two next to itself, by their names), and the module for Node is copied for the TypeScript below.

using StaticRuntime

library = WasmLibrary(joinpath(@__DIR__, "life.jl"))

const SITE = joinpath(@__DIR__, "site")
rm(SITE; recursive = true, force = true)
mkpath(SITE)
for file in readdir(library.directory)
    endswith(file, ".o") || cp(joinpath(library.directory, file), joinpath(SITE, file))
end

# ### The HTML
#
# A canvas to draw on, four buttons and a line of text. Nothing in it is about Julia: the script is a module (`type="module"`), which is what lets it `import` the client.

const INDEX_HTML = """
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>The Game of Life, in Julia compiled to WebAssembly</title>
  <style>
    body { font-family: sans-serif; padding: 1em; }
    canvas { border: 1px solid #888; display: block; margin: 0.5em 0; cursor: pointer; image-rendering: pixelated; }
  </style>
</head>
<body>
  <h3>The Game of Life</h3>
  <div>
    <button id="run">Run</button> <button id="step">Step</button> <button id="random">Random</button> <button id="clear">Clear</button>
  </div>
  <canvas id="world"></canvas>
  <div id="status">loading the library...</div>
  <script type="module" src="main.js"></script>
</body>
</html>
"""
write(joinpath(SITE, "index.html"), INDEX_HTML)

# ### The JavaScript
#
# This is the page, in seven steps, in the order that they are in the file:
#
# 1. `import { Julia } from './life.worker.mjs'` is the client of the library. `new Julia({}, { keep: true })` starts the worker, and `keep` makes it
#    use one library for all the calls (the default is a new one for each call, which costs more and forgets what a call leaves behind).
# 2. `cells` is a `Uint8Array` of the world, as the function `step!` reads it. `draw` paints it on the canvas.
# 3. `step` makes an array for the next generation, and calls `await julia.step_(next, cells, width, height)`. The call runs in the worker, so the page does not freeze,
#    and **when the promise is resolved `next` has been written**: the library works on copies of the arrays, and the client writes what it did back into them.
# 4. The second call, `julia.population(cells, cells.length)`, gives a number back. What a call gives is `{ value, seconds }`, and `seconds` is the time in the worker.
# 5. `run` is a loop: a step, then `requestAnimationFrame` so that the page is drawn, and again until the button says to stop.
# 6. Clicking the canvas flips the cell under the pointer (so a world that is cleared can be drawn on), and `Random` fills it with about a third of live cells.
# 7. An error in a call (the library is not built, or the browser has no `memory64`) is shown in the line of text, where the calls would have shown their results.

const MAIN_JS = raw"""
import { Julia } from './life.worker.mjs';

const width = 96, height = 64, scale = 8;
const canvas = document.getElementById('world');
canvas.width = width * scale;
canvas.height = height * scale;
const context = canvas.getContext('2d');
const status = document.getElementById('status');
const julia = new Julia({}, { keep: true });

let cells = new Uint8Array(width * height);
let generation = 0, running = false, seconds = 0;

const draw = () => {
  context.fillStyle = '#fff';
  context.fillRect(0, 0, canvas.width, canvas.height);
  context.fillStyle = '#222';
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++)
      if (cells[y * width + x]) context.fillRect(x * scale, y * scale, scale - 1, scale - 1);
};

const step = async () => {
  const next = new Uint8Array(cells.length);
  const stepped = await julia.step_(next, cells, width, height);
  cells = next;
  generation++;
  const { value: alive } = await julia.population(cells, cells.length);
  seconds = stepped.seconds;
  draw();
  status.textContent = `generation ${generation}, ${alive} alive; a step ran in WebAssembly, in a worker, in ${(1000 * seconds).toFixed(2)} ms`;
};

const loop = async () => {
  while (running) {
    await step();
    await new Promise(requestAnimationFrame);
  }
};

const show = (action) => async () => {
  try {
    await action();
  } catch (e) {
    running = false;
    status.textContent = 'ERROR: ' + e.message;
  }
};

document.getElementById('run').onclick = show(async (event) => {
  running = !running;
  document.getElementById('run').textContent = running ? 'Pause' : 'Run';
  if (running) await loop();
});
document.getElementById('step').onclick = show(step);
document.getElementById('random').onclick = () => {
  cells = cells.map(() => (Math.random() < 0.3 ? 1 : 0));
  generation = 0;
  draw();
  status.textContent = 'a random world';
};
document.getElementById('clear').onclick = () => {
  cells.fill(0);
  generation = 0;
  draw();
  status.textContent = 'click the world to draw on it';
};
canvas.onclick = (event) => {
  const box = canvas.getBoundingClientRect();
  const x = Math.floor((event.clientX - box.left) / box.width * width);
  const y = Math.floor((event.clientY - box.top) / box.height * height);
  cells[y * width + x] ^= 1;
  draw();
};

document.getElementById('random').onclick();
"""
write(joinpath(SITE, "main.js"), MAIN_JS)
println("wrote ", SITE)

# ### TypeScript
#
# The same library can be used from TypeScript, with types. The declaration files that were written with it (`life.d.mts`, and one for each of the other modules) are next
# to the modules, so TypeScript finds them when a file imports one, and an editor shows the types of the functions and the names that their arguments have in Julia:
# `step_(next: Uint8Array | string | bigint | null, cells: Uint8Array | string | bigint | null, width: number | bigint, height: number | bigint): void`. (A pointer to bytes is an array
# of the page, or a string, or an address in the memory of the library; a 64-bit integer is a `number` or a `bigint`.)
#
# `check.ts`, in this folder, is a script that loads the library for Node.js and runs a glider for four generations:
#
# ```ts
# import { load } from './site/life.mjs';
# const life = await load();
# // ... `life.step_(next, cells, width, height)`, `Number(life.population(cells, cells.length))`
# ```
#
# With Node.js 24 or later, `node check.ts` runs it as it is (Node removes the types), and `tsc` checks them.
