# SciML: differential equations (`SciMLBase` and `OrdinaryDiffEq`). A problem is made with `ODEProblem(f, u0, tspan, p)`, or with `{iip}` or `{iip, FullSpecialize}` (`iip` says whether the function changes its first argument), and
# solved with a method of `OrdinaryDiffEq`. See the extensions of SciMLBase, DiffEqBase and OrdinaryDiffEqDifferentiation. A function that has a signature is kept by the package in a `FunctionWrapper`, which
# is called through a pointer to a function of the runtime (see `ext/StaticRuntimeFunctionWrappersExt.jl`).

using SciMLBase, OrdinaryDiffEqTsit5, OrdinaryDiffEqVerner, OrdinaryDiffEqLowOrderRK, OrdinaryDiffEqRosenbrock, OrdinaryDiffEqSDIRK, OrdinaryDiffEqBDF, StochasticDiffEq, NonlinearSolve, LinearSolve, SparseArrays, StaticArrays, UnicodePlots

sc_decay(u, p, t) = -p * u
sc_decay!(du, u, p, t) = (du[1] = -p * u[1]; du[2] = -2p * u[2]; nothing)
sc_lorenz(u, p, t) = SVector(p[1] * (u[2] - u[1]), u[1] * (p[2] - u[3]) - u[2], u[1] * u[2] - p[3] * u[3])
sc_lorenz!(du, u, p, t) = (du[1] = p[1] * (u[2] - u[1]); du[2] = u[1] * (p[2] - u[3]) - u[2]; du[3] = u[1] * u[2] - p[3] * u[3]; nothing)
sc_bounce(u, p, t) = SVector(u[2], -9.8)
sc_bounce!(du, u, p, t) = (du[1] = u[2]; du[2] = -9.8; nothing)
sc_problem(u0 = 1.0, p = 2.0) = ODEProblem{false, SciMLBase.FullSpecialize}(sc_decay, u0, (0.0, 1.0), p)
sc_solve_decay(alg; kw...) = () -> (sol = solve(sc_problem(1.0, 2.0 + opaque(0.0) - 1), alg; kw...); println(round(sol.u[end]; digits = 4), " ", length(sol.t)); 0)

# in place and not symmetric, with a Jacobian that is not diagonal (for the stiff solvers)
sc_coupled!(du, u, p, t) = (du[1] = -p * u[1] + 0.1u[2] * u[3]; du[2] = -2p * u[2]; du[3] = u[1] - 50u[3]; nothing)
sc_coupled(alg, make = ODEProblem) = () -> (sol = solve(make(sc_coupled!, [1.0, 1.0, opaque(0.5)], (0.0, 1.0), 2.0), alg; reltol = 1e-8, abstol = 1e-8); println(round.(sol.u[end]; digits = 5), " ", length(sol.t)); 0)
sc_plain(f, u0) = () -> (sol = solve(ODEProblem(f, u0, (0.0, 1.0), opaque(2.0)), Tsit5()); println(round.(sol.u[end]; digits = 4), " ", length(sol.t)); 0)

# The example of the README and of the manual's home page, as it is there: the Lorenz system, plotted with UnicodePlots
function sc_readme_example(args::Vector{String})
    ρ = length(args) > 0 ? parse(Float64, args[1]) : 28.0
    prob = ODEProblem{false, SciMLBase.FullSpecialize}(sc_lorenz, SVector(1.0, 0.0, 0.0), (0.0, 30.0), SVector(10.0, ρ, 8 / 3))
    sol = solve(prob, Tsit5(); saveat = 0.01)
    x = [u[1] for u in sol.u]
    z = [u[3] for u in sol.u]
    println(lineplot(x, z; title = "Lorenz attractor, ρ = $ρ", xlabel = "x", ylabel = "z", width = 60, height = 20))
    println(length(sol.t), " points, ", sol.stats.naccept, " steps")
    return 0
end

