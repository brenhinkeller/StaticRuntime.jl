# The LU factorization of a sparse matrix for `libraries = :replace`: SuiteSparse's UMFPACK (`lu(::SparseMatrixCSC)`, and `\` of a matrix that is not symmetric) is a C library that a program for
# WebAssembly, or another system than the one that compiles, cannot load. PureKLU is KLU (a sparse LU of the same family, made for the matrices of circuits and of the Jacobians of ODEs) written in Julia, and
# a factorization of it is what the replacement of `lu` makes. It is not UMFPACK's: its ordering (block triangular form, and then the order of each block) and its pivots differ, so the factors do (and the
# answers differ in the last digits), and what it has of them (`L`, `U`, `F`, `p`, `q`, `Rs`) is KLU's, with `A[p,q]` in blocks, as `KLU.jl` has them.
module StaticRuntimePureKLUExt

using StaticRuntime: StaticRuntime
using PureKLU: PureKLU
using SparseArrays: SparseMatrixCSC, sparse, nnz
using LinearAlgebra: LinearAlgebra, Factorization, SingularException, PosDefException, ZeroPivotException, Symmetric, Hermitian, NoPivot, PivotingStrategy, lu, qr, cholesky, ldlt, ldiv!, det, logabsdet, logdet, issuccess, adjoint, transpose, ishermitian, isposdef, Diagonal, triu, tril

const UMFValues = Union{Float64, ComplexF64}

# a factorization of KLU, that does what `UmfpackLU` does: a solve with a singular matrix is a `SingularException` (KLU leaves the answer, which is not one, and the status), and `lu(A)` of one is too
struct SparseLU{Tv, Ti, K<:PureKLU.AbstractKLUFactorization{Tv, Ti}} <: Factorization{Tv}
    klu::K
end

Base.size(F::SparseLU) = size(getfield(F, :klu))
Base.size(F::SparseLU, d::Integer) = size(getfield(F, :klu), d)
Base.propertynames(F::SparseLU, private::Bool = false) = (:L, :U, :F, :p, :q, :Rs, :lnz, :unz, :nzoff)
Base.getproperty(F::SparseLU, s::Symbol) = getproperty(getfield(F, :klu), s)
LinearAlgebra.issuccess(F::SparseLU) = issuccess(getfield(F, :klu))
Base.show(io::IO, ::MIME"text/plain", F::SparseLU) = print(io, typeof(F), " of a matrix of size ", size(F, 1), "×", size(F, 2))

# (the status is what KLU says of the pivots when it factors the matrix)
singular(K::PureKLU.AbstractKLUFactorization) = K.common.status == PureKLU.KLU_SINGULAR
check_singular(F::SparseLU) = singular(getfield(F, :klu)) && throw(SingularException(0))

function static_sparse_lu(S::SparseMatrixCSC{Tv, Ti}; check::Bool = true) where {Tv<:UMFValues, Ti<:Integer}
    size(S, 1) == size(S, 2) || throw(ArgumentError("`libraries = :replace` has the LU factorization of a sparse matrix that is square: the one of a matrix of another shape is UMFPACK's"))
    K = PureKLU.klu(S; check = false, allowsingular = true)
    F = SparseLU{Tv, Ti, typeof(K)}(K)
    check && check_singular(F)
    return F
end

function static_sparse_lu!(F::SparseLU, S::SparseMatrixCSC; check::Bool = true, reuse_symbolic::Bool = true)
    size(S) == size(F) || throw(DimensionMismatch("the matrix is $(size(S)), the factorization is $(size(F))"))
    K = getfield(F, :klu)
    reuse_symbolic ? PureKLU.klu!(K, S; check = false, allowsingular = true) : PureKLU.klu!(K, S; check = false, allowsingular = true, reuse_pivots = false)
    check && check_singular(F)
    return F
end

function LinearAlgebra.ldiv!(F::SparseLU, B::StridedVecOrMat)
    check_singular(F)
    ldiv!(getfield(F, :klu), B)
    return B
end
function LinearAlgebra.ldiv!(X::StridedVecOrMat, F::SparseLU, B::StridedVecOrMat)
    X === B || copyto!(X, B)
    return ldiv!(F, X)
