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


# A block-tridiagonal plan (`chain_plan`, an optimization for matrices of that pattern, which the solver tries first) makes the plan for a width that it finds when it runs (`Val(q)` of a number that is not known),
# and so a factor of a type that the program does not know. With no plan the solver falls back to the supernodal LU, which is the same answer.
@override LinearSolve.SupernodalLU.chain_plan(::LinearSolve.SparseArrays.SparseMatrixCSC{Float64}) = nothing


# The placeholder factorization of CHOLMOD that the caches of the default solver and of `CholeskyFactorization` for a sparse matrix hold (so that the type of the cache is known) is kept by LinearSolve in a slot, which the first use
# in a process fills. A program made after one has run Julia's version of the code has found it filled, and has it as a constant: a factorization whose pointer is an address of that process, which is null in the program, and a warning.
# The placeholder is made when it is asked for here, as it is when the slot is empty: what is made in the program has a pointer of its own, and the slot (which `nothing` is in a new process) is not in the program.
@static if Base.USE_GPL_LIBS
    @override function LinearSolve._cholmod_placeholder(slot, ::Type{T}) where {T}
        return LinearSolve.LinearAlgebra.cholesky(LinearSolve.SparseArrays.sparse(reshape([one(T)], 1, 1)))
    end
end

end
