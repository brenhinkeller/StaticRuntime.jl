# Compiled Julia in a plain web page

The Game of Life, with the rules in Julia (`life.jl`) compiled to WebAssembly, and a page of plain HTML and JavaScript (no framework, and no Julia server) that calls them.
`check.ts` is the same library used from TypeScript, with the types that StaticRuntime writes for it.

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once: this folder has its own environment (the StaticRuntime of this repository)
    julia --project=. build.jl
    cd site && python3 -m http.server

Then open <http://localhost:8000>. The library needs `memory64`: Firefox 134 or Chrome 133 or later (not Safari yet).
With Node.js 24 or later, `node check.ts site/life.mjs` runs the TypeScript (which Node runs by removing the types).
