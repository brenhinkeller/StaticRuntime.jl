# # SciML in a page: the Lorenz system
#
# The Lorenz system is three coupled differential equations that Edward Lorenz took from a model of the weather, and whose solutions
# are *chaotic*: two starts that are very near each other end up far apart, and the curve never repeats. It is a good test of an
# ODE solver, and nice to look at (the *butterfly*).
#
# Here the solver is [OrdinaryDiffEq.jl](https://github.com/SciML/OrdinaryDiffEq.jl)'s `Tsit5`, the method that most users of
# DifferentialEquations.jl start with, compiled to WebAssembly and called by a page whose sliders are the parameters of
# the system. Every move of a slider solves the equations again, in the browser, in a few milliseconds, with no Julia behind the page.
# It is the same solver and the same code that run in Julia. What is compiled is the whole of it:
# the problem, the method, the step size controller and the interpolation.
#
# The page is in two parts: the function (this file), and the page that calls it (`build.jl`).
# [`native.jl`](sciml_native.md) is the same solver as an executable on several threads.
#
# ## The function
#
# The system, for `u = (x, y, z)` and the parameters `p = (σ, ρ, β)`, is
# `dx/dt = σ(y - x)`, `dy/dt = x(ρ - z) - y`, `dz/dt = xy - βz`. It is a function of the state, the parameters and the time
# that gives the derivative, as SciML wants it. The state is an `SVector` of StaticArrays.jl: three numbers, in the registers, so that the
# solver does not allocate for the states that it makes. (A `Vector` with a function that changes it in place works too.)

module Lorenz

using SciMLBase, OrdinaryDiffEqTsit5, StaticArrays

lorenz(u, p, t) = SVector(p[1] * (u[2] - u[1]), u[1] * (p[2] - u[3]) - u[2], u[1] * u[2] - p[3] * u[3])

# `solve_lorenz!` is what the page calls. It is given a pointer to memory for the answer (`out`), the number of points `n`, the three
# parameters and the time to solve to. It does what a script of SciML does:
#
# 1. `ODEProblem{false, SciMLBase.FullSpecialize}(f, u0, tspan, p)` makes the problem, from the start `(1, 0, 0)`. The `false` says that the function gives a new
#    state, as `lorenz` does, and not one that it changes in place. `FullSpecialize` gives the solver the function itself as a type, and not through
#    a wrapper, which is what a compiled program wants: every call is then known when compiling.
# 2. `solve(problem, Tsit5(); ...)` solves it. The solver takes the steps that it needs (it chooses their size from the error that it
#    estimates, within `reltol` and `abstol`), and `saveat` asks for the solution at `n` evenly spaced times, which it interpolates between the steps.
# 3. The points are written to `out`, the x, y and z of each, and the function gives the number of steps that the solver accepted, which the page shows.

function solve_lorenz!(out::Ptr{Float64}, n::Int, σ::Float64, ρ::Float64, β::Float64, tmax::Float64)
    problem = ODEProblem{false, SciMLBase.FullSpecialize}(lorenz, SVector(1.0, 0.0, 0.0), (0.0, tmax), SVector(σ, ρ, β))
    solution = solve(problem, Tsit5(); saveat = tmax / (n - 1), reltol = 1e-8, abstol = 1e-8)
    for (i, u) in enumerate(solution.u)
        unsafe_store!(out, u[1], 3i - 2)
        unsafe_store!(out, u[2], 3i - 1)
        unsafe_store!(out, u[3], 3i)
    end
    return solution.stats.naccept
end

# What `compile_shlib` is given: the function and the types of its arguments, in the order of the call.

const SIGNATURES = [(solve_lorenz!, (Ptr{Float64}, Int, Float64, Float64, Float64, Float64))]

end
