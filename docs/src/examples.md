# Worked examples

Programs and pages that show what can be compiled, explained one block at a time. Each has a folder in
[`examples/`](https://github.com/brenhinkeller/StaticRuntime.jl/tree/main/examples) with its own environment, so that it can be run as it
is: the pages below are made from the source files, and what is said about a block is in the comments above it.

Programs and libraries for the machine that compiles them come first, then pages for a browser (starting with one of plain HTML and JavaScript, then the same
with Bonito, then a larger program, the solvers of SciML), and then programs that use several threads or processes.

| example | what it shows |
|:--------|:--------------|
| [A first executable](examples/executable.md) | A word count: ordinary Julia (a `Dict`, strings, sorting) compiled to an executable that needs no Julia. |
| [A shared library](examples/library.md) | Functions compiled to a library that C, Python (on NumPy arrays) or anything else that calls C functions can load, and a compiled program linked with it. |
| [Plain JavaScript and TypeScript](examples/web.md) | The Game of Life: rules in Julia compiled to WebAssembly, a page of plain HTML and JavaScript, and a TypeScript script that uses the generated types. |
| [Bonito](examples/bonito.md) | A page made with Bonito whose sliders call a function compiled to WebAssembly, with no Julia behind the page. |
| [SciML in a page](examples/sciml.md) | OrdinaryDiffEq's solver compiled to WebAssembly: the Lorenz attractor, solved again at each move of a slider. |
| [Threads](examples/threads.md) | `Threads.@spawn` in a compiled program, on one thread and on four. |
| [Threads in a page](examples/web_threads.md) | A Mandelbrot set to zoom into: a heat map computed by `Threads.@spawn` tasks on four Web Workers that share a memory. |
| [SciML on four threads](examples/sciml_native.md) | The solver of the page before as an executable that plots in the terminal and solves an ensemble on four threads. |
| [MPI](examples/mpi.md) | An MPI.jl program, compiled, run on four processes with `mpiexec`. |

```@raw html
<p>The pages that the examples for WebAssembly make, as they are built with this manual:
<a href="../live/web/index.html">the Game of Life</a>, <a href="../live/bonito/index.html">the wave</a>, <a href="../live/sciml/index.html">the Lorenz system</a> and <a href="../live/web_threads/index.html">the Mandelbrot set</a>.</p>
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
