# Examples

Each folder has its own environment (with the StaticRuntime of this repository), a `README.md`, and a `build.jl`.

| folder | what it shows |
|---|---|
| [`bonito`](bonito) | a Bonito page whose sliders call Julia compiled to WebAssembly, in a static page |
| [`sciml`](sciml) | OrdinaryDiffEq compiled to WebAssembly and called by a Bonito page; the same solver as a terminal program on four threads |
| [`threads`](threads) | `Threads.@spawn` on one and four threads of a compiled program |
| [`mpi`](mpi) | an MPI.jl program, compiled and run on four processes |
