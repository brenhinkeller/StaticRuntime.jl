# A page made with Bonito whose sliders call Julia that was compiled to WebAssembly: no Julia runs behind the page.
#
#   julia --project=. -e 'using Pkg; Pkg.instantiate()'     (once: the `Project.toml` here has Bonito and the StaticRuntime of this repository)
#   julia --project=. build.jl
#   cd site && python3 -m http.server   and open http://localhost:8000 in Firefox 134 or Chrome 133 or later
#
# What happens: `compile_shlib` makes `wave.wasm`, the file `wave.browser.mjs` that loads it, and `wave.worker.mjs`, which runs it in a Web Worker and is
# the client that the page has of it. `export_static` writes the page, and the three files go next to `index.html`, as the page looks for them by their names.
using StaticRuntime, Bonito

include("wave.jl")

const SITE = joinpath(@__DIR__, "site")
mkpath(SITE)
library = mktempdir()
compile_shlib(Wave.SIGNATURES, library, "wave"; target = "wasm64-unknown-unknown")

app = App(title = "Compiled Julia in a static page") do session
    frequency = Bonito.Slider(1:0.5:20, value = 5.0)
    damping = Bonito.Slider(0:0.25:10, value = 2.0)
    canvas = Bonito.DOM.canvas(width = 640, height = 240, style = "border:1px solid #888; display:block")
    status = Bonito.DOM.div("loading the library...")
    page = Bonito.DOM.div(
        Bonito.DOM.div("frequency ", frequency), Bonito.DOM.div("damping ", damping), canvas, status;
        style = "font-family: sans-serif; padding: 1em",
    )
    # (`onload` is what runs JavaScript on the page in a static export: a `js"..."` that is only a child of the page is not run)
    Bonito.onload(session, page, js"""function (page) {
        (async () => {
            const status = $(status);
            try {
                const { Julia } = await import(new URL('./wave.worker.mjs', document.baseURI).href);
                // (one library for every call, in a worker: the page does not wait for it)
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
                // (one call at a time, and only the last of the values that came while it ran is used next: `samples` is written when a call is done)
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

export_static(joinpath(SITE, "index.html"), app)
for file in ("wave.browser.mjs", "wave.worker.mjs", "wave.wasm")
    cp(joinpath(library, file), joinpath(SITE, file); force = true)
end
println("wrote ", SITE)
