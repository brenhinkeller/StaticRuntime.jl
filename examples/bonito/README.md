# Compiled Julia in a static Bonito page

[Bonito](https://github.com/SimonDanisch/Bonito.jl) makes the page and its sliders (Observables); the function they call,
`Wave.wave!` in `wave.jl`, was compiled to WebAssembly by `compile_shlib`, so the exported page needs no Julia server.

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once: this folder has its own environment (Bonito, and the StaticRuntime of this repository)
    julia --project=. build.jl
    cd site && python3 -m http.server

Then open <http://localhost:8000>. The library needs `memory64`: Firefox 134 or Chrome 133 or later (not Safari yet).

Notes:

* The three files that `compile_shlib` makes for a page, `wave.wasm`, `wave.browser.mjs` and `wave.worker.mjs`, are served next to `index.html`.
* The call runs in a Web Worker (`wave.worker.mjs`, which `compile_shlib` writes with the library), so the page does not wait for it,
  and `await julia.wave_(samples, n, f, d)` writes what the function fills into `samples` when the promise is resolved. The page
  runs one call at a time, and when the sliders move faster than that, only the last value is used next. (To call the library on the
  main thread instead, import `load` from `wave.browser.mjs`: `const wave = await load('wave.wasm'); wave.wave_(samples, n, f, d)`.)
* In a static export only `Bonito.onload` runs JavaScript on the page: a `js"..."` that is just a child of the page is not run.
* What a page sends to Julia through Bonito's connection (`on(observable)` in Julia) needs a server and does not work in a static
  export. Here the sliders are handled in JavaScript, by the compiled library.
