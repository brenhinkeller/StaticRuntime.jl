# ## The page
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
#md # <p><strong><a href="../../live/web_threads/index.html">Open the page</a></strong>, as this documentation builds it (the picture is computed in your browser).</p>
#md # ```
#
# ### Compiling the library
#
# The keyword `nthreads` is all that makes it a library with threads: the first is the worker that calls the library, and the other three are workers that the
# library starts when it is loaded. (With `nthreads = 0`, the default, `render_threads!` would work too, and run its tasks one after another.)

using StaticRuntime

library = WasmLibrary(joinpath(@__DIR__, "mandelbrot.jl"); nthreads = 4)

const SITE = joinpath(@__DIR__, "site")
rm(SITE; recursive = true, force = true)
mkpath(SITE)
for file in readdir(library.directory)
    endswith(file, ".o") || cp(joinpath(library.directory, file), joinpath(SITE, file))
end

# ### Shared memory in a page
#
# A browser gives shared memory only to a page that is isolated from other origins, which the server says with two headers, `Cross-Origin-Opener-Policy` and `Cross-Origin-Embedder-Policy`.
# If you can set the headers of your server, do that, and leave this part out. Many servers of static files can't (GitHub Pages, `python3 -m http.server`), and
# for those a service worker can add them: a script that the browser puts between the page and the server. The page registers it and loads itself again, once.

const ISOLATE_JS = raw"""
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));
self.addEventListener('fetch', (event) => event.respondWith((async () => {
  const response = await fetch(event.request);
  if (response.status === 0) return response;   // (of another origin: it can't be looked into)
  const headers = new Headers(response.headers);
  headers.set('Cross-Origin-Opener-Policy', 'same-origin');
  headers.set('Cross-Origin-Embedder-Policy', 'require-corp');
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
})()));
"""
write(joinpath(SITE, "isolate.js"), ISOLATE_JS)

# ### The HTML
#
# A canvas for the heat map, one for the scale of its colours, and the controls.

const INDEX_HTML = """
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>The Mandelbrot set, in Julia on threads in WebAssembly</title>
  <style>
    body { font-family: system-ui, sans-serif; margin: 0 auto; padding: 1em; max-width: 960px; background: #14141a; color: #e8e8ec; }
    h1 { font-size: 1.2em; font-weight: 600; }
    #controls { display: flex; flex-wrap: wrap; gap: 0.5em 1em; align-items: center; margin: 0.7em 0; }
    button, select { font: inherit; color: inherit; background: #2a2a34; border: 1px solid #4a4a58; border-radius: 4px; padding: 0.2em 0.6em; }
    canvas { display: block; width: 100%; }
    #set { border-radius: 4px; cursor: grab; touch-action: none; }
    #set:active { cursor: grabbing; }
    #scale { height: 12px; margin-top: 0.8em; border-radius: 2px; }
    #ticks { display: flex; justify-content: space-between; font-size: 0.8em; color: #b4b4c0; font-variant-numeric: tabular-nums; }
    #status, #point { font-size: 0.9em; margin-top: 0.6em; color: #b4b4c0; min-height: 1.3em; font-variant-numeric: tabular-nums; }
  </style>
</head>
<body>
  <h1>The Mandelbrot set, in Julia on four threads</h1>
  <canvas id="set" width="960" height="600" tabindex="0" aria-label="Heat map of the Mandelbrot set. The keys plus and minus zoom, and the arrows move."></canvas>
  <canvas id="scale" width="256" height="1"></canvas>
  <div id="ticks"><span></span><span></span><span></span><span></span><span></span></div>
  <div id="controls">
    <span><button id="in" aria-label="Zoom in">+</button> <button id="out" aria-label="Zoom out">−</button></span>
    <label>Place <select id="place"></select></label>
    <label>Colours <select id="palette"></select></label>
    <label><input type="checkbox" id="threads" checked> four threads</label>
  </div>
  <div id="status">loading the library...</div>
  <div id="point"></div>
  <script type="module" src="main.js"></script>
</body>
</html>
"""
write(joinpath(SITE, "index.html"), INDEX_HTML)

