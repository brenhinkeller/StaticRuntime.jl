# ## The page
#
# `build.jl` compiles the library, builds the page, and writes both to a folder, `site/`, that is served as it is.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once: Bonito, and the StaticRuntime of this repository
# julia --project=. build.jl
# cd site && python3 -m http.server                      # then open http://localhost:8000
# ```
#
# It needs a browser with `memory64`, which is Firefox 134 or Chrome 133 or later (not Safari yet).
#
#md # ```@raw html
#md # <p><strong><a href="../../live/bonito/index.html">Open the page</a></strong>, as this documentation builds it (the function runs in your browser).</p>
#md # ```
#
# ### Compiling the library
#
# `compile_shlib(SIGNATURES, dir, "wave"; target = "wasm64-unknown-unknown")` makes three files in `dir`
# that a page needs:
#
# * `wave.wasm`, the WebAssembly module with the compiled function and the runtime that it needs (a few hundred kilobytes at most),
# * `wave.browser.mjs`, a JavaScript module that loads it on the main thread of a page,
# * `wave.worker.mjs`, a module that runs it in a Web Worker and gives the page a client with the functions of the library. The page
#   does not wait for a call, and a long call does not freeze it. This is the one this page uses.
#
# (It also writes `.d.mts` files with the TypeScript types of the functions, and a `package.json`, for a page that is built with a bundler.)

using StaticRuntime, Bonito

include("wave.jl")

const SITE = joinpath(@__DIR__, "site")
mkpath(SITE)
library = mktempdir()
compile_shlib(Wave.SIGNATURES, library, "wave"; target = "wasm64-unknown-unknown")

# ### The page
#
# `App` is Bonito's description of a page, and the function that is given to it makes it. Here it has two sliders (`Bonito.Slider`,
# each with an Observable of its value), a `canvas` to draw on, and a line of text for the status.
#
# Bonito can run Julia when a slider moves (`on(slider.value) do ...`), but a static page has no Julia server to run it. What a
# static page can do is run JavaScript, and `Bonito.onload(session, page, js"...")` is how: the function in it runs when the page has loaded. (A `js"..."`
# that is only a child of the page is not run in a static export.) `$(canvas)` and `$(frequency.value)` in the JavaScript are
# Bonito's interpolation: they become the element and the Observable of the page.
#
# The JavaScript does four things:
#
# 1. It imports `wave.worker.mjs`, next to the page, and makes the client, `new Julia({}, { keep: true })`: the worker and the library are
#    started once, and kept for all the calls.
# 2. `render` draws the samples on the canvas, and says in the status how long the call took (`seconds` is measured in the worker).
# 3. `request(f, d)` calls the library: `await julia.wave_(samples, n, f, d)`. (`wave!` is `wave_` in JavaScript, as `!` is not allowed in a name.)
#    The typed array `samples` is copied to the worker and back, and **is filled when the promise resolves**.
# 4. It makes one call at a time: a slider can move faster than a call runs, so only the last value that came while one was running is
#    used for the next. Then it calls once, and connects the sliders: `frequency.on((v) => request(v, damping.value))`.

app = App(title = "Compiled Julia in a static page") do session
    frequency = Bonito.Slider(1:0.5:20, value = 5.0)
    damping = Bonito.Slider(0:0.25:10, value = 2.0)
    canvas = Bonito.DOM.canvas(width = 640, height = 240, style = "border:1px solid #888; display:block")
    status = Bonito.DOM.div("loading the library...")
    page = Bonito.DOM.div(
        Bonito.DOM.div("frequency ", frequency), Bonito.DOM.div("damping ", damping), canvas, status;
        style = "font-family: sans-serif; padding: 1em",
    )
    Bonito.onload(session, page, js"""function (page) {
        (async () => {
            const status = $(status);
            try {
                const { Julia } = await import(new URL('./wave.worker.mjs', document.baseURI).href);
                const julia = new Julia({}, { keep: true });
                const canvas = $(canvas);
                const ctx = canvas.getContext('2d');
                const n = 640;
                const samples = new Float64Array(n);
                const render = (f, d, seconds) => {
                    ctx.clearRect(0, 0, canvas.width, canvas.height);
                    ctx.beginPath();
                    for (let i = 0; i < n; i++) {
                        const y = canvas.height / 2 * (1 - samples[i]);
                        i === 0 ? ctx.moveTo(i, y) : ctx.lineTo(i, y);
                    }
                    ctx.stroke();
                    status.textContent = "wave_(" + f + ", " + d + ") ran in WebAssembly, in a worker, in " + (1000 * seconds).toFixed(2) + " ms";
                };
                let running = false, latest = null;
                const request = async (f, d) => {
                    latest = [f, d];
                    if (running) return;
                    running = true;
                    try {
                        while (latest !== null) {
                            const [f, d] = latest;
                            latest = null;
                            const { seconds } = await julia.wave_(samples, n, f, d);
                            render(f, d, seconds);
                        }
                    } catch (e) {
                        status.textContent = "ERROR: " + e;
                    }
                    running = false;
                };
                const frequency = $(frequency.value);
                const damping = $(damping.value);
                request(frequency.value, damping.value);
                frequency.on((v) => request(v, damping.value));
                damping.on((v) => request(frequency.value, v));
            } catch (e) {
                status.textContent = "ERROR: " + e;
            }
        })();
    }""")
    return page
end

# ### Writing the site
#
# `export_static` writes `index.html` (with Bonito's JavaScript and the page's data in it), and the three files of the library
# are copied next to it, because the page looks for `wave.worker.mjs` by that name. The folder `site/` is the page: copy
# it to any web server. The library is a file like an image, and the browser runs it.

export_static(joinpath(SITE, "index.html"), app)
for file in ("wave.browser.mjs", "wave.worker.mjs", "wave.wasm")
    cp(joinpath(library, file), joinpath(SITE, file); force = true)
end
println("wrote ", SITE)

# ### Notes
#
# * What the page sends to Julia through Bonito's connection (`on(observable)` in Julia) needs a server and does not work in a static
#   export. Here the sliders are handled in JavaScript, by the compiled library.
# * To call the library on the main thread instead, import `load` from `wave.browser.mjs`:
#   `const wave = await load('wave.wasm'); wave.wave_(samples, n, f, d)`. The call then blocks the page while it runs, and returns at once.
