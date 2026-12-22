# `curve_fit` of LsqFit in a compiled program. LsqFit has the model and its derivatives in an object of NLSolversBase, which
# makes types when the program runs, and its solver prints a trace whose lines a program can't make. Here `lmfit` (which
# the forms of `curve_fit` go through) takes the derivatives itself and has the steps of LsqFit's Levenberg-Marquardt
# (`levenberg_marquardt.jl` of LsqFit 0.16), so that `curve_fit` gives the same fit.
#
# Not here: `show_trace` and `store_trace`, geodesic acceleration (`avv!`), and a Jacobian that the caller gives.

module StaticRuntimeLsqFitExt

using StaticRuntime: @override
using LsqFit: LsqFit, LsqFitResult, ForwardDiff, AutoForwardDiff, AutoFiniteDiff
using LinearAlgebra: mul!, norm

# The Jacobian at `x` of `f`, by what `autodiff` asks for: forward-mode differentiation (the default), one parameter at a
# time, or finite differences with the steps of FiniteDiff
function jacobian!(J::Matrix{T}, f::F, x::Vector{T}, ::AutoForwardDiff) where {T, F}
    for j in eachindex(x)
        column = ForwardDiff.derivative(h -> f([k == j ? x[k] + h : x[k] + zero(h) for k in eachindex(x)]), zero(T))
        for i in axes(J, 1)
            J[i, j] = column[i]
        end
    end
    return J
end

function jacobian!(J::Matrix{T}, f::F, x::Vector{T}, how::AutoFiniteDiff) where {T, F}
    central = how.fdjtype isa Val{:central}
    relative = central ? cbrt(eps(T)) : sqrt(eps(T))
    shifted = copy(x)
    value = central ? T[] : Vector{T}(f(x))
    for j in eachindex(x)
        h = relative * max(abs(x[j]), one(T))
        shifted[j] = x[j] + h
        above = f(shifted)
        if central
            shifted[j] = x[j] - h
            below = f(shifted)
            for i in axes(J, 1)
                J[i, j] = (above[i] - below[i]) / 2h
            end
        else
            for i in axes(J, 1)
                J[i, j] = (above[i] - value[i]) / h
            end
        end
        shifted[j] = x[j]
    end
    return J
end

function levenberg_marquardt(f::F, p0::Vector{T}, how, x_tol, g_tol, maxIter, maxTime, lambda::T, lambda_increase,
                             lambda_decrease, min_step_quality, good_step_quality, lower, upper) where {T, F}
    n = length(p0)
    (isempty(lower) || length(lower) == n) && (isempty(upper) || length(upper) == n) ||
        throw(ArgumentError("Bounds must either be empty or of the same length as the number of parameters."))
    (isempty(lower) || all(p0 .>= lower)) && (isempty(upper) || all(p0 .<= upper)) ||
        throw(ArgumentError("Initial guess must be within bounds."))

    x = copy(p0)
    value = Vector{T}(f(x))
    m = length(value)
    J = Matrix{T}(undef, m, n)
    JJ = Matrix{T}(undef, n, n)
    gradient = Vector{T}(undef, n)
    residual = sum(abs2, value)
    converged = false
    iteration = 0
    started = time()
    while !converged && iteration < maxIter && maxTime > time() - started
        jacobian!(J, f, x, how)
        mul!(JJ, transpose(J), J)
        for i in 1:n
            JJ[i, i] += lambda * max(sum(abs2, view(J, :, i)), T(1e-6))
        end
        mul!(gradient, transpose(J), value)
        step = JJ \ (-gradient)
        for i in 1:n
            isempty(lower) || (step[i] = max(x[i] + step[i], lower[i]) - x[i])
            isempty(upper) || (step[i] = min(x[i] + step[i], upper[i]) - x[i])
        end
        predicted_residual = sum(abs2, J * step .+ value)
        trial = x .+ step
        trial_value = Vector{T}(f(trial))
        trial_residual = sum(abs2, trial_value)
        quality = (trial_residual - residual) / (predicted_residual - residual)
        if trial_residual < residual && quality > min_step_quality
            x = trial
            value = trial_value
            residual = trial_residual
            quality > good_step_quality && (lambda = max(T(lambda_decrease) * lambda, T(1e-16)))
        else
            lambda = min(T(lambda_increase) * lambda, T(1e16))
        end
        iteration += 1
        mul!(gradient, transpose(J), value)
        converged = norm(gradient, Inf) < g_tol || norm(step) < x_tol * (x_tol + norm(x))
    end
    # (LsqFit gives the Jacobian at the solution)
    jacobian!(J, f, x, how)
    return x, value, J, converged
end

# (LsqFit takes the names too)
derivatives(how::Union{AutoForwardDiff, AutoFiniteDiff}) = how
@inline derivatives(how::Symbol) =
    how === :forward || how === :forwarddiff ? AutoForwardDiff() :
    how === :finite || how === :central ? AutoFiniteDiff(fdjtype = Val(:central)) :
    error("`autodiff` of `curve_fit` has to be forward-mode or finite differences in standalone binaries")

@inline function fit(f::F, p0::AbstractArray, wt::AbstractArray; autodiff = AutoForwardDiff(),
                     x_tol::Real = 1e-8, g_tol::Real = 1e-12, maxIter::Integer = 1000, maxTime::Float64 = Inf, lambda::Real = 10,
                     lambda_increase::Real = 10.0, lambda_decrease::Real = 0.1, min_step_quality::Real = 1e-3,
                     good_step_quality::Real = 0.75, lower::AbstractVector = eltype(p0)[], upper::AbstractVector = eltype(p0)[],
                     show_trace::Bool = false, store_trace::Bool = false) where {F}
    (show_trace || store_trace) && error("`show_trace` and `store_trace` of `curve_fit` are not supported in standalone binaries")
    T = float(eltype(p0))
    trace = LsqFit.LMTrace{LsqFit.LevenbergMarquardt}() # (empty, as LsqFit's is without `store_trace`)
    function solve(how)
        param, resid, J, converged = levenberg_marquardt(f, Vector{T}(p0), how, x_tol, g_tol, maxIter, maxTime, T(lambda),
            lambda_increase, lambda_decrease, min_step_quality, good_step_quality, lower, upper)
        return LsqFitResult(param, resid, J, converged, trace, wt)
    end
    return autodiff isa Symbol ? by_name(solve, autodiff) : solve(autodiff)
end
# (a branch for each, so that each call is made with a type that is known)
@inline by_name(solve, name::Symbol) = (how = derivatives(name); how isa AutoForwardDiff ? solve(how) : solve(how))

# `lmfit(f, p0, wt)` of a model that returns its residuals, and `lmfit(f!, p0, wt, r)` of one that writes them
@override LsqFit.lmfit(f::Function, p0::AbstractArray, wt::AbstractArray; kwargs...) = fit(f, p0, wt; kwargs...)

@override function LsqFit.lmfit(f!::Function, p0::AbstractArray, wt::AbstractArray, r::AbstractArray; kwargs...)
    residuals(p) = (F = similar(r, eltype(p)); f!(F, p); F)
    return fit(residuals, p0, wt; kwargs...)
end

end
