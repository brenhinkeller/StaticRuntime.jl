# LinearSolve's supernodal sparse LU (`SupernodalLUFactorization`, which the default solver uses for sparse matrices) keeps a
# dense solver for each supernode of 64 columns or more, to factor it with LAPACK's `getrf` (`bcaches`, a `Vector{Any}` of
# caches of LinearSolve's own default dense solver, which holds a slot for each of the algorithms that it may choose). It is
# an optimization: a block without one is factored by the code that is in the package, the one that supernodes of fewer
# columns, and elements that are not BLAS floats, always use (`_dense_block_caches` says so with an empty list). Here there
# are none, which leaves the program the one kernel, and not the default solver's whole set of caches for each block.

module StaticRuntimeLinearSolveExt

using StaticRuntime: @override
using LinearSolve: LinearSolve

@override function LinearSolve.SupernodalLU._dense_block_caches(::Type{Tv}, sym::LinearSolve.SupernodalLU.SymbolicAnalysis, alg, dense_threshold::Int) where {Tv}
    return Any[], zeros(Int, length(sym.sstart) - 1)
end

end
