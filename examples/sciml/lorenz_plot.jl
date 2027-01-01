# The example of the README and of the home page of the manual, as it is there: the Lorenz system, solved with OrdinaryDiffEq and plotted
# with UnicodePlots, with the parameter ρ from the command line. `native.jl` is the same with an ensemble on four threads.
# (The tests compile this file and compare it with Julia: `test/packages/examples.jl`.)
using StaticRuntime
using SciMLBase, OrdinaryDiffEqTsit5, StaticArrays, UnicodePlots

lorenz(u, p, t) = SVector(p[1] * (u[2] - u[1]), u[1] * (p[2] - u[3]) - u[2], u[1] * u[2] - p[3] * u[3])

function main(args::Vector{String})
    ρ = length(args) > 0 ? parse(Float64, args[1]) : 28.0
    prob = ODEProblem{false, SciMLBase.FullSpecialize}(lorenz, SVector(1.0, 0.0, 0.0), (0.0, 30.0), SVector(10.0, ρ, 8 / 3))
    sol = solve(prob, Tsit5(); saveat = 0.01)
    x = [u[1] for u in sol.u]
    z = [u[3] for u in sol.u]
    println(lineplot(x, z; title = "Lorenz attractor, ρ = $ρ", xlabel = "x", ylabel = "z", width = 60, height = 20))
    println(length(sol.t), " points, ", sol.stats.naccept, " steps")
    return 0
end

if abspath(PROGRAM_FILE) == @__FILE__
    compile_executable(main, (Vector{String},), "build", "lorenz"; small = true) # About 30s to compile
end