end
LinearAlgebra.lu!(F::SparseLU, S::SparseMatrixCSC; check::Bool = true, reuse_symbolic::Bool = true) = static_sparse_lu!(F, S; check, reuse_symbolic)

# the solves with the transpose and the adjoint
const SparseLUAdj = Union{LinearAlgebra.AdjointFactorization{<:Any, <:SparseLU}, LinearAlgebra.TransposeFactorization{<:Any, <:SparseLU}}
function LinearAlgebra.ldiv!(F::SparseLUAdj, B::StridedVecOrMat)
    parent_F = parent(F)
    check_singular(parent_F)
    K = getfield(parent_F, :klu)
    ldiv!(F isa LinearAlgebra.AdjointFactorization ? adjoint(K) : transpose(K), B)
    return B
end

# the determinant: `R \ A[p,q]` is block triangular, with the factors of the blocks on the diagonal
function determinant_parts(F::SparseLU)
    K = getfield(F, :klu)
    check_singular(F)
    L, U = K.L, K.U
    Rs = K.Rs
    return L, U, Rs, K.p, K.q
end
function permutation_sign(p)
    seen = falses(length(p))
    sign = 1
    for i in eachindex(p)
        seen[i] && continue
        j = i
        len = 0
        while !seen[j]
            seen[j] = true
            j = p[j]
            len += 1
        end
        iseven(len) && (sign = -sign)
    end
    return sign
end

function LinearAlgebra.det(F::SparseLU{Tv}) where {Tv}
    singular(getfield(F, :klu)) && return zero(Tv)
    L, U, Rs, p, q = determinant_parts(F)
    d = one(Tv) * permutation_sign(p) * permutation_sign(q) * prod(Rs)
    for i in 1:size(F, 1)
        d *= L[i, i] * U[i, i]
    end
    return d
end

function LinearAlgebra.logabsdet(F::SparseLU{Tv}) where {Tv}
    singular(getfield(F, :klu)) && return (-Inf, zero(Tv))
    L, U, Rs, p, q = determinant_parts(F)
    logabs = sum(log, Rs)
    s = one(Tv) * permutation_sign(p) * permutation_sign(q)
    for i in 1:size(F, 1)
        d = L[i, i] * U[i, i]
        logabs += log(abs(d))
        s *= d / abs(d)
    end
    return logabs, s
end

## Cholesky and LDLᵀ (CHOLMOD)

# `cholesky` and `ldlt` of a sparse matrix are CHOLMOD's, a C library like UMFPACK. Here they are an LDLᵀ factorization that goes one row at a time (the "up-looking" algorithm of Davis's LDL package): the
# elimination tree of the matrix gives the pattern of each row, and the rows are made from the ones above them. The matrix is ordered first, by the approximate minimum degree ordering of PureKLU's AMD
# (the fill is the one that CHOLMOD's AMD gives). The factorization of `cholesky` is `L Lᴴ`, where `L` is the unit factor times the roots of `D`, and fails where `D` is not positive.
mutable struct SparseCholesky{Tv, Ti<:Integer} <: Factorization{Tv}
    n::Int
    llt::Bool            # `cholesky` (`F.L` has the roots of `D` on its diagonal, and `D` must be positive), and not `ldlt` (`F.L` has a unit diagonal)
    p::Vector{Int}       # the order: the matrix that is factored is `A[p, p]`
    parent::Vector{Int}  # the elimination tree (0 for a root)
    Lp::Vector{Int}      # the strictly lower factor, by columns
    Li::Vector{Int}
    Lx::Vector{Tv}
    D::Vector{Float64}   # the diagonal (it is real: for a matrix that is Hermitian)
    failed::Int          # 0, or the column where the factorization failed
end

const SparseFloats = Union{Float32, Float64, ComplexF32, ComplexF64}
# (the matrices that CHOLMOD factors: a sparse matrix that is symmetric or Hermitian, or such a wrapper of one)
const SparseCholeskyMatrix = Union{SparseMatrixCSC{<:SparseFloats}, Symmetric{<:Union{Float32, Float64}, <:SparseMatrixCSC}, Hermitian{<:SparseFloats, <:SparseMatrixCSC}}

