# The default algorithm of `solve(::NonlinearProblem)` is a polyalgorithm: a tuple of algorithms, and a tuple of their caches, of different types (`nothing`, or an array each). When it picks
# the one that went furthest, `findmin_resids` indexes the tuple of the residuals by a number that is only known when it runs, and takes a slice of it with a range that is, which
# is a tuple of a length that is not known: a runtime call for each, with the objects of the tuple in the code by their addresses in this process. Here the same answer is found by one
# pass over the tuple, of which the length and the types are known.

module StaticRuntimeNonlinearSolveBaseExt

using StaticRuntime: @override
using NonlinearSolveBase: NonlinearSolveBase
using SciMLBase: AbstractNonlinearProblem, NonlinearLeastSquaresProblem
using LinearAlgebra: norm

# (the first residual that is not `nothing` is where it starts, and its norm is taken as it is, a `NaN` too; a later one replaces what is found if its norm is smaller, a `NaN` being
# an infinite norm, and `nothing` too: of those that are equally small the first is kept, as `findmin` does)
@inline function scan_residuals(norm_fn, residuals::Tuple, i::Int, best, besti::Int)
    isempty(residuals) && return best, besti
    x = first(residuals)
    rest = Base.tail(residuals)
    if x === nothing
        return scan_residuals(norm_fn, rest, i + 1, best, besti)
    elseif besti == 0
        return scan_residuals(norm_fn, rest, i + 1, norm_fn(x), i)
    end
    fx = norm_fn(x)
    fx = ifelse(isnan(fx), oftype(fx, Inf), fx)
    return fx < best ? scan_residuals(norm_fn, rest, i + 1, fx, i) : scan_residuals(norm_fn, rest, i + 1, best, besti)
end

@override function NonlinearSolveBase.findmin_resids(prob::AbstractNonlinearProblem, residuals::Tuple)
    norm_fn = prob isa NonlinearLeastSquaresProblem ? Base.Fix2(norm, 2) : Base.Fix2(norm, Inf)
    return scan_residuals(norm_fn, residuals, 1, Inf, 0)
end

end
