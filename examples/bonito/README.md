# Compiled Julia in a static Bonito page

[Bonito](https://github.com/SimonDanisch/Bonito.jl) makes the page and its sliders (Observables); the function they call,
`Wave.wave!` in `wave.jl`, was compiled to WebAssembly by `compile_shlib`, so the exported page needs no Julia server.

    julia --project=. build.jl
    cd site && python3 -m http.server

Then open <http://localhost:8000>. The library needs `memory64`: Firefox 134 or Chrome 133 or later (not Safari yet).

Notes:

* The two files that `compile_shlib` makes for a page, `wave.wasm` and `wave.browser.mjs`, are served next to `index.html`.
* The call runs on the page's main thread, which is fine for one that takes milliseconds. For a longer one, `wave.worker.mjs` (made
  with the library) runs it in a Web Worker, but its client returns what a function returns, not the arrays that it fills, so a
  function that should give an array to a worker has to return it another way for now.
* In a static export only `Bonito.onload` runs JavaScript on the page: a `js"..."` that is just a child of the page is not run.
* What a page sends to Julia through Bonito's connection (`on(observable)` in Julia) needs a server and does not work in a static
  export. Here the sliders are handled in JavaScript, by the compiled library.
