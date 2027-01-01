# Worked examples

Programs and pages that show what can be compiled, explained one block at a time. Each has a folder in
[`examples/`](https://github.com/brenhinkeller/StaticRuntime.jl/tree/main/examples) with its own environment, so that it can be run as it
is: the pages below are made from the source files, and what is said about a block is in the comments above it.

| example | what it shows |
|:--------|:--------------|
| [A page with compiled Julia](examples/bonito.md) | A page made with Bonito whose sliders call a function compiled to WebAssembly, with no Julia behind the page. |
| [SciML in a page](examples/sciml.md) | OrdinaryDiffEq's solver compiled to WebAssembly: the Lorenz attractor, solved again at each move of a slider. |
| [SciML on four threads](examples/sciml_native.md) | The same solver as an executable that plots in the terminal and solves an ensemble on four threads. |
| [Threads](examples/threads.md) | `Threads.@spawn` in a compiled program, on one thread and on four. |
| [MPI](examples/mpi.md) | An MPI.jl program, compiled, run on four processes with `mpiexec`. |

```@raw html
<p>The two pages that the examples for WebAssembly make, as they are built with this manual:
<a href="live/bonito/index.html">the wave</a> and <a href="live/sciml/index.html">the Lorenz system</a>.</p>
```

The pages for WebAssembly need a browser with `memory64`: Firefox 134 or Chrome 133 or later (not Safari yet). They are built by the
continuous integration with the rest of the manual, and the links to them work in the manual as it is published. In a manual that is made on a machine of
someone (`julia --project=docs docs/make.jl`), they are built only with `DOCS_EXAMPLES=true`.

To run an example, take its folder, and

```sh
cd examples/sciml
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=. build.jl
```