# ### The JavaScript
#
# In the order of the file:
#
# 1. `isolated` registers the service worker above if the page is not isolated yet. Nothing else runs until it is.
# 2. `view` is what is looked at: the point in the middle, and the distance between two pixels. `render` asks Julia for its counts with `julia.latest`, which makes one call at a time and, of those
#    that are asked for meanwhile, only the last: the wheel turns faster than pictures are made.
# 3. `preview` draws the last picture moved and scaled to the new view, at once, so that the page follows the pointer while Julia computes the sharp one.
# 4. `paint` turns counts into colours. The counts of a picture can lie anywhere (all between 900 and 950, say), so the colours are shared out by rank: each colour covers as
#    many pixels as any other, and there is contrast at every zoom. The scale below the picture says which counts they stand for. The set itself is black (and the two dark palettes begin a little above it).
# 5. The rest is the pointer, the wheel, the keys and the menus. Numbers of 64 bits run out at a magnification of about 10¹³, where zooming stops.

const MAIN_JS = raw"""
import { Julia } from './mandelbrot.worker.mjs';

const element = (id) => document.getElementById(id);
const canvas = element('set'), { width, height } = canvas;
const context = canvas.getContext('2d');
const fail = (e) => { element('status').textContent = 'ERROR: ' + e.message; };

// 1. shared memory
const isolated = async () => {
  if (crossOriginIsolated) return sessionStorage.removeItem('reloaded');
  if (!navigator.serviceWorker) throw new Error('threads need a page on localhost or https');
  if (sessionStorage.getItem('reloaded')) throw new Error('this browser does not isolate the page, which threads need');
  await navigator.serviceWorker.register('isolate.js');
  await navigator.serviceWorker.ready;
  sessionStorage.setItem('reloaded', 'yes');
  location.reload();
  await new Promise(() => {});   // (until the page is gone)
};

// 2. the view, and its counts from Julia
const WHOLE = 3.6 / width, DEEPEST = WHOLE / 1e13;
const places = {
  'the whole set': [-0.65, 0, 1],
  'seahorse valley': [-0.7453, 0.1127, 300],
  'elephant valley': [0.2855, 0.0105, 120],
  'a small copy': [-1.7687, 0.0017, 250],
  'spirals': [-1.2223015, 0.131469775, 5000],
};
const view = { x: 0, y: 0, step: WHOLE };
let julia, shown = null, counts = new Float32Array(width * height);

const render = async () => {
  const { x, y, step } = view;
  const maxit = Math.round(300 + 150 * Math.log2(WHOLE / step + 1));
  const name = element('threads').checked ? 'render_threads_' : 'render_';
  const next = new Float32Array(width * height);
  try {
    const { superseded, seconds } = await julia.latest(name, next, width, height, x, y, step, maxit);
    if (superseded) return;
    counts = next;
    shown = { x, y, step };
    paint();
    const threads = name === 'render_' ? 'one thread' : 'four threads';
    element('status').textContent = `magnified ${Number((WHOLE / step).toPrecision(3)).toLocaleString('en')} times, up to ${maxit} steps for each point, in ${(1000 * seconds).toFixed(0)} ms on ${threads}`;
  } catch (e) { fail(e); }
};

// 3. what the last picture shows of the view
const picture = new OffscreenCanvas(width, height);
const preview = () => {
  context.fillStyle = '#000';
  context.fillRect(0, 0, width, height);
  if (!shown) return;
  const scale = shown.step / view.step;
  const left = width / 2 + (shown.x - view.x) / view.step - scale * width / 2;
  const top = height / 2 - (shown.y - view.y) / view.step - scale * height / 2;
  context.drawImage(picture, left, top, scale * width, scale * height);
};

// 4. the colours
const palettes = {
  inferno: ['1b0c41', '4a0c6b', '781c6d', 'a52c60', 'cf4446', 'ed6925', 'fb9b06', 'f7d13d', 'fcffa4'],
  magma: ['180f3d', '440f76', '721f81', '9e2f7f', 'cd4071', 'f1605d', 'fd9668', 'feca8d', 'fcfdbf'],
  viridis: ['440154', '482878', '3e4989', '31688e', '26828e', '1f9e89', '35b779', '6ece58', 'b5de2b', 'fde725'],
};
const ramp = (name) => {
  const stops = palettes[name].map((hex) => [0, 2, 4].map((i) => parseInt(hex.slice(i, i + 2), 16)));
  const colours = new Uint8ClampedArray(256 * 4);
  for (let i = 0; i < 256; i++) {
    const at = i / 255 * (stops.length - 1), low = Math.min(Math.floor(at), stops.length - 2);
    for (let c = 0; c < 3; c++) colours[4 * i + c] = stops[low][c] + (at - low) * (stops[low + 1][c] - stops[low][c]);
    colours[4 * i + 3] = 255;
  }
  return colours;
};

const paint = () => {
  const colours = ramp(element('palette').value);
  element('scale').getContext('2d').putImageData(new ImageData(colours, 256, 1), 0, 0);
  const sorted = counts.filter((n) => n >= 0).sort();
  const at = (share) => sorted[Math.min(Math.floor(share * sorted.length), sorted.length - 1)];
  const limits = Float32Array.from({ length: 255 }, (_, i) => at((i + 1) / 256));
  const image = new ImageData(width, height);
  const pixels = new Uint32Array(image.data.buffer), colour = new Uint32Array(colours.buffer);
  const black = new Uint32Array(Uint8Array.of(0, 0, 0, 255).buffer)[0];
  for (let i = 0; i < counts.length; i++) {
    const n = counts[i];
    if (n < 0) { pixels[i] = black; continue; }
    let low = 0, high = 255;                    // how many of the limits are below n
    while (low < high) { const middle = (low + high) >> 1; if (limits[middle] < n) low = middle + 1; else high = middle; }
    pixels[i] = colour[low];
  }
  picture.getContext('2d').putImageData(image, 0, 0);
  const ticks = element('ticks').children;
  for (let i = 0; i < ticks.length; i++) ticks[i].textContent = sorted.length ? at(i / (ticks.length - 1)).toFixed(1) + (i === 0 ? ' steps' : '') : '';
  preview();
};

// 5. the controls
const change = () => { preview(); render(); };
const pixel = (event) => {
  const box = canvas.getBoundingClientRect();
  return [(event.clientX - box.left) / box.width * width, (event.clientY - box.top) / box.height * height];
};
const zoom = (factor, px = width / 2, py = height / 2) => {   // the point under the pixel stays where it is
  const step = Math.min(Math.max(view.step / factor, DEEPEST), 2 * WHOLE);
  view.x += (px - width / 2) * (view.step - step);
  view.y -= (py - height / 2) * (view.step - step);
  view.step = step;
  change();
};
const move = (dx, dy) => { view.x -= dx * view.step; view.y += dy * view.step; change(); };

canvas.addEventListener('wheel', (event) => {
  event.preventDefault();
  const pixels = event.deltaY * (event.deltaMode === 1 ? 16 : 1);
  zoom(2 ** (-Math.max(-150, Math.min(150, pixels)) / 200), ...pixel(event));
}, { passive: false });
canvas.ondblclick = (event) => zoom(3, ...pixel(event));
let from = null;
canvas.onpointerdown = (event) => { from = pixel(event); canvas.setPointerCapture(event.pointerId); };
canvas.onpointerup = canvas.onpointercancel = () => { from = null; };
canvas.onpointermove = (event) => {
  const [px, py] = pixel(event);
  if (from) { move(px - from[0], py - from[1]); from = [px, py]; }
  const n = counts[Math.min(height - 1, Math.max(0, Math.floor(py))) * width + Math.min(width - 1, Math.max(0, Math.floor(px)))];
  const digits = Math.min(16, Math.max(4, Math.ceil(-Math.log10(view.step)) + 1));
  const re = view.x + (px - width / 2) * view.step, im = view.y - (py - height / 2) * view.step;
  element('point').textContent = `c = ${re.toFixed(digits)} ${im < 0 ? '−' : '+'} ${Math.abs(im).toFixed(digits)}i: ${n < 0 ? 'in the set, or close to it' : `${n.toFixed(1)} steps`}`;
};
canvas.onkeydown = (event) => {
  const action = { '+': () => zoom(1.5), '=': () => zoom(1.5), '-': () => zoom(1 / 1.5), ArrowLeft: () => move(60, 0), ArrowRight: () => move(-60, 0), ArrowUp: () => move(0, 60), ArrowDown: () => move(0, -60) }[event.key];
  if (action) { event.preventDefault(); action(); }
};
element('in').onclick = () => zoom(2);
element('out').onclick = () => zoom(0.5);
element('threads').onchange = render;
element('palette').append(...Object.keys(palettes).map((name) => new Option(name)));
element('palette').onchange = paint;
element('place').append(...Object.keys(places).map((name) => new Option(name)));
const visit = () => {
  const [x, y, magnification] = places[element('place').value];
  Object.assign(view, { x, y, step: WHOLE / magnification });
  change();
};
element('place').onchange = visit;

try {
  await isolated();
  julia = new Julia({}, { keep: true });
  visit();
} catch (e) { fail(e); }
"""
write(joinpath(SITE, "main.js"), MAIN_JS)
println("wrote ", SITE)
