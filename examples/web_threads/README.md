# Threads in a web page

A Mandelbrot set to zoom into: a heat map computed by Julia (`mandelbrot.jl`), compiled to WebAssembly, on four threads (`Threads.@spawn`, on Web Workers that share
a memory), in a page of plain HTML and JavaScript.

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once: this folder has its own environment (the StaticRuntime of this repository)
    julia --project=. build.jl
    cd site && python3 -m http.server

Then open <http://localhost:8000>: the wheel zooms, dragging moves, and a double click zooms in. A box switches the threads off, to compare the times.

It needs `memory64` (Firefox 134 or Chrome 133 or later, not Safari yet), and a page with shared memory has to be isolated from other origins, which takes two
headers. `isolate.js`, a service worker, adds them, so that any server will do. That works on `localhost` and over `https`.
