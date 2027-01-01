# # SciML as a program: an ensemble on four threads
#
# The solver of [the page](sciml.md) as an executable: it plots the Lorenz attractor in the terminal, and then solves the
# system for sixteen values of ρ at once, one task for each, on four threads, and plots how many steps each needed. The
# executable is 0.8 MB, solver, plotting and threads included, and needs no Julia to run.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once
# julia --project=. native.jl
# ```
#
# (`lorenz_plot.jl` in the same folder is the smallest version: the attractor alone, as on the home page of this manual.)
#
# ## The system and the solution
#
# `solve_for(ρ)` is the function of the page, with the output as a `solution` of SciML and not a pointer. `saveat = 0.01` gives a point every
# 0.01 time units, to draw.

using StaticRuntime, SciMLBase, OrdinaryDiffEqTsit5, StaticArrays, UnicodePlots

lorenz(u, p, t) = SVector(p[1] * (u[2] - u[1]), u[1] * (p[2] - u[3]) - u[2], u[1] * u[2] - p[3] * u[3])

function solve_for(ρ::Float64)
    problem = ODEProblem{false, SciMLBase.FullSpecialize}(lorenz, SVector(1.0, 0.0, 0.0), (0.0, 30.0), SVector(10.0, ρ, 8 / 3))
    return solve(problem, Tsit5(); saveat = 0.01, reltol = 1e-8, abstol = 1e-8)
end

# ## The program
#
# `main` takes ρ from the command line (`./lorenz 15`: the default is 28), solves, and draws the attractor with
# `lineplot` of [UnicodePlots.jl](https://github.com/JuliaPlots/UnicodePlots.jl), which writes it with Braille characters. UnicodePlots is compiled
# like any other package, and its plots work in a compiled program.
#
# Then the ensemble. Each value of ρ is independent of the others, so it is a task (`Threads.@spawn`) and the tasks are shared
# between the threads of the program. `fetch` waits for a task and gives the number of steps that it took (asserted as an `Int`, as
# the type of a `fetch` is not known), and `barplot` draws them. Lorenz's system gets harder to solve as ρ grows, and the bars show it.

function main(args::Vector{String})
    ρ = length(args) > 0 ? parse(Float64, args[1]) : 28.0
    solution = solve_for(ρ)
    x = [u[1] for u in solution.u]
    z = [u[3] for u in solution.u]
    println(lineplot(x, z; title = "Lorenz attractor, ρ = $ρ", xlabel = "x", ylabel = "z", width = 60, height = 20))

    values = 10.0:2.0:40.0
    tasks = [Threads.@spawn(solve_for(ρ).stats.naccept) for ρ in values]
    steps = [fetch(t)::Int for t in tasks]
    println(barplot(collect(string.(values)), steps; title = "steps of the solver, by ρ"))
    return 0
end

# ## Compiling it
#
# `nthreads = 4` gives the program four threads (and `nthreads = 0`, the default, none: the tasks would run one after the other). The
# program is then run. (The test that keeps this example working includes this file to use `main`, and the `if` keeps it from compiling then.)

if abspath(PROGRAM_FILE) == @__FILE__
    dir = mkpath(joinpath(@__DIR__, "build"))
    exe = compile_executable(main, (Vector{String},), dir, "lorenz"; nthreads = 4)
    println(round(filesize(exe) / 1024^2; digits = 1), " MB")
    run(`$exe`)
end

# ## What it prints
#
# ```
#                   steps of the solver, by ρ
#         ┌                                        ┐
#    10.0 ┤■■■■■ 628
#    12.0 ┤■■■■■■■ 832
#    20.0 ┤■■■■■■■■■■■■■■■ 1 787
#    28.0 ┤■■■■■■■■■■■■■■■■■■■■■■■■■■ 3 159
#    40.0 ┤■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■ 4 011
#         └                                        ┘
# ```
#
# (above it, the attractor as Braille characters, in the terminal; some of the rows of the bars are left out here.)
