# Examples

Each folder has its own environment (with the StaticRuntime of this repository), a `README.md`, and a `build.jl`.

| folder | what it shows |
|---|---|
| [`executable`](executable) | a word count, compiled to an executable that needs no Julia |
| [`library`](library) | functions compiled to a shared library that C, Python (NumPy), Julia (`ccall`) or a compiled program can use |
| [`web`](web) | a page of plain HTML and JavaScript (no Bonito) that calls Julia compiled to WebAssembly, and a TypeScript script that uses the generated types |
| [`bonito`](bonito) | a Bonito page whose sliders call Julia compiled to WebAssembly, in a static page |
| [`sciml`](sciml) | OrdinaryDiffEq compiled to WebAssembly and called by a Bonito page; the same solver as a terminal program on four threads |
| [`threads`](threads) | `Threads.@spawn` on one and four threads of a compiled program |
| [`web_threads`](web_threads) | a page with a Mandelbrot set to zoom into, computed by Julia on four threads (Web Workers that share a memory) |
| [`mpi`](mpi) | an MPI.jl program, compiled and run on four processes |