Base.size(F::SparseCholesky) = (F.n, F.n)
Base.size(F::SparseCholesky, d::Integer) = d <= 2 ? F.n : 1
LinearAlgebra.issuccess(F::SparseCholesky) = F.failed == 0
LinearAlgebra.isposdef(F::SparseCholesky) = F.failed == 0 && F.llt # (the factorization of `cholesky` that did not fail: the pivots are positive)
Base.propertynames(::SparseCholesky, private::Bool = false) = (:L, :U, :D, :p, :LD)
function Base.getproperty(F::SparseCholesky{Tv}, s::Symbol) where {Tv}
    s === :p && return getfield(F, :p)
    s === :D && return Diagonal(getfield(F, :D))
    if s === :L || s === :U || s === :LD
        n = F.n
        I, J, V = Int[], Int[], Tv[]
        scale = getfield(F, :llt) ? sqrt.(getfield(F, :D)) : ones(n)
        for j in 1:n
            push!(I, j); push!(J, j); push!(V, Tv(scale[j]))
            for q in getfield(F, :Lp)[j]+1:getfield(F, :Lp)[j+1]
                push!(I, getfield(F, :Li)[q]); push!(J, j); push!(V, getfield(F, :Lx)[q] * scale[j])
            end
        end
        L = sparse(I, J, V, n, n)
        s === :L && return L
        s === :U && return copy(L')
        # (`LD`: the unit factor with the diagonal in it, as CHOLMOD's `LD` is)
        return sparse(I, J, [i == j ? Tv(getfield(F, :D)[i]) : v for (i, j, v) in zip(I, J, V)], n, n)
    end
    return getfield(F, s)
end
Base.show(io::IO, ::MIME"text/plain", F::SparseCholesky) = print(io, typeof(F), " of a matrix of size ", F.n, "×", F.n, F.llt ? " (L Lᴴ)" : " (L D Lᴴ)")

# the whole matrix from its upper triangle (as the factorization takes the rows of the matrix that is ordered, whichever triangle that they were in)
function full_matrix(U::SparseMatrixCSC, hermitian::Bool)
    strict = triu(U, 1)
    return U + (hermitian ? copy(strict') : copy(transpose(strict)))
end
function whole_matrix(A::SparseMatrixCSC)
    ishermitian(A) || throw(ArgumentError("matrix is not symmetric/Hermitian. This error can be avoided by calling cholesky(Hermitian(A)) which ignores the lower triangle of A"))
    return A
end
whole_matrix(A::Hermitian) = full_matrix(A.uplo == 'U' ? triu(parent(A)) : copy(tril(parent(A))'), true)
whole_matrix(A::Symmetric) = full_matrix(A.uplo == 'U' ? triu(parent(A)) : copy(transpose(tril(parent(A)))), false)

# the order of the matrix by AMD, and the elimination tree and the counts of the columns of the factor
function symbolic_ldl(U::SparseMatrixCSC, p::Vector{Int})
    n = size(U, 1)
    pinv = Vector{Int}(undef, n)
    for k in 1:n
        pinv[p[k]] = k
    end
    parent = zeros(Int, n)
    flag = zeros(Int, n)
    lnz = zeros(Int, n)
    for k in 1:n
        flag[k] = k
        kk = p[k]
        for q in U.colptr[kk]:U.colptr[kk+1]-1
            i = pinv[U.rowval[q]]
            while i < k && flag[i] != k
                parent[i] == 0 && (parent[i] = k)
                lnz[i] += 1
                flag[i] = k
                i = parent[i]
            end
        end
    end
    Lp = Vector{Int}(undef, n + 1)
    Lp[1] = 0
    for k in 1:n
        Lp[k + 1] = Lp[k] + lnz[k]
    end
    return pinv, parent, Lp
end

function amd_order(U::SparseMatrixCSC)
    n = size(U, 1)
    n == 0 && return Int[]
    P = zeros(Int, n)
    status, _ = PureKLU.AMD.amd_order!(n, Int[c - 1 for c in U.colptr], Int[r - 1 for r in U.rowval], P)
    status >= 0 || error("the AMD ordering of PureKLU failed (status $status)")
    return P .+ 1
end

# the numeric factorization of `A[p, p] + shift I` (the upper triangle `U` of `A`) into `F`, which has the order and the tree: the column where it fails, or 0
function numeric_ldl!(F::SparseCholesky{Tv}, U::SparseMatrixCSC, shift::Real, pinv::Vector{Int}) where {Tv}
    n = F.n
    p, parent, Lp, Li, Lx, D = getfield(F, :p), getfield(F, :parent), getfield(F, :Lp), getfield(F, :Li), getfield(F, :Lx), getfield(F, :D)
    Y = zeros(Tv, n)
    flag = zeros(Int, n)
    lnz = zeros(Int, n)
    pattern = Vector{Int}(undef, n)
    for k in 1:n
        Y[k] = zero(Tv)
        top = n + 1
        flag[k] = k
        kk = p[k]
        for q in U.colptr[kk]:U.colptr[kk+1]-1
            i = pinv[U.rowval[q]]
            if i <= k
                Y[i] += U.nzval[q]
                len = 0
                while flag[i] != k
                    len += 1
                    pattern[len] = i
                    flag[i] = k
                    i = parent[i]
                end
                while len > 0
                    top -= 1
                    pattern[top] = pattern[len]
                    len -= 1
                end
            end
        end
        d = real(Y[k]) + shift
        Y[k] = zero(Tv)
        while top <= n
            i = pattern[top]
            top += 1
            yi = Y[i]
            Y[i] = zero(Tv)
            q2 = Lp[i] + lnz[i]
            for q in Lp[i]+1:q2
                Y[Li[q]] -= Lx[q] * yi
            end
            lc = yi / D[i]          # (the conjugate of the entry of `L`, for a matrix that is Hermitian)
            d -= real(conj(lc) * yi)
            Li[q2 + 1] = k
            Lx[q2 + 1] = conj(lc)
            lnz[i] += 1
        end
        D[k] = d
        # (`cholesky` needs a positive pivot, `ldlt` one that is not zero)
        (F.llt ? !(d > 0) : (d == 0 || isnan(d))) && return k
    end
    return 0
end

function factor_ldl(A, llt::Bool, shift::Real, perm)
    U = whole_matrix(A)
    n = size(U, 1)
    Tv = float(eltype(U))
    p = perm === nothing ? amd_order(U) : collect(Int, perm)
    pinv, parent, Lp = symbolic_ldl(U, p)
    F = SparseCholesky{Tv, Int}(n, llt, p, parent, Lp, Vector{Int}(undef, Lp[n + 1]), Vector{Tv}(undef, Lp[n + 1]), zeros(n), 0)
    F.failed = numeric_ldl!(F, U, shift, pinv)
    return F
end

function check_factor(F::SparseCholesky, check::Bool)
    check && F.failed != 0 && throw(F.llt ? PosDefException(F.failed) : ZeroPivotException(F.failed))
    return F
end

static_cholesky(A::SparseCholeskyMatrix, pivot::PivotingStrategy = NoPivot(); shift::Real = 0.0, check::Bool = true, perm = nothing) =
    check_factor(factor_ldl(A, true, shift, perm), check)
static_ldlt(A::SparseCholeskyMatrix; shift::Real = 0.0, check::Bool = true, perm = nothing) = check_factor(factor_ldl(A, false, shift, perm), check)

# a new matrix, with the order that the factorization has
function refactor!(F::SparseCholesky, A, llt::Bool, shift::Real, check::Bool)
    G = factor_ldl(A, llt, shift, F.p)
    F.llt = llt
    F.parent, F.Lp, F.Li, F.Lx, F.failed = G.parent, G.Lp, G.Li, G.Lx, G.failed
    setfield!(F, :D, getfield(G, :D))
    return check_factor(F, check)
end
LinearAlgebra.cholesky!(F::SparseCholesky, A::SparseCholeskyMatrix; shift::Real = 0.0, check::Bool = true) = refactor!(F, A, true, shift, check)
LinearAlgebra.ldlt!(F::SparseCholesky, A::SparseCholeskyMatrix; shift::Real = 0.0, check::Bool = true) = refactor!(F, A, false, shift, check)

# the solve: `P' L⁻ᴴ D⁻¹ L⁻¹ P b`
function LinearAlgebra.ldiv!(F::SparseCholesky, B::StridedVecOrMat)
    F.failed == 0 || throw(F.llt ? PosDefException(F.failed) : ZeroPivotException(F.failed))
    n = F.n
    size(B, 1) == n || throw(DimensionMismatch("the matrix has $n rows, the right side $(size(B, 1))"))
    p, Lp, Li, Lx, D = getfield(F, :p), getfield(F, :Lp), getfield(F, :Li), getfield(F, :Lx), getfield(F, :D)
    z = Vector{promote_type(eltype(B), eltype(Lx))}(undef, n)
    for col in 1:size(B, 2)
        for k in 1:n
            z[k] = B[p[k], col]
        end
        for j in 1:n
            zj = z[j]
            for q in Lp[j]+1:Lp[j+1]
                z[Li[q]] -= Lx[q] * zj
            end
        end
        for j in 1:n
            z[j] /= D[j]
        end
        for j in n:-1:1
            zj = z[j]
            for q in Lp[j]+1:Lp[j+1]
                zj -= conj(Lx[q]) * z[Li[q]]
            end
            z[j] = zj
        end
        for k in 1:n
            B[p[k], col] = z[k]
        end
    end
    return B
end
function LinearAlgebra.ldiv!(X::StridedVecOrMat, F::SparseCholesky, B::StridedVecOrMat)
    X === B || copyto!(X, B)
    ldiv!(F, X)
end
# (the matrix is Hermitian: its adjoint, and its transpose when it is real, is the same matrix)
const SparseCholeskyAdj = Union{LinearAlgebra.AdjointFactorization{<:Any, <:SparseCholesky}, LinearAlgebra.TransposeFactorization{<:Any, <:SparseCholesky}}
LinearAlgebra.ldiv!(F::SparseCholeskyAdj, B::StridedVecOrMat) = ldiv!(parent(F), B)

LinearAlgebra.logdet(F::SparseCholesky) = sum(log, getfield(F, :D))
function LinearAlgebra.det(F::SparseCholesky)
    d = prod(getfield(F, :D))
    return getfield(F, :llt) ? d : d
end
function LinearAlgebra.logabsdet(F::SparseCholesky)
    D = getfield(F, :D)
    return sum(d -> log(abs(d)), D), prod(sign, D)
end

## QR (SPQR)

# The QR factorization of a sparse matrix (`qr`, and the `lq` of one, which is made of it) is SPQR's, and has no replacement. `A \ b` and `factorize(A)` of a sparse matrix are made for a matrix of any shape, so
# the code of the QR is in a program that has them, where the matrix is not square (a least squares problem): for a program that cannot load a library it says so if it is reached, and is not a library
# that the program is made to need
no_sparse_qr(::SparseMatrixCSC, args...; kwargs...) = error("the QR factorization of a sparse matrix is SPQR's, a library that a program for this target cannot load, and `libraries = :replace` has no replacement written in Julia for it. ",
                                                            "(What has one: `lu`, `cholesky`, `ldlt` and `\\` of a square sparse matrix. For a least squares problem, `qr(Matrix(A))` of a dense matrix does.)")

function __init__()
    # (the sparse matrices that UMFPACK has: the others are made into ones of these by Julia's own `lu`)
    # (a replacement is for the calls that it has a method for: the sparse matrices that UMFPACK has, and not the dense ones, or the others, which Julia's own `lu` makes into those)
    StaticRuntime.replace_on_target!(:replace, lu, static_sparse_lu)
    StaticRuntime.replace_on_target!(:cross, lu, static_sparse_lu)
    StaticRuntime.replace_on_target!(:cross, qr, no_sparse_qr)
    for where in (:replace, :cross)
        StaticRuntime.replace_on_target!(where, cholesky, static_cholesky)
        StaticRuntime.replace_on_target!(where, ldlt, static_ldlt)
    end
end

end