# stiff methods of other families, SDEs, nonlinear and linear problems
sc_heat!(du, u, p, t) = (n = length(u); for i in 1:n; du[i] = p * ((i > 1 ? u[i - 1] : 0.0) - 2u[i] + (i < n ? u[i + 1] : 0.0)); end; nothing)
sc_heat_u0() = [exp(-(i - 10.0)^2 / 4) for i in 1:20]
sc_tridiagonal() = spdiagm(-1 => ones(19), 0 => ones(20), 1 => ones(19))
sc_diag!(du, u, p, t) = (for i in eachindex(u); du[i] = -p * i * u[i]; end; nothing)
sc_vdp!(du, u, p, t) = (du[1] = u[2]; du[2] = p * (1 - u[1]^2) * u[2] - u[1]; nothing)
sc_sde_f(u, p, t) = 1.01 * u
sc_sde_g(u, p, t) = 0.87 * u
sc_sde_f!(du, u, p, t) = (du .= 1.01 .* u; nothing)
sc_sde_g!(du, u, p, t) = (du .= 0.87 .* u; nothing)
sc_nl(u, p) = u .* u .- p
sc_nl!(du, u, p) = (du .= u .* u .- p; nothing)
sc_ensemble_problem() = EnsembleProblem(ODEProblem(sc_decay!, [1.0, 1.0], (0.0, 1.0), 2.0); prob_func = (p, ctx) -> remake(p; p = 1.0 + ctx.sim_id))

