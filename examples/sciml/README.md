# SciML, compiled

The Lorenz system, solved with [OrdinaryDiffEq](https://github.com/SciML/OrdinaryDiffEq.jl)'s `Tsit5` (an adaptive Runge-Kutta
method) after it has been compiled by StaticRuntime. There are two programs, and both start with

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once: this folder has its own environment

## In a page (`build.jl`)

`Lorenz.solve_lorenz!` (`lorenz.jl`) is compiled to WebAssembly (about 460 kB, the solver included), and a
[Bonito](https://github.com/SimonDanisch/Bonito.jl) page calls it from a Web Worker every time a slider (ρ, σ, β) moves. The
page is static: no Julia runs behind it.

    julia --project=. build.jl
    cd site && python3 -m http.server

Open <http://localhost:8000> in Firefox 134 or Chrome 133 or later (`memory64`; not Safari yet). A solution of 40 time units
(about 4500 steps, 4000 points) takes a few milliseconds, so the attractor follows the sliders. (The Lorenz system is
chaotic: the end of the curve is not the same, to the last digits, in every engine that runs it.)

## As a program (`native.jl`)

    julia --project=. native.jl

Compiles an executable of 0.8 MB with `nthreads = 4` that plots the attractor in the terminal with UnicodePlots, and then
solves the system for sixteen values of ρ, one task for each, on the four threads, and plots how many steps each needed.

`lorenz_plot.jl` is the short program of the README of this repository (the attractor alone, in the terminal), which the tests compile and check.
