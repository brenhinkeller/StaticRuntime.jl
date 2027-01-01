# ## The page
#
# `build.jl` compiles the library, makes the page, and writes both to a folder that is served as it is. It is the page of the
# [Bonito example](bonito.md) with three sliders, and a picture of the attractor.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once
# julia --project=. build.jl
# cd site && python3 -m http.server                      # then open http://localhost:8000
# ```
#
# (Firefox 134 or Chrome 133 or later, for `memory64`.) The files of the page, as this documentation builds them, are served with it:
#md # ```@raw html
#md # <p><strong><a href="../../live/sciml/index.html">Open the page</a></strong> (the solver runs in your browser).</p>
#md # ```
#
# ### Compiling
#
# Compiling the library takes about fifteen seconds and makes a `lorenz.wasm` of 460 kB that has the solver in it. The
# page gets the library in the same three files as before (`.wasm`, `.browser.mjs` and `.worker.mjs`).

using StaticRuntime, Bonito

include("lorenz.jl")

const SITE = joinpath(@__DIR__, "site")
mkpath(SITE)
library = mktempdir()
compile_shlib(Lorenz.SIGNATURES, library, "lorenz"; target = "wasm64-unknown-unknown")

# ### The page itself
#
# Three sliders (ρ, σ and β: the default is the famous `ρ = 28`, with `σ = 10` and `β = 8/3`), a canvas and a line for the status, as before.
# The JavaScript (in `Bonito.onload`, which is what runs in a static page) imports the worker client, and then:
#
# * calls `julia.solve_lorenz_(points, n, s, r, b, tmax)` with a `Float64Array` of `3n` numbers. The call runs the solver in the worker, in
#   WebAssembly, and the array is filled when it is done. The result is the number of steps, and the time that the call took.
# * `render` draws the x of each point against its z, as a line of short pieces whose colour goes from blue to red with the time, so that
#   the two lobes of the butterfly, and the way that the curve goes from one to the other, can be seen.
# * each slider asks for a new solution, one at a time, as in the last page: while a call runs only the latest values that came are kept.
#
# Try ρ below 24.74 (with `σ = 10` and `β = 8/3` the curve then settles to a point at the centre of a lobe) and above it (it wanders for ever).

app = App(title = "SciML, compiled to WebAssembly") do session
    rho = Bonito.Slider(0:0.5:50, value = 28.0)
    sigma = Bonito.Slider(1:0.5:20, value = 10.0)
    beta = Bonito.Slider(0.5:0.25:6, value = 8 / 3)
    canvas = Bonito.DOM.canvas(width = 640, height = 480, style = "border:1px solid #888; display:block")
    status = Bonito.DOM.div("loading the solver...")
    page = Bonito.DOM.div(
        Bonito.DOM.h3("The Lorenz system, solved by Tsit5 in your browser"),
        Bonito.DOM.div("ρ ", rho), Bonito.DOM.div("σ ", sigma), Bonito.DOM.div("β ", beta), canvas, status;
        style = "font-family: sans-serif; padding: 1em",
    )
    Bonito.onload(session, page, js"""function (page) {
        (async () => {
            const status = $(status);
            try {
                const { Julia } = await import(new URL('./lorenz.worker.mjs', document.baseURI).href);
                const julia = new Julia({}, { keep: true });
                const canvas = $(canvas);
                const ctx = canvas.getContext('2d');
                const n = 4000, tmax = 40;
                const points = new Float64Array(3 * n);
                const render = (steps, seconds) => {
                    ctx.clearRect(0, 0, canvas.width, canvas.height);
                    // x against z, coloured by the time (the solution is the same for a slider that is still)
                    for (let i = 1; i < n; i++) {
                        const x0 = points[3 * i - 3], z0 = points[3 * i - 1], x1 = points[3 * i], z1 = points[3 * i + 2];
                        ctx.strokeStyle = 'hsl(' + (240 - 240 * i / n) + ', 80%, 45%)';
                        ctx.beginPath();
                        ctx.moveTo(320 + 11 * x0, 460 - 9 * z0);
                        ctx.lineTo(320 + 11 * x1, 460 - 9 * z1);
                        ctx.stroke();
                    }
                    status.textContent = steps + " steps of the solver, " + n + " points, in WebAssembly, in a worker: " + (1000 * seconds).toFixed(1) + " ms";
                };
                let running = false, latest = null;
                const request = async (s, r, b) => {
                    latest = [s, r, b];
                    if (running) return;
                    running = true;
                    try {
                        while (latest !== null) {
                            const [s, r, b] = latest;
                            latest = null;
                            const { value, seconds } = await julia.solve_lorenz_(points, n, s, r, b, tmax);
                            render(value, seconds);
                        }
                    } catch (e) {
                        status.textContent = "ERROR: " + e;
                    }
                    running = false;
                };
                const sigma = $(sigma.value), rho = $(rho.value), beta = $(beta.value);
                request(sigma.value, rho.value, beta.value);
                sigma.on((v) => request(v, rho.value, beta.value));
                rho.on((v) => request(sigma.value, v, beta.value));
                beta.on((v) => request(sigma.value, rho.value, v));
            } catch (e) {
                status.textContent = "ERROR: " + e;
            }
        })();
    }""")
    return page
end

# ### Writing the site

export_static(joinpath(SITE, "index.html"), app)
for file in ("lorenz.browser.mjs", "lorenz.worker.mjs", "lorenz.wasm")
    cp(joinpath(library, file), joinpath(SITE, file); force = true)
end
println("wrote ", SITE)
