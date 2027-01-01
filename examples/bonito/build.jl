# A page made with Bonito whose sliders call Julia that was compiled to WebAssembly: no Julia runs behind the page.
#
#   julia --project=. build.jl        (an environment with StaticRuntime and Bonito)
#   cd site && python3 -m http.server   and open http://localhost:8000 in Firefox 134 or Chrome 133 or later
#
# What happens: `compile_shlib` makes `wave.wasm` and the file `wave.browser.mjs` that loads it, `export_static` writes the page, and the page
# imports `wave.browser.mjs` when it loads. The two files go next to `index.html`, as the page looks for them by their names.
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
                const { load } = await import(new URL('./wave.browser.mjs', document.baseURI).href);
                const wave = await load(new URL('./wave.wasm', document.baseURI).href);
                const canvas = $(canvas);
                const ctx = canvas.getContext('2d');
                const n = 640;
                const samples = new Float64Array(n);
                // (a typed array that is given to a function of the library is filled by it)
                const draw = (f, d) => {
                    const t0 = performance.now();
                    wave.wave_(samples, n, f, d);
                    const ms = performance.now() - t0;
                    ctx.clearRect(0, 0, canvas.width, canvas.height);
                    ctx.beginPath();
                    for (let i = 0; i < n; i++) {
                        const y = canvas.height / 2 * (1 - samples[i]);
                        i === 0 ? ctx.moveTo(i, y) : ctx.lineTo(i, y);
                    }
                    ctx.stroke();
                    status.textContent = "wave_(" + f + ", " + d + ") ran in WebAssembly in " + ms.toFixed(2) + " ms";
                };
                const frequency = $(frequency.value);
                const damping = $(damping.value);
                draw(frequency.value, damping.value);
                frequency.on((v) => draw(v, damping.value));
                damping.on((v) => draw(frequency.value, v));
            } catch (e) {
                status.textContent = "ERROR: " + e;
            }
        })();
    }""")
    return page
end

export_static(joinpath(SITE, "index.html"), app)
for file in ("wave.browser.mjs", "wave.wasm")
    cp(joinpath(library, file), joinpath(SITE, file); force = true)
end
println("wrote ", SITE)