@testset "SciML" begin
    check_cases([
        "scalar ODE, Tsit5"        => () -> (sol = solve(sc_problem(1.0 + opaque(0.0) - 1), Tsit5(); reltol = 1e-8, abstol = 1e-8); println(round(sol.u[end]; digits = 5)); 0),
        "in-place vector ODE"      => () -> (sol = solve(ODEProblem{true, SciMLBase.FullSpecialize}(sc_decay!, [1.0, opaque(1.0) - 1], (0.0, 1.0), 2.0), Tsit5()); println(round(sol.u[end][1]; digits = 4)); 0),
        "the number of steps"      => () -> (sol = solve(sc_problem(1.0, 2.0 + opaque(0.0) - 1), Tsit5()); println(length(sol.t)); 0),
        "saveat"                   => () -> (sol = solve(sc_problem(1.0, 2.0 + opaque(0.0) - 1), Tsit5(); saveat = 0.25); println(length(sol.t), " ", round(sol.u[3]; digits = 4)); 0),
        "interpolation"            => () -> (sol = solve(sc_problem(1.0, 2.0 + opaque(0.0) - 1), Tsit5()); println(round(sol(0.5); digits = 4)); 0),
        "an SVector"               => () -> (sol = solve(ODEProblem{false, SciMLBase.FullSpecialize}(sc_lorenz, SVector(1.0, 0.0, opaque(0.0) - 1), (0.0, 1.0), SVector(10.0, 28.0, 8 / 3)), Tsit5()); println(round.(sol.u[end]; digits = 3)); 0),
        "in-place Lorenz"          => () -> (sol = solve(ODEProblem{true, SciMLBase.FullSpecialize}(sc_lorenz!, [1.0, 0.0, opaque(0.0) - 1], (0.0, 1.0), [10.0, 28.0, 8 / 3]), Tsit5()); println(round.(sol.u[end]; digits = 3)); 0),
        "tstops, save_everystep"   => () -> (sol = solve(sc_problem(1.0, 2.0 + opaque(0.0) - 1), Tsit5(); tstops = [0.3, 0.6], save_everystep = false); println(length(sol.t), " ", round(sol.u[end]; digits = 4)); 0),
        "Vern7"                    => sc_solve_decay(Vern7(); reltol = 1e-10, abstol = 1e-10),
        "BS3"                      => sc_solve_decay(BS3()),
        "DP5"                      => sc_solve_decay(DP5()),
        "Euler, fixed step"        => sc_solve_decay(Euler(); dt = 0.1, adaptive = false),
        "RK4, fixed step"          => sc_solve_decay(RK4(); dt = 0.1, adaptive = false),
        "Rodas5P (stiff)"          => sc_solve_decay(Rodas5P()),
        "ImplicitEuler (stiff)"    => sc_solve_decay(ImplicitEuler()),
        "DiscreteCallback"         => () -> (cb = DiscreteCallback((u, t, integ) -> t > 0.5, integ -> (integ.u = integ.u * 2); save_positions = (false, false)); sol = solve(sc_problem(1.0, 2.0 + opaque(0.0) - 1), Tsit5(); callback = cb); println(round(sol.u[end]; digits = 4)); 0),
        "ContinuousCallback"       => () -> (cb = ContinuousCallback((u, t, integ) -> u[1], integ -> (integ.u = SVector(integ.u[1], -0.9 * integ.u[2]))); sol = solve(ODEProblem{false, SciMLBase.FullSpecialize}(sc_bounce, SVector(1.0, 0.0 + opaque(0.0) - 1), (0.0, 3.0), nothing), Tsit5(); callback = cb); println(round(sol.u[end][1]; digits = 3), " ", length(sol.t)); 0),
        # (a problem made without `FullSpecialize` keeps its callbacks as they are given: see `ext/StaticRuntimeDiffEqBaseExt.jl`)
        "DiscreteCallback, default specialization" => () -> (cb = DiscreteCallback((u, t, integ) -> t > 0.5, integ -> (integ.u = integ.u * 2); save_positions = (false, false)); sol = solve(ODEProblem(sc_decay, 1.0, (0.0, 1.0), 2.0 + opaque(0.0) - 1), Tsit5(); callback = cb); println(round(sol.u[end]; digits = 4)); 0),
        "ContinuousCallback, in place, default specialization" => () -> (cb = ContinuousCallback((u, t, integ) -> u[1], integ -> (integ.u[2] = -0.9 * integ.u[2])); sol = solve(ODEProblem(sc_bounce!, [1.0, 0.0 + opaque(0.0) - 1], (0.0, 3.0), nothing), Tsit5(); callback = cb); println(round(sol.u[end][1]; digits = 3), " ", length(sol.t)); 0),
        "ODEProblem(f, ...), scalar" => sc_plain(sc_decay, 1.0),
        "ODEProblem(f, ...), SVector" => () -> (sol = solve(ODEProblem(sc_lorenz, SVector(1.0, 0.0, 0.0), (0.0, 1.0), SVector(10.0, opaque(28.0), 8 / 3)), Tsit5()); println(round.(sol.u[end]; digits = 3)); 0),
        "ODEProblem(f!, ...), in place" => sc_plain(sc_decay!, [1.0, 1.0]),
        "ODEProblem{true}(f!, ...)" => () -> (sol = solve(ODEProblem{true}(sc_decay!, [1.0, 1.0], (0.0, 1.0), opaque(2.0)), Tsit5()); println(round.(sol.u[end]; digits = 4)); 0),
        "Rosenbrock23, in place" => sc_coupled(Rosenbrock23()),
        "ImplicitEuler, in place" => () -> (sol = solve(ODEProblem(sc_decay!, [1.0, 1.0], (0.0, 1.0), opaque(2.0)), ImplicitEuler()); println(round.(sol.u[end]; digits = 3)); 0),
        "the README example: Lorenz, plotted with UnicodePlots" => () -> sc_readme_example([opaque("28")]),
    ], batch = false, exact = ("ODEProblem(f, ...), SVector", "the README example: Lorenz, plotted with UnicodePlots")) # (a program for each case: the first 24 as one program had not been compiled after half an hour, and the cases one by one take 5 to 15 seconds each, a minute for the stiff solvers in place, of which there are two: the others
    # of them (`Rodas5P`, and `FullSpecialize` for `Rosenbrock23`) would take the test over the six minutes that a package may have)

    @testset "Other stiff methods, and the integrator" begin
        check_cases([
            "QNDF, in place"             => sc_coupled(QNDF()),
            "KenCarp4, in place"         => sc_coupled(KenCarp4()),
            "Rodas5P, in place"          => sc_coupled(Rodas5P()),
            "van der Pol, Rodas5P"       => () -> (sol = solve(ODEProblem(sc_vdp!, [2.0, 0.0], (0.0, 20.0), opaque(100.0)), Rodas5P()); println(length(sol.t)); 0),
            "AutoTsit5(Rosenbrock23())"  => () -> (sol = solve(ODEProblem(sc_vdp!, [2.0, 0.0], (0.0, 20.0), opaque(10.0)), AutoTsit5(Rosenbrock23())); println(length(sol.t)); 0),
            "a system of 20, dense Jacobian" => () -> (sol = solve(ODEProblem(sc_heat!, sc_heat_u0(), (0.0, 1.0), opaque(1.0)), Rodas5P()); println(round(sum(sol.u[end]); digits = 5)); 0),
            "sparse jac_prototype, Rodas5P"  => () -> (f = ODEFunction(sc_heat!; jac_prototype = sc_tridiagonal()); sol = solve(ODEProblem(f, sc_heat_u0(), (0.0, 1.0), opaque(1.0)), Rodas5P(linsolve = KLUFactorization())); println(round(sum(sol.u[end]); digits = 5)); 0),
            "sparse jac_prototype, QNDF"     => () -> (f = ODEFunction(sc_heat!; jac_prototype = sc_tridiagonal()); sol = solve(ODEProblem(f, sc_heat_u0(), (0.0, 1.0), opaque(1.0)), QNDF(linsolve = KLUFactorization())); println(round(sum(sol.u[end]); digits = 5)); 0),
            "sparse, diagonal (one color)"   => () -> (f = ODEFunction(sc_diag!; jac_prototype = spdiagm(0 => ones(5))); sol = solve(ODEProblem(f, ones(5), (0.0, 1.0), opaque(1.0)), Rodas5P(linsolve = KLUFactorization())); println(round(sum(sol.u[end]); digits = 5)); 0),
            "init and step!"             => () -> (integ = init(ODEProblem(sc_decay!, [1.0, 1.0], (0.0, 1.0), opaque(2.0)), Tsit5()); for _ in 1:5; step!(integ); end; println(round(integ.t; digits = 5), " ", round(integ.u[1]; digits = 5)); 0),
            "init and solve!"            => () -> (integ = init(ODEProblem(sc_decay!, [1.0, 1.0], (0.0, 1.0), opaque(2.0)), Tsit5()); sol = solve!(integ); println(round(sol.u[end][1]; digits = 5)); 0),
            "reinit!"                    => () -> (integ = init(ODEProblem(sc_decay!, [1.0, 1.0], (0.0, 1.0), opaque(2.0)), Tsit5()); solve!(integ); reinit!(integ); solve!(integ); println(round(integ.u[1]; digits = 5)); 0),
            "retcode"                    => () -> (sol = solve(ODEProblem(sc_decay!, [1.0, 1.0], (0.0, 1.0), opaque(2.0)), Tsit5()); println(sol.retcode == ReturnCode.Success); 0),
        ], batch = false, exact = ("QNDF, in place",)) # (the number of steps)
        check_cases([
            "FBDF, in place"             => sc_coupled(FBDF()),
            "sparse jac_prototype, Rodas5P, default linsolve" => () -> (f = ODEFunction(sc_heat!; jac_prototype = sc_tridiagonal()); sol = solve(ODEProblem(f, sc_heat_u0(), (0.0, 1.0), opaque(1.0)), Rodas5P()); println(round(sum(sol.u[end]); digits = 5)); 0),
            "sparse jac_prototype, FBDF" => () -> (f = ODEFunction(sc_heat!; jac_prototype = sc_tridiagonal()); sol = solve(ODEProblem(f, sc_heat_u0(), (0.0, 1.0), opaque(1.0)), FBDF(linsolve = KLUFactorization())); println(round(sum(sol.u[end]); digits = 5)); 0),
        ], batch = false, exact = ("FBDF, in place",)) # (the number of steps)
        # (what does not compile yet: an `EnsembleProblem`)
        check_cases([
            "EnsembleProblem, serial"    => () -> (sol = solve(sc_ensemble_problem(), Tsit5(), EnsembleSerial(); trajectories = 4); println(round(sum(s.u[end][1] for s in sol.u); digits = 5)); 0),
        ]; batch = false, broken = ("EnsembleProblem, serial",))
    end

    @testset "Stochastic differential equations" begin
        check_cases([
            "scalar, EM"                 => () -> (sol = solve(SDEProblem(sc_sde_f, sc_sde_g, 0.5, (0.0, 1.0), nothing), EM(); dt = 0.01, seed = 1 + Int(opaque(0))); println(round(sol.u[end]; digits = 5)); 0),
            "scalar, SRIW1 (adaptive)"   => () -> (sol = solve(SDEProblem(sc_sde_f, sc_sde_g, 0.5, (0.0, 1.0), nothing), SRIW1(); seed = 1 + Int(opaque(0))); println(round(sol.u[end]; digits = 5), " ", length(sol.t)); 0),
            "in place, EM"               => () -> (sol = solve(SDEProblem(sc_sde_f!, sc_sde_g!, [0.5, 1.0], (0.0, 1.0), nothing), EM(); dt = 0.01, seed = 2 + Int(opaque(0))); println(round.(sol.u[end]; digits = 5)); 0),
            "ImplicitEM"                 => () -> (sol = solve(SDEProblem(sc_sde_f, sc_sde_g, 0.5, (0.0, 1.0), nothing), ImplicitEM(); dt = 0.01, seed = 1 + Int(opaque(0))); println(round(sol.u[end]; digits = 5)); 0),
        ]; batch = false)
    end

    # the pass over the residuals of a polyalgorithm that a program makes (`ext/StaticRuntimeNonlinearSolveBaseExt.jl`) finds what `findmin_resids` finds: ties, a first that is `NaN`, `nothing` and a later `NaN`
    @testset "The best of the residuals of a polyalgorithm" begin
        scan = Base.get_extension(StaticRuntime, :StaticRuntimeNonlinearSolveBaseExt).scan_residuals
        prob = NonlinearProblem(sc_nl, [1.0, 1.0], [2.0, 3.0])
        lsq = NonlinearLeastSquaresProblem(NonlinearFunction((u, p) -> u .- p), [1.0, 1.0], [2.0, 3.0])
        for p in (prob, lsq), residuals in Any[(nothing, [3.0, 4.0], [1.0, 2.0], nothing), ([3.0, 4.0], [1.0, 2.0], [1.0, 2.0]), ([NaN, 1.0], [2.0, 1.0], [0.5, 1.0]),
                                               (nothing, [NaN], [2.0], [NaN, 1.0]), ([1.0], nothing, nothing), (nothing, nothing, [5.0, 1.0]), ([2.0, 2.0], [1.0, 1.0], nothing, [0.1, 0.1]), ([Inf], [Inf])]
            norm_fn = p isa NonlinearLeastSquaresProblem ? Base.Fix2(norm, 2) : Base.Fix2(norm, Inf)
            @test isequal(scan(norm_fn, residuals, 1, Inf, 0), NonlinearSolve.NonlinearSolveBase.findmin_resids(p, residuals))
        end
    end

    @testset "Nonlinear and linear problems" begin
        check_cases([
            "NonlinearProblem, scalar"   => () -> (sol = solve(NonlinearProblem(sc_nl, 1.0 + opaque(0.0), 2.0), NewtonRaphson()); println(round(sol.u; digits = 8)); 0),
            "NonlinearProblem, in place" => () -> (sol = solve(NonlinearProblem(sc_nl!, [1.0, opaque(1.0)], [2.0, 3.0]), NewtonRaphson()); println(round.(sol.u; digits = 8)); 0),
            "NonlinearProblem, in place, a length that is not known" => () -> (n = 2 + Int(opaque(1)); sol = solve(NonlinearProblem(sc_nl!, fill(1.0, n), fill(2.0, n)), NewtonRaphson()); println(round.(sol.u; digits = 8)); 0),
            "LinearProblem, LU"          => () -> (A = [4.0 1.0; 1.0 3.0 + opaque(0.0)]; sol = solve(LinearProblem(A, [1.0, 2.0]), LUFactorization()); println(round.(sol.u; digits = 8)); 0),
            "LinearProblem, default"     => () -> (A = [4.0 1.0; 1.0 3.0 + opaque(0.0)]; sol = solve(LinearProblem(A, [1.0, 2.0])); println(round.(sol.u; digits = 8)); 0),
            "LinearProblem, QR"          => () -> (A = [4.0 1.0; 1.0 3.0 + opaque(0.0)]; sol = solve(LinearProblem(A, [1.0, 2.0]), QRFactorization()); println(round.(sol.u; digits = 8)); 0),
            "LinearProblem, sparse, default" => () -> (A = spdiagm(-1 => fill(-1.0, 19), 0 => fill(2.0 + opaque(0.0), 20), 1 => fill(-1.0, 19)); sol = solve(LinearProblem(A, ones(20))); println(round(sum(sol.u); digits = 6)); 0),
            "LinearProblem, sparse (supernodal LU)" => () -> (A = spdiagm(-1 => fill(-1.0, 19), 0 => fill(2.0 + opaque(0.0), 20), 1 => fill(-1.0, 19)); sol = solve(LinearProblem(A, ones(20)), SupernodalLUFactorization()); println(round(sum(sol.u); digits = 6)); 0),
            "LinearProblem, sparse (KLU)" => () -> (A = sparse([4.0 1.0; 1.0 3.0 + opaque(0.0)]); sol = solve(LinearProblem(A, [1.0, 2.0]), KLUFactorization()); println(round.(sol.u; digits = 8)); 0),
        ]; batch = false)
        # (LinearSolve keeps a placeholder factorization of CHOLMOD in a slot that the first use fills, which Julia's run of the code of a case does: a program made after that does not have it as a constant, which
        # would be a pointer of this process that is null there, and a warning)
        @testset "A placeholder that has been filled is not a constant of the program" begin
            LinearSolve._cholmod_placeholder(LinearSolve.PREALLOCATED_CHOLMOD_SLOT_F64, Float64)
            @test LinearSolve.PREALLOCATED_CHOLMOD_SLOT_F64[] !== nothing
            main = StaticRuntime.make_main(() -> (A = spdiagm(-1 => fill(-1.0, 19), 0 => fill(2.0 + opaque(0.0), 20), 1 => fill(-1.0, 19)); sol = solve(LinearProblem(A, ones(20))); println(round(sum(sol.u); digits = 6)); 0))
            # (warnings only: a slow machine makes the message that a compilation is still going, which is of level Info)
            @test_logs min_level = Base.CoreLogging.Warn compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p")
        end
        # (what does not compile yet: an out of place problem of a vector, the other methods, the default method, and Krylov, which has a message that it prints)
        check_cases([
            "NonlinearProblem, vector, out of place" => () -> (sol = solve(NonlinearProblem(sc_nl, [1.0, opaque(1.0)], [2.0, 3.0]), NewtonRaphson()); println(round.(sol.u; digits = 8)); 0),
            "NonlinearProblem, TrustRegion"          => () -> (sol = solve(NonlinearProblem(sc_nl, [1.0, opaque(1.0)], [2.0, 3.0]), TrustRegion()); println(round.(sol.u; digits = 8)); 0),
            "NonlinearProblem, LevenbergMarquardt"   => () -> (sol = solve(NonlinearProblem(sc_nl, [1.0, opaque(1.0)], [2.0, 3.0]), LevenbergMarquardt()); println(round.(sol.u; digits = 8)); 0),
            "NonlinearProblem, default algorithm"    => () -> (sol = solve(NonlinearProblem(sc_nl, [1.0, opaque(1.0)], [2.0, 3.0])); println(round.(sol.u; digits = 8)); 0),
            "LinearProblem, GMRES"                   => () -> (A = [4.0 1.0; 1.0 3.0 + opaque(0.0)]; sol = solve(LinearProblem(A, [1.0, 2.0]), KrylovJL_GMRES()); println(round.(sol.u; digits = 6)); 0),
        ]; batch = false, broken = ("NonlinearProblem, LevenbergMarquardt",))
    end
end
