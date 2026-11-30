# What a compiled program needs in LinearAlgebra that Base's code does not give it.
#
# `LAPACK.gees!` (the Schur factorization of a real matrix) and `LAPACK.trsen!` (the reordering of one) return
# eigenvalues that are real or complex depending on the matrix, so their results are a `Union` of two tuple types, and
# `schur!` and `ordschur` splat that into `Schur(...)`, which is a call of `Core._apply_iterate` over a `Union` that
# cannot be compiled. Indexing the result instead is split by the compiler into the two cases, so `schur` returns a
# `Union` of two `Schur` types, as it does in Julia.
module StaticRuntimeLinearAlgebraExt

using StaticRuntime: StaticRuntime, @device_override
using LinearAlgebra: LinearAlgebra, BLAS, Schur, LAPACK, BlasFloat, BlasInt

@device_override function LinearAlgebra.schur!(A::StridedMatrix{<:Union{Float32, Float64, ComplexF32, ComplexF64}})
    result = LAPACK.gees!('V', A)
    return Schur(result[1], result[2], result[3])
end

@device_override function LinearAlgebra._ordschur!(T::StridedMatrix{Ty}, Z::StridedMatrix{Ty}, select::Union{Vector{Bool}, BitVector}) where {Ty<:BlasFloat}
    result = LAPACK.trsen!(convert(Vector{BlasInt}, select), T, Z)
    return (result[1], result[2], result[3])
end

@device_override function LinearAlgebra.ordschur(schur::Schur, select::Union{Vector{Bool}, BitVector})
    result = LinearAlgebra._ordschur(schur.T, schur.Z, select)
    return Schur(result[1], result[2], result[3])
end


## BLAS and LAPACK in Julia, for the programs that have no library behind them (WebAssembly; another system or architecture than the host's; `libraries = :replace`)
#
# A program for WebAssembly has no libblastrampoline to load, and one for another system or architecture than the host's would look for it at the path that it has on the host, so the functions of BLAS and LAPACK that a
# program uses are replaced by Julia's (`replace_on_target!`: every call of the function, in a program for that system, is a call of the one here, with the same arguments); and so are they for `libraries = :replace`. The
# algorithms are the ones that the libraries have, with their blocking: the product of matrices packs panels of both into contiguous memory and multiplies them with a kernel whose accumulators stay in registers
# (the kernel is written once, for tiles of `MR` by `NR` that LLVM turns into the vectors of the target), and the factorizations and the triangular solves are made of it (the LU and Cholesky factorizations are
# recursive, as LAPACK's `getrf2` and `potrf2` are, so that nearly all of the work is in products). The sums are in another order than the library's, so the last digits of a result differ from its.
# What is in the matrices is reached by pointers and leading dimensions (`pointer(A)`, `stride(A, 2)`: what BLAS takes), and the arrays are preserved while they are used: without that, the loads and stores through a pointer
# are not known to be of the array, and Julia drops the stores that fill a fresh array (the results were NaN, for `axpy!` of fresh vectors, in a program for WebAssembly and in Julia).

const BlasReal = Union{Float32, Float64}
const BlasComplex = Union{ComplexF32, ComplexF64}

ptr(x::Ptr) = x
ptr(x::AbstractArray) = pointer(x)
# a pointer `k` elements after another
@inline padd(p::Ptr{T}, k::Integer) where {T} = p + k * sizeof(T)
# the element `(i, j)` of the matrix at `A`, with the leading dimension `lda`
@inline mat_at(A::Ptr{T}, lda::Integer, i::Integer, j::Integer) where {T} = padd(A, (j - 1) * lda + (i - 1))
@inline mload(A::Ptr, lda::Integer, i::Integer, j::Integer) = unsafe_load(A, (j - 1) * lda + i)
@inline mstore!(A::Ptr, v, lda::Integer, i::Integer, j::Integer) = unsafe_store!(A, v, (j - 1) * lda + i)
static_start(n::Integer, inc::Integer) = inc < 0 ? (1 - n) * inc : 0
abs1(x::Real) = abs(x)
abs1(x::Complex) = abs(real(x)) + abs(imag(x))

# A vector that is not contiguous is copied to one that is for what is done with it (and its result is copied back): the work is of the order of its length, and the loops that follow are vectorized
function with_contiguous(f, x::Ptr{T}, n::Int, inc::Int, write::Bool = false) where {T}
    inc == 1 && return f(x)
    buffer = Vector{T}(undef, n)
    GC.@preserve buffer begin
        start = static_start(n, inc)
        b = pointer(buffer)
        for i in 0:n-1
            unsafe_store!(b, unsafe_load(x, start + i * inc + 1), i + 1)
        end
        result = f(b)
        if write
            for i in 0:n-1
                unsafe_store!(x, unsafe_load(b, i + 1), start + i * inc + 1)
            end
        end
        return result
    end
end

## level 1

function dot_loop(px::Ptr{T}, py::Ptr{T}, n::Int, conjx::Bool) where {T}
    s = zero(T)
    if conjx
        @inbounds @simd for i in 1:n
            s += conj(unsafe_load(px, i)) * unsafe_load(py, i)
        end
    else
        @inbounds @simd for i in 1:n
            s = muladd(unsafe_load(px, i), unsafe_load(py, i), s)
        end
    end
    return s
end
function dot_strided(px::Ptr{T}, incx::Int, py::Ptr{T}, incy::Int, n::Int, conjx::Bool) where {T}
    s = zero(T)
    ix, iy = static_start(n, incx), static_start(n, incy)
    for i in 0:n-1
        a = unsafe_load(px, ix + i * incx + 1)
        s += (conjx ? conj(a) : a) * unsafe_load(py, iy + i * incy + 1)
    end
    return s
end
function static_dotgeneric(n::Integer, X, incx::Integer, Y, incy::Integer, conjx::Bool)
    GC.@preserve X Y begin
        px, py = ptr(X), ptr(Y)
        return incx == 1 && incy == 1 ? dot_loop(px, py, Int(n), conjx) : dot_strided(px, Int(incx), py, Int(incy), Int(n), conjx)
    end
end
static_dot(n::Integer, X, incx::Integer, Y, incy::Integer) = static_dotgeneric(n, X, incx, Y, incy, false)
static_dotc(n::Integer, X, incx::Integer, Y, incy::Integer) = static_dotgeneric(n, X, incx, Y, incy, true)
static_dotu(n::Integer, X, incx::Integer, Y, incy::Integer) = static_dotgeneric(n, X, incx, Y, incy, false)
for (name, g) in ((:dot, :static_dot), (:dotc, :static_dotc), (:dotu, :static_dotu))
    @eval function $g(x::AbstractArray, y::AbstractArray)
        n = length(x)
        n == length(y) || throw(DimensionMismatch("dot product arguments have lengths $n and $(length(y))"))
        return $g(n, x, stride(x, 1), y, stride(y, 1))
    end
end

# the 2-norm: the sum of the squares, and, where that has overflowed or has lost what is small to underflow, the sum of the squares of what is scaled by the largest (as the library's does, so that no value of the answer is lost)
function sumsq_loop(px::Ptr{T}, n::Int) where {T}
    R = real(T)
    s = zero(R)
    @inbounds @simd for i in 1:n
        s += abs2(unsafe_load(px, i))
    end
    return s
end
function static_nrm2(n::Integer, X, incx::Integer)
    GC.@preserve X begin
        px = ptr(X)
        T = eltype(px)
        R = real(T)
        n = Int(n)
        (n <= 0 || incx == 0) && return zero(R)
        # (the norm does not depend on the order: a vector that is read backwards is read forwards, from its other end)
        return with_contiguous(px, n, abs(Int(incx))) do p
            s = sumsq_loop(p, n)
            if s > floatmin(R) * eps(R)^-2 && s < floatmax(R) * eps(R)^2
                return sqrt(s)
            end
            scale = zero(R)
            for i in 1:n
                v = unsafe_load(p, i)
                scale = max(scale, abs(real(v)), abs(imag(v)))
            end
            (iszero(scale) || !isfinite(scale)) && return scale
            t = zero(R)
            for i in 1:n
                t += abs2(unsafe_load(p, i) / scale)
            end
            return sqrt(t) * scale
        end
    end
end
static_nrm2(x::AbstractArray) = static_nrm2(length(x), x, stride(x, 1))
function static_asum(n::Integer, X, incx::Integer)
    GC.@preserve X begin
        px = ptr(X)
        R = real(eltype(px))
        n = Int(n)
        (n <= 0 || incx <= 0) && return zero(R)
        return with_contiguous(px, n, Int(incx)) do p
            s = zero(R)
            @inbounds @simd for i in 1:n
                s += abs1(unsafe_load(p, i))
            end
            s
        end
    end
end
static_asum(x::AbstractArray) = static_asum(length(x), x, stride(x, 1))
function axpy_loop!(py::Ptr{T}, px::Ptr{T}, alpha::T, n::Int) where {T}
    @inbounds @simd for i in 1:n
        unsafe_store!(py, muladd(alpha, unsafe_load(px, i), unsafe_load(py, i)), i)
    end
end
function static_axpy!(n::Integer, alpha, dx, incx::Integer, dy, incy::Integer)
    GC.@preserve dx dy begin
        px, py = ptr(dx), ptr(dy)
        T = eltype(py)
        n = Int(n)
        a = convert(T, alpha)
        if incx == 1 && incy == 1
            axpy_loop!(py, px, a, n)
        else
            ix, iy = static_start(n, incx), static_start(n, incy)
            for i in 0:n-1
                unsafe_store!(py, unsafe_load(py, iy + i * incy + 1) + a * unsafe_load(px, ix + i * incx + 1), iy + i * incy + 1)
            end
        end
        return dy
    end
end
function static_axpy!(alpha::Number, x::AbstractArray{T}, y::AbstractArray{T}) where {T}
    length(x) == length(y) || throw(DimensionMismatch("x has length $(length(x)), but y has length $(length(y))"))
    static_axpy!(length(x), convert(T, alpha), x, stride(x, 1), y, stride(y, 1))
    return y
end
function static_scal!(n::Integer, alpha, X, incx::Integer)
    GC.@preserve X begin
        px = ptr(X)
        T = eltype(px)
        a = convert(T, alpha)
        n = Int(n)
        (n <= 0 || incx <= 0) && return X # (as the library's)
        if incx == 1
            if iszero(a) # (what is there is not read: a NaN is not kept)
                @inbounds @simd for i in 1:n
                    unsafe_store!(px, zero(T), i)
                end
            else
                @inbounds @simd for i in 1:n
                    unsafe_store!(px, a * unsafe_load(px, i), i)
                end
            end
        else
            for i in 0:n-1
                unsafe_store!(px, iszero(a) ? zero(T) : a * unsafe_load(px, i * incx + 1), i * incx + 1)
            end
        end
        return X
    end
end
static_scal!(alpha, X::AbstractArray) = static_scal!(length(X), alpha, X, stride(X, 1))

# `y = beta * y` (what is in `y` is not read for a `beta` of zero: a NaN is not kept)
function scale_vector!(py::Ptr{T}, n::Int, beta::T) where {T}
    beta == one(T) && return
    if iszero(beta)
        @inbounds @simd for i in 1:n
            unsafe_store!(py, zero(T), i)
        end
    else
        @inbounds @simd for i in 1:n
            unsafe_store!(py, beta * unsafe_load(py, i), i)
        end
    end
end
function scale_matrix!(C::Ptr{T}, ldc::Int, m::Int, n::Int, beta::T) where {T}
    beta == one(T) && return
    for j in 1:n
        scale_vector!(mat_at(C, ldc, 1, j), m, beta)
    end
end

## level 2

# `y += alpha * A * x` (four columns at a time: `y` is loaded and stored once for four)
function gemv_n_loop!(py::Ptr{T}, A::Ptr{T}, lda::Int, px::Ptr{T}, alpha::T, m::Int, n::Int) where {T}
    j = 1
    while j + 3 <= n
        t1, t2, t3, t4 = alpha * unsafe_load(px, j), alpha * unsafe_load(px, j + 1), alpha * unsafe_load(px, j + 2), alpha * unsafe_load(px, j + 3)
        a1, a2, a3, a4 = mat_at(A, lda, 1, j), mat_at(A, lda, 1, j + 1), mat_at(A, lda, 1, j + 2), mat_at(A, lda, 1, j + 3)
        @inbounds @simd for i in 1:m
            v = unsafe_load(py, i)
            v = muladd(t1, unsafe_load(a1, i), v)
            v = muladd(t2, unsafe_load(a2, i), v)
            v = muladd(t3, unsafe_load(a3, i), v)
            v = muladd(t4, unsafe_load(a4, i), v)
            unsafe_store!(py, v, i)
        end
        j += 4
    end
    while j <= n
        axpy_loop!(py, mat_at(A, lda, 1, j), alpha * unsafe_load(px, j), m)
        j += 1
    end
end
# `y += alpha * op(A)' * x`, one dot product for each column of `A` (four at a time: `x` is loaded once for four)
function gemv_t_loop!(py::Ptr{T}, A::Ptr{T}, lda::Int, px::Ptr{T}, alpha::T, m::Int, n::Int, conja::Bool) where {T}
    j = 1
    while j + 3 <= n
        a1, a2, a3, a4 = mat_at(A, lda, 1, j), mat_at(A, lda, 1, j + 1), mat_at(A, lda, 1, j + 2), mat_at(A, lda, 1, j + 3)
        s1 = s2 = s3 = s4 = zero(T)
        if conja
            @inbounds @simd for i in 1:m
                xi = unsafe_load(px, i)
                s1 += conj(unsafe_load(a1, i)) * xi
                s2 += conj(unsafe_load(a2, i)) * xi
                s3 += conj(unsafe_load(a3, i)) * xi
                s4 += conj(unsafe_load(a4, i)) * xi
            end
        else
            @inbounds @simd for i in 1:m
                xi = unsafe_load(px, i)
                s1 = muladd(unsafe_load(a1, i), xi, s1)
                s2 = muladd(unsafe_load(a2, i), xi, s2)
                s3 = muladd(unsafe_load(a3, i), xi, s3)
                s4 = muladd(unsafe_load(a4, i), xi, s4)
            end
        end
        unsafe_store!(py, unsafe_load(py, j) + alpha * s1, j)
        unsafe_store!(py, unsafe_load(py, j + 1) + alpha * s2, j + 1)
        unsafe_store!(py, unsafe_load(py, j + 2) + alpha * s3, j + 2)
        unsafe_store!(py, unsafe_load(py, j + 3) + alpha * s4, j + 3)
        j += 4
    end
    while j <= n
        unsafe_store!(py, unsafe_load(py, j) + alpha * dot_loop(mat_at(A, lda, 1, j), px, m, conja), j)
        j += 1
    end
end
function static_gemv!(trans::AbstractChar, alpha, A::AbstractVecOrMat, X::AbstractVector, beta, Y::AbstractVector)
    m, n = size(A, 1), size(A, 2)
    T = eltype(Y)
    ylen, xlen = trans == 'N' ? (m, n) : (n, m)
    (m == 0 || n == 0) && return Y # (nothing is done: not even the scaling of `y`, as in BLAS)
    GC.@preserve A X Y begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        px, py = pointer(X), pointer(Y)
        incx, incy = stride(X, 1), stride(Y, 1)
        a, b = convert(T, alpha), convert(T, beta)
        with_contiguous(py, ylen, incy, true) do cy
            scale_vector!(cy, ylen, b)
            if !iszero(a) && m > 0 && n > 0
                with_contiguous(px, xlen, incx) do cx
                    if trans == 'N'
                        gemv_n_loop!(cy, pa, lda, cx, a, m, n)
                    else
                        gemv_t_loop!(cy, pa, lda, cx, a, m, n, trans == 'C' && T <: Complex)
                    end
                end
            end
        end
    end
    return Y
end
# `A += alpha * x * y'` (`y` conjugated for `ger`'s of complex numbers that are `gerc`)
function static_ger!(alpha, x::AbstractVector, y::AbstractVector, A::AbstractMatrix)
    m, n = size(A)
    T = eltype(A)
    a = convert(T, alpha)
    GC.@preserve x y A begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        with_contiguous(pointer(x), m, stride(x, 1)) do px
            for j in 1:n
                axpy_loop!(mat_at(pa, lda, 1, j), px, a * unsafe_load(pointer(y), (j - 1) * stride(y, 1) + 1), m)
            end
        end
    end
    return A
end

# symmetric and Hermitian matrices times a vector or matrix: the triangle that is not stored is made (a copy of the matrix, which is the size of what is multiplied by it, and which the product that follows is not slower for)
function full_symmetric(A::AbstractMatrix{T}, uplo::AbstractChar, hermitian::Bool) where {T}
    n = size(A, 1)
    F = Matrix{T}(undef, n, n)
    for j in 1:n, i in 1:n
        stored = uplo == 'U' ? i <= j : i >= j
        F[i, j] = stored ? A[i, j] : (hermitian ? conj(A[j, i]) : A[j, i])
    end
    if hermitian # (the diagonal of a Hermitian matrix is real)
        for i in 1:n
            F[i, i] = real(F[i, i])
        end
    end
    return F
end
function static_symv!(uplo::AbstractChar, alpha, A::AbstractMatrix, x::AbstractVector, beta, y::AbstractVector)
    return static_gemv!('N', alpha, full_symmetric(A, uplo, false), x, beta, y)
end
function static_hemv!(uplo::AbstractChar, alpha, A::AbstractMatrix, x::AbstractVector, beta, y::AbstractVector)
    return static_gemv!('N', alpha, full_symmetric(A, uplo, true), x, beta, y)
end

# the solution of a triangular system `op(A) x = b` in place, for the contiguous vector at `x`: by columns where that is how `A` is read (`op` is the identity), by dot products of columns where it is the transpose
function trsv_loop!(uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, n::Int, A::Ptr{T}, lda::Int, x::Ptr{T}) where {T}
    unit = diag == 'U'
    conjugate = trans == 'C' && T <: Complex
    if trans == 'N'
        if uplo == 'L'
            for j in 1:n
                xj = unsafe_load(x, j)
                unit || (xj /= mload(A, lda, j, j))
                unsafe_store!(x, xj, j)
                axpy_loop!(padd(x, j), mat_at(A, lda, j + 1, j), -xj, n - j)
            end
        else
            for j in n:-1:1
                xj = unsafe_load(x, j)
                unit || (xj /= mload(A, lda, j, j))
                unsafe_store!(x, xj, j)
                axpy_loop!(x, mat_at(A, lda, 1, j), -xj, j - 1)
            end
        end
    else
        if uplo == 'L' # (the transpose is upper triangular)
            for j in n:-1:1
                s = unsafe_load(x, j) - dot_loop(mat_at(A, lda, j + 1, j), padd(x, j), n - j, conjugate)
                unit || (s /= (conjugate ? conj(mload(A, lda, j, j)) : mload(A, lda, j, j)))
                unsafe_store!(x, s, j)
            end
        else
            for j in 1:n
                s = unsafe_load(x, j) - dot_loop(mat_at(A, lda, 1, j), x, j - 1, conjugate)
                unit || (s /= (conjugate ? conj(mload(A, lda, j, j)) : mload(A, lda, j, j)))
                unsafe_store!(x, s, j)
            end
        end
    end
    return nothing
end
function static_trsv!(uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, A::AbstractMatrix, x::AbstractVector)
    n = size(A, 1)
    GC.@preserve A x begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        with_contiguous(pointer(x), n, stride(x, 1), true) do cx
            trsv_loop!(uplo, trans, diag, n, pa, lda, cx)
        end
    end
    return x
end

## the product of matrices

# the tiles of the kernel (`MR` rows of `C` by `NR` columns, of accumulators that stay in registers: those of Float64 are 8 by 6, which is 12 vectors of 4 on AVX2 and 24 of 2 on NEON and wasm)
# and the blocks that are packed (a `KC` by `NC` panel of `B` stays in the cache of the second level, and an `MC` by `KC` one of `A` in that of the first)
# (found by trying the shapes on an M1, NEON, for matrices of 512: for Float64 8 by 6 is 1.1 times the library's time, and the others of the same number of registers 1.8 to 2.4; for Float32 the tall tile of 32 by 2 is the best,
# 1.5 times. Another machine may be best with another: these are the numbers to change)
gemm_mr(::Type{Float64}) = 8
gemm_nr(::Type{Float64}) = 6
gemm_mr(::Type{Float32}) = 32
gemm_nr(::Type{Float32}) = 2
const GEMM_KC = 256
const GEMM_MC = 96
const GEMM_NC = 1536

@generated function gemm_kernel(pa::Ptr{T}, pb::Ptr{T}, kc::Int, ::Val{MR}, ::Val{NR}) where {T, MR, NR}
    quote
        Base.Cartesian.@nexprs $NR j -> Base.Cartesian.@nexprs $MR i -> acc_i_j = zero($T)
        for p in 0:kc-1
            Base.Cartesian.@nexprs $MR i -> a_i = unsafe_load(pa, p * $MR + i)
            Base.Cartesian.@nexprs $NR j -> begin
                b = unsafe_load(pb, p * $NR + j)
                Base.Cartesian.@nexprs $MR i -> acc_i_j = muladd(a_i, b, acc_i_j)
            end
        end
        return Base.Cartesian.@ntuple $NR j -> Base.Cartesian.@ntuple $MR i -> acc_i_j
    end
end

# the rows `ic+1:ic+mc` and columns `pc+1:pc+kc` of `op(A)`, in panels of `MR` rows that are `kc` columns of `MR` (the last one is padded with zeros)
function pack_a!(buf::Ptr{T}, A::Ptr{T}, lda::Int, transa::Bool, ic::Int, pc::Int, mc::Int, kc::Int, ::Val{MR}) where {T, MR}
    idx = 0
    for ir in 1:MR:mc
        mr = min(MR, mc - ir + 1)
        for p in 1:kc
            if transa
                for i in 1:mr
                    unsafe_store!(buf, unsafe_load(A, (ic + ir + i - 2) * lda + pc + p), idx + i)
                end
            else
                for i in 1:mr
                    unsafe_store!(buf, unsafe_load(A, (pc + p - 1) * lda + ic + ir + i - 1), idx + i)
                end
            end
            for i in mr+1:MR
                unsafe_store!(buf, zero(T), idx + i)
            end
            idx += MR
        end
    end
end
# the rows `pc+1:pc+kc` and columns `jc+1:jc+nc` of `op(B)`, in panels of `NR` columns that are `kc` rows of `NR`
function pack_b!(buf::Ptr{T}, B::Ptr{T}, ldb::Int, transb::Bool, pc::Int, jc::Int, kc::Int, nc::Int, ::Val{NR}) where {T, NR}
    idx = 0
    for jr in 1:NR:nc
        nr = min(NR, nc - jr + 1)
        for p in 1:kc
            for j in 1:nr
                unsafe_store!(buf, transb ? unsafe_load(B, (pc + p - 1) * ldb + jc + jr + j - 1) : unsafe_load(B, (jc + jr + j - 2) * ldb + pc + p), idx + j)
            end
            for j in nr+1:NR
                unsafe_store!(buf, zero(T), idx + j)
            end
            idx += NR
        end
    end
end

# `C = alpha * op(A) * op(B) + beta * C` for real numbers: `op(A)` is `m` by `k`, `op(B)` is `k` by `n`
function gemm_real!(transa::Bool, transb::Bool, m::Int, n::Int, k::Int, alpha::T, A::Ptr{T}, lda::Int, B::Ptr{T}, ldb::Int, beta::T, C::Ptr{T}, ldc::Int) where {T<:BlasReal}
    (m == 0 || n == 0) && return nothing
    scale_matrix!(C, ldc, m, n, beta)
    (k == 0 || iszero(alpha)) && return nothing
    MR, NR = gemm_mr(T), gemm_nr(T)
    mcmax, kcmax, ncmax = min(GEMM_MC, m), min(GEMM_KC, k), min(GEMM_NC, n)
    abuf = Vector{T}(undef, cld(mcmax, MR) * MR * kcmax)
    bbuf = Vector{T}(undef, cld(ncmax, NR) * NR * kcmax)
    GC.@preserve abuf bbuf begin
        pabuf, pbbuf = pointer(abuf), pointer(bbuf)
        for jc in 0:GEMM_NC:n-1
            nc = min(GEMM_NC, n - jc)
            for pc in 0:GEMM_KC:k-1
                kc = min(GEMM_KC, k - pc)
                pack_b!(pbbuf, B, ldb, transb, pc, jc, kc, nc, Val(NR))
                for ic in 0:GEMM_MC:m-1
                    mc = min(GEMM_MC, m - ic)
                    pack_a!(pabuf, A, lda, transa, ic, pc, mc, kc, Val(MR))
                    for jr in 0:NR:nc-1
                        nr = min(NR, nc - jr)
                        pb = padd(pbbuf, (jr ÷ NR) * kc * NR)
                        for ir in 0:MR:mc-1
                            mr = min(MR, mc - ir)
                            acc = gemm_kernel(padd(pabuf, (ir ÷ MR) * kc * MR), pb, kc, Val(MR), Val(NR))
                            for j in 1:nr, i in 1:mr
                                idx = (jc + jr + j - 1) * ldc + ic + ir + i
                                unsafe_store!(C, muladd(alpha, acc[j][i], unsafe_load(C, idx)), idx)
                            end
                        end
                    end
                end
            end
        end
    end
    return nothing
end

# `C = alpha * op(A) * op(B) + beta * C` for complex numbers: `op(A)` and `op(B)` are made as real and imaginary parts (with the conjugate where it is asked for), the product is four products of real matrices
function gemm_complex!(transa::AbstractChar, transb::AbstractChar, m::Int, n::Int, k::Int, alpha::Complex{R}, A::Ptr{Complex{R}}, lda::Int, B::Ptr{Complex{R}}, ldb::Int, beta::Complex{R}, C::Ptr{Complex{R}}, ldc::Int) where {R<:BlasReal}
    (m == 0 || n == 0) && return nothing
    scale_matrix!(C, ldc, m, n, beta)
    (k == 0 || iszero(alpha)) && return nothing
    parts(P, ld, trans, rows, cols) = begin # (`op(P)`, `rows` by `cols`, as the real and imaginary parts)
        re, im = Matrix{R}(undef, rows, cols), Matrix{R}(undef, rows, cols)
        for j in 1:cols, i in 1:rows
            v = trans == 'N' ? unsafe_load(P, (j - 1) * ld + i) : unsafe_load(P, (i - 1) * ld + j)
            trans == 'C' && (v = conj(v))
            re[i, j], im[i, j] = real(v), imag(v)
        end
        re, im
    end
    Ar, Ai = parts(A, lda, transa, m, k)
    Br, Bi = parts(B, ldb, transb, k, n)
    Cr, Ci = Matrix{R}(undef, m, n), Matrix{R}(undef, m, n)
    one_, zero_, minus = one(R), zero(R), -one(R)
    GC.@preserve Ar Ai Br Bi Cr Ci begin
        gemm_real!(false, false, m, n, k, one_, pointer(Ar), m, pointer(Br), k, zero_, pointer(Cr), m)
        gemm_real!(false, false, m, n, k, minus, pointer(Ai), m, pointer(Bi), k, one_, pointer(Cr), m)
        gemm_real!(false, false, m, n, k, one_, pointer(Ar), m, pointer(Bi), k, zero_, pointer(Ci), m)
        gemm_real!(false, false, m, n, k, one_, pointer(Ai), m, pointer(Br), k, one_, pointer(Ci), m)
    end
    for j in 1:n, i in 1:m
        idx = (j - 1) * ldc + i
        unsafe_store!(C, unsafe_load(C, idx) + alpha * complex(Cr[i, j], Ci[i, j]), idx)
    end
    return nothing
end

# the product of the matrices at the pointers, for any of the four types of numbers of BLAS (`C` is not read where `beta` is zero)
gemm_ptr!(transa::AbstractChar, transb::AbstractChar, m::Int, n::Int, k::Int, alpha::T, A::Ptr{T}, lda::Int, B::Ptr{T}, ldb::Int, beta::T, C::Ptr{T}, ldc::Int) where {T<:BlasReal} =
    gemm_real!(transa != 'N', transb != 'N', m, n, k, alpha, A, lda, B, ldb, beta, C, ldc)
gemm_ptr!(transa::AbstractChar, transb::AbstractChar, m::Int, n::Int, k::Int, alpha::T, A::Ptr{T}, lda::Int, B::Ptr{T}, ldb::Int, beta::T, C::Ptr{T}, ldc::Int) where {T<:BlasComplex} =
    gemm_complex!(transa, transb, m, n, k, alpha, A, lda, B, ldb, beta, C, ldc)

function static_gemm!(transA::AbstractChar, transB::AbstractChar, alpha, A::AbstractVecOrMat, B::AbstractVecOrMat, beta, C::AbstractVecOrMat)
    T = eltype(C)
    m, n = size(C, 1), size(C, 2)
    k = transA == 'N' ? size(A, 2) : size(A, 1)
    GC.@preserve A B C begin
        gemm_ptr!(transA, transB, m, n, k, convert(T, alpha), pointer(A), max(1, stride(A, 2)), pointer(B), max(1, stride(B, 2)), convert(T, beta), pointer(C), max(1, stride(C, 2)))
    end
    return C
end

# `C = alpha * op(A) * op(A)' + beta * C` for the triangle `uplo` of the `n` by `n` matrix at `C` (the conjugate transpose for `herk`, the transpose for `syrk`): `op(A)` is `n` by `k`, it is `A` for `trans = 'N'`, and
# the transpose of `A` (`k` by `n`) for the other. By blocks of columns: what is above (or below) the diagonal block is one product, and the diagonal block is made apart and its triangle added
function rank_k_ptr!(uplo::AbstractChar, trans::AbstractChar, hermitian::Bool, alpha, A::Ptr{T}, lda::Int, n::Int, k::Int, beta, C::Ptr{T}, ldc::Int) where {T}
    a, b = convert(T, alpha), convert(T, beta)
    adj = hermitian && T <: Complex ? 'C' : 'T'
    nb = 96
    transa = trans == 'N' ? 'N' : adj
    transb = trans == 'N' ? adj : 'N'
    rows_at(r1) = trans == 'N' ? mat_at(A, lda, r1, 1) : mat_at(A, lda, 1, r1) # (the rows of `op(A)` that start at `r1`)
    for j1 in 1:nb:n
        jb = min(nb, n - j1 + 1)
        r1, r2 = uplo == 'U' ? (1, j1 - 1) : (j1 + jb, n)
        if r2 >= r1
            gemm_ptr!(transa, transb, r2 - r1 + 1, jb, k, a, rows_at(r1), lda, rows_at(j1), lda, b, mat_at(C, ldc, r1, j1), ldc)
        end
        blockc = Matrix{T}(undef, jb, jb)
        GC.@preserve blockc begin
            gemm_ptr!(transa, transb, jb, jb, k, a, rows_at(j1), lda, rows_at(j1), lda, zero(T), pointer(blockc), jb)
        end
        for j in 1:jb, i in (uplo == 'U' ? (1:j) : (j:jb))
            old = mload(C, ldc, j1 + i - 1, j1 + j - 1)
            v = iszero(b) ? blockc[i, j] : blockc[i, j] + b * old
            if hermitian && i == j && T <: Complex
                v = complex(real(v), zero(real(v))) # (the diagonal of a Hermitian matrix is real)
            end
            mstore!(C, v, ldc, j1 + i - 1, j1 + j - 1)
        end
    end
    return nothing
end
function rank_k!(uplo::AbstractChar, trans::AbstractChar, hermitian::Bool, alpha, A::AbstractVecOrMat{T}, beta, C::AbstractMatrix{T}) where {T}
    n = size(C, 1)
    k = trans == 'N' ? size(A, 2) : size(A, 1)
    GC.@preserve A C begin
        rank_k_ptr!(uplo, trans, hermitian, alpha, pointer(A), max(1, stride(A, 2)), n, k, beta, pointer(C), max(1, stride(C, 2)))
    end
    return C
end
static_syrk!(uplo::AbstractChar, trans::AbstractChar, alpha, A::AbstractVecOrMat, beta, C::AbstractMatrix) = rank_k!(uplo, trans, false, alpha, A, beta, C)
static_herk!(uplo::AbstractChar, trans::AbstractChar, alpha, A::AbstractVecOrMat, beta, C::AbstractMatrix) = rank_k!(uplo, trans, true, alpha, A, beta, C)

# the product of a symmetric or Hermitian matrix (the triangle `uplo` of `A`) and a matrix, on the left or the right: of the matrix that is made of it
function static_symm!(side::AbstractChar, uplo::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix, beta, C::AbstractMatrix)
    F = full_symmetric(A, uplo, false)
    return side == 'L' ? static_gemm!('N', 'N', alpha, F, B, beta, C) : static_gemm!('N', 'N', alpha, B, F, beta, C)
end
function static_hemm!(side::AbstractChar, uplo::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix, beta, C::AbstractMatrix)
    F = full_symmetric(A, uplo, true)
    return side == 'L' ? static_gemm!('N', 'N', alpha, F, B, beta, C) : static_gemm!('N', 'N', alpha, B, F, beta, C)
end

## triangular solves and products

# `op(A) X = B` in place, for the triangle `uplo` of `A`: blocks of rows, each solved with the vector solver and then taken out of the rows that come after it with a product
function trsm_left!(uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, m::Int, n::Int, A::Ptr{T}, lda::Int, B::Ptr{T}, ldb::Int) where {T}
    nb = 64
    forward = (uplo == 'L') == (trans == 'N') # (the first rows are solved first)
    one_ = one(T)
    if forward
        for i in 1:nb:m
            ib = min(nb, m - i + 1)
            for j in 1:n
                trsv_loop!(uplo, trans, diag, ib, mat_at(A, lda, i, i), lda, mat_at(B, ldb, i, j))
            end
            r = i + ib
            if r <= m # (`B[r:m, :] -= op(A)[r:m, i:i+ib-1] * B[i:i+ib-1, :]`)
                a = trans == 'N' ? mat_at(A, lda, r, i) : mat_at(A, lda, i, r)
                gemm_ptr!(trans, 'N', m - r + 1, n, ib, -one_, a, lda, mat_at(B, ldb, i, 1), ldb, one_, mat_at(B, ldb, r, 1), ldb)
            end
        end
    else
        for i in (m - mod(m - 1, nb)):-nb:1
            ib = min(nb, m - i + 1)
            for j in 1:n
                trsv_loop!(uplo, trans, diag, ib, mat_at(A, lda, i, i), lda, mat_at(B, ldb, i, j))
            end
            if i > 1 # (`B[1:i-1, :] -= op(A)[1:i-1, i:i+ib-1] * B[i:i+ib-1, :]`)
                a = trans == 'N' ? mat_at(A, lda, 1, i) : mat_at(A, lda, i, 1)
                gemm_ptr!(trans, 'N', i - 1, n, ib, -one_, a, lda, mat_at(B, ldb, i, 1), ldb, one_, B, ldb)
            end
        end
    end
    return nothing
end
function static_trsm!(side::AbstractChar, uplo::AbstractChar, transa::AbstractChar, diag::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix)
    m, n = size(B)
    T = eltype(B)
    a = convert(T, alpha)
    GC.@preserve A B begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        pb, ldb = pointer(B), max(1, stride(B, 2))
        if side == 'L'
            scale_matrix!(pb, ldb, m, n, a)
            trsm_left!(uplo, transa, diag, m, n, pa, lda, pb, ldb)
        else
            # `X op(A) = alpha B` is `op(A)' X' = alpha B'`: a solve from the left of the transpose of `B`, which is made (and its solution is taken back)
            #   op = N: `A' X' = alpha B'`;  op = T: `A X' = alpha B'`;  op = C: `A X^H = alpha' B^H`, the conjugates of the two
            conj_ = transa == 'C' && T <: Complex
            Bt = Matrix{T}(undef, n, m)
            for j in 1:n, i in 1:m
                v = unsafe_load(pb, (j - 1) * ldb + i)
                Bt[j, i] = conj_ ? conj(v) : v
            end
            GC.@preserve Bt begin
                scale_matrix!(pointer(Bt), n, n, m, conj_ ? conj(a) : a)
                trsm_left!(uplo, transa == 'N' ? 'T' : 'N', diag, n, m, pa, lda, pointer(Bt), n)
            end
            for j in 1:n, i in 1:m
                v = Bt[j, i]
                unsafe_store!(pb, conj_ ? conj(v) : v, (j - 1) * ldb + i)
            end
        end
    end
    return B
end
# `B = alpha * op(A) * B` or `B = alpha * B * op(A)` for the triangle of `A`: of the matrix that is made of it (the zeros, and the unit diagonal where it is one)
function static_trmm!(side::AbstractChar, uplo::AbstractChar, transa::AbstractChar, diag::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix)
    T = eltype(B)
    k = size(A, 1)
    F = zeros(T, k, k)
    for j in 1:k, i in 1:k
        (uplo == 'U' ? i <= j : i >= j) && (F[i, j] = A[i, j])
        i == j && diag == 'U' && (F[i, j] = one(T))
    end
    product = similar(B)
    if side == 'L'
        static_gemm!(transa, 'N', alpha, F, B, zero(T), product)
    else
        static_gemm!('N', transa, alpha, B, F, zero(T), product)
    end
    copyto!(B, product)
    return B
end
function static_trtrs!(uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, A::AbstractMatrix, B::AbstractVecOrMat)
    n = size(A, 1)
    if diag == 'N'
        for i in 1:n
            iszero(A[i, i]) && throw(LinearAlgebra.SingularException(i))
        end
    end
    Bm = B isa AbstractVector ? reshape(B, :, 1) : B
    static_trsm!('L', uplo, trans, diag, one(eltype(B)), A, Bm)
    return B
end

## LU and Cholesky factorizations

# the rows `k1:k2` of the `ncols` columns at `A` exchanged as `ipiv` says (`ipiv[i]` is the row, from 1, that the row `i` was exchanged with)
function laswp!(ncols::Int, A::Ptr{T}, lda::Int, k1::Int, k2::Int, ipiv::Ptr{BlasInt}, forward::Bool = true) where {T}
    for i in (forward ? (k1:k2) : (k2:-1:k1))
        p = Int(unsafe_load(ipiv, i))
        p == i && continue
        for j in 1:ncols
            a, b = (j - 1) * lda + i, (j - 1) * lda + p
            t = unsafe_load(A, a)
            unsafe_store!(A, unsafe_load(A, b), a)
            unsafe_store!(A, t, b)
        end
    end
    return nothing
end
# the LU factorization with partial pivoting of the `m` by `n` matrix at `A`, by halving the columns (LAPACK's `getrf2`): the first is factored, the rest is solved with and updated by a product, and then factored. Where
# `info` is greater than zero, the factor `U` is exactly singular (`U[info, info]` is zero)
function getrf_rec!(m::Int, n::Int, A::Ptr{T}, lda::Int, ipiv::Ptr{BlasInt}) where {T}
    (m == 0 || n == 0) && return 0
    if m == 1
        unsafe_store!(ipiv, BlasInt(1), 1)
        return iszero(unsafe_load(A, 1)) ? 1 : 0
    elseif n == 1
        p, best = 1, abs1(unsafe_load(A, 1))
        for i in 2:m
            v = abs1(unsafe_load(A, i))
            if v > best
                best, p = v, i
            end
        end
        unsafe_store!(ipiv, BlasInt(p), 1)
        pivot = unsafe_load(A, p)
        iszero(pivot) && return 1
        if p != 1
            unsafe_store!(A, unsafe_load(A, 1), p)
            unsafe_store!(A, pivot, 1)
        end
        if abs(pivot) >= floatmin(real(T)) # (the reciprocal is exact enough; for a pivot that is that small, each is divided)
            r = inv(pivot)
            @inbounds @simd for i in 2:m
                unsafe_store!(A, r * unsafe_load(A, i), i)
            end
        else
            for i in 2:m
                unsafe_store!(A, unsafe_load(A, i) / pivot, i)
            end
        end
        return 0
    end
    mn = min(m, n)
    n1 = mn ÷ 2
    n2 = n - n1
    info = getrf_rec!(m, n1, A, lda, ipiv) # (the first columns)
    a12 = mat_at(A, lda, 1, n1 + 1)
    laswp!(n2, a12, lda, 1, n1, ipiv)
    trsm_left!('L', 'N', 'U', n1, n2, A, lda, a12, lda)
    one_ = one(T)
    gemm_ptr!('N', 'N', m - n1, n2, n1, -one_, mat_at(A, lda, n1 + 1, 1), lda, a12, lda, one_, mat_at(A, lda, n1 + 1, n1 + 1), lda)
    info2 = getrf_rec!(m - n1, n2, mat_at(A, lda, n1 + 1, n1 + 1), lda, padd(ipiv, n1))
    (info == 0 && info2 > 0) && (info = info2 + n1)
    for i in n1+1:mn
        unsafe_store!(ipiv, unsafe_load(ipiv, i) + n1, i)
    end
    laswp!(n1, A, lda, n1 + 1, mn, ipiv)
    return info
end
function static_getrf!(A::AbstractMatrix{T}, ipiv::AbstractVector{BlasInt}; check::Bool = true) where {T}
    m, n = size(A)
    info = 0
    GC.@preserve A ipiv begin
        info = getrf_rec!(m, n, pointer(A), max(1, stride(A, 2)), pointer(ipiv))
    end
    return A, ipiv, convert(BlasInt, info)
end
static_getrf!(A::AbstractMatrix; check::Bool = true) = static_getrf!(A, Vector{BlasInt}(undef, min(size(A)...)); check)
function static_getrs!(trans::AbstractChar, A::AbstractMatrix, ipiv::AbstractVector{BlasInt}, B::AbstractVecOrMat)
    n = size(A, 1)
    n == size(B, 1) || throw(DimensionMismatch("B has leading dimension $(size(B, 1)), but needs $n"))
    Bm = B isa AbstractVector ? reshape(B, :, 1) : B
    nrhs = size(Bm, 2)
    GC.@preserve A ipiv B begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        pb, ldb = pointer(Bm), max(1, stride(Bm, 2))
        if trans == 'N'
            laswp!(nrhs, pb, ldb, 1, n, pointer(ipiv))
            trsm_left!('L', 'N', 'U', n, nrhs, pa, lda, pb, ldb)
            trsm_left!('U', 'N', 'N', n, nrhs, pa, lda, pb, ldb)
        else
            trsm_left!('U', trans, 'N', n, nrhs, pa, lda, pb, ldb)
            trsm_left!('L', trans, 'U', n, nrhs, pa, lda, pb, ldb)
            laswp!(nrhs, pb, ldb, 1, n, pointer(ipiv), false)
        end
    end
    return B
end
function static_getri!(A::AbstractMatrix{T}, ipiv::AbstractVector{BlasInt}) where {T}
    n = size(A, 1)
    X = zeros(T, n, n)
    for i in 1:n
        X[i, i] = one(T)
    end
    static_getrs!('N', A, ipiv, X)
    copyto!(A, X)
    return A
end
# the Cholesky factorization, by halving (LAPACK's `potrf2`): `A = L L'` or `U' U` of the triangle `uplo`. The result is `info` greater than zero where the leading minor of that order is not positive definite
function potrf_unblocked!(uplo::AbstractChar, n::Int, A::Ptr{T}, lda::Int) where {T}
    upper = uplo == 'U'
    for j in 1:n
        d = real(mload(A, lda, j, j))
        if !(d > 0)
            mstore!(A, convert(T, d), lda, j, j)
            return j
        end
        d = sqrt(d)
        mstore!(A, convert(T, d), lda, j, j)
        if upper
            for k in j+1:n # (the row `j`, and the columns after it, with the row taken out of them)
                mstore!(A, mload(A, lda, j, k) / d, lda, j, k)
            end
            for k in j+1:n
                t = mload(A, lda, j, k)
                for i in j+1:k
                    mstore!(A, mload(A, lda, i, k) - conj(mload(A, lda, j, i)) * t, lda, i, k)
                end
            end
        else
            r = inv(d)
            @inbounds @simd for i in j+1:n
                mstore!(A, r * mload(A, lda, i, j), lda, i, j)
            end
            for k in j+1:n
                axpy_loop!(mat_at(A, lda, k, k), mat_at(A, lda, k, j), -conj(mload(A, lda, k, j)), n - k + 1)
            end
        end
    end
    return 0
end
function potrf_rec!(uplo::AbstractChar, n::Int, A::Ptr{T}, lda::Int) where {T}
    n <= 24 && return potrf_unblocked!(uplo, n, A, lda)
    n1 = n ÷ 2
    n2 = n - n1
    info = potrf_rec!(uplo, n1, A, lda)
    info != 0 && return info
    a22 = mat_at(A, lda, n1 + 1, n1 + 1)
    R = real(T)
    if uplo == 'U'
        a12 = mat_at(A, lda, 1, n1 + 1)
        trsm_left!('U', 'C', 'N', n1, n2, A, lda, a12, lda)
        rank_k_ptr!('U', 'C', T <: Complex, -one(R), a12, lda, n2, n1, one(R), a22, lda)
    else
        a21 = mat_at(A, lda, n1 + 1, 1)
        trsm_right_lower_c!(n2, n1, A, lda, a21, lda)
        rank_k_ptr!('L', 'N', T <: Complex, -one(R), a21, lda, n2, n1, one(R), a22, lda)
    end
    info = potrf_rec!(uplo, n2, a22, lda)
    return info == 0 ? 0 : info + n1
end
# `X L' = B` (with the conjugate transpose of the lower triangle `L`, `n` by `n`) for the `m` by `n` block at `B`, in place: of the transpose of `B`, which is made
function trsm_right_lower_c!(m::Int, n::Int, L::Ptr{T}, ldl::Int, B::Ptr{T}, ldb::Int) where {T}
    Bh = Matrix{T}(undef, n, m)
    for j in 1:n, i in 1:m
        Bh[j, i] = conj(unsafe_load(B, (j - 1) * ldb + i))
    end
    GC.@preserve Bh begin
        trsm_left!('L', 'N', 'N', n, m, L, ldl, pointer(Bh), n)
    end
    for j in 1:n, i in 1:m
        unsafe_store!(B, conj(Bh[j, i]), (j - 1) * ldb + i)
    end
    return nothing
end
function static_potrf!(uplo::AbstractChar, A::AbstractMatrix{T}) where {T}
    n = size(A, 1)
    info = 0
    GC.@preserve A begin
        info = potrf_rec!(uplo, n, pointer(A), max(1, stride(A, 2)))
    end
    return A, convert(BlasInt, info)
end
function static_potrs!(uplo::AbstractChar, A::AbstractMatrix, B::AbstractVecOrMat)
    n = size(A, 1)
    Bm = B isa AbstractVector ? reshape(B, :, 1) : B
    GC.@preserve A B begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        pb, ldb = pointer(Bm), max(1, stride(Bm, 2))
        if uplo == 'U'
            trsm_left!('U', 'C', 'N', n, size(Bm, 2), pa, lda, pb, ldb)
            trsm_left!('U', 'N', 'N', n, size(Bm, 2), pa, lda, pb, ldb)
        else
            trsm_left!('L', 'N', 'N', n, size(Bm, 2), pa, lda, pb, ldb)
            trsm_left!('L', 'C', 'N', n, size(Bm, 2), pa, lda, pb, ldb)
        end
    end
    return B
end

# QR: Householder reflectors `H = I - tau v v'` with `v = [1; A[i+1:m, i]]`, as LAPACK has them (so that the factors are the ones that LAPACK gives)
function householder!(A::AbstractMatrix{T}, i::Integer) where {T}
    m = size(A, 1)
    alpha = A[i, i]
    xnorm = zero(real(T))
    for r in i+1:m
        xnorm += abs2(A[r, i])
    end
    xnorm = sqrt(xnorm)
    if iszero(xnorm) && iszero(imag(alpha))
        return zero(T)
    end
    beta = -copysign(sqrt(abs2(alpha) + xnorm^2), real(alpha))
    tau = T <: Complex ? complex((beta - real(alpha)) / beta, -imag(alpha) / beta) : T((beta - alpha) / beta)
    scale = inv(alpha - beta)
    for r in i+1:m
        A[r, i] *= scale
    end
    A[i, i] = beta
    return tau
end
# `A[i:end, cols] = H' * A[i:end, cols]` (or `H *`) with the reflector that is in column `i` of `V`
function reflect_left!(C::AbstractMatrix, V::AbstractMatrix, i::Integer, tau, cols, adjoint::Bool)
    iszero(tau) && return C
    m = size(V, 1)
    t = adjoint ? conj(tau) : tau
    for j in cols
        w = C[i, j]
        for r in i+1:m
            w += conj(V[r, i]) * C[r, j]
        end
        w *= t
        C[i, j] -= w
        for r in i+1:m
            C[r, j] -= V[r, i] * w
        end
    end
    return C
end
function reflect_right!(C::AbstractMatrix, V::AbstractMatrix, i::Integer, tau, adjoint::Bool)
    iszero(tau) && return C
    n = size(V, 1)
    t = adjoint ? conj(tau) : tau
    for r in 1:size(C, 1)
        w = C[r, i]
        for k in i+1:n
            w += C[r, k] * V[k, i]
        end
        w *= t
        C[r, i] -= w
        for k in i+1:n
            C[r, k] -= w * conj(V[k, i])
        end
    end
    return C
end
function static_geqp3!(A::AbstractMatrix{T}, jpvt::AbstractVector{BlasInt}, tau::AbstractVector{T}) where {T}
    m, n = size(A)
    for j in 1:n
        jpvt[j] = j
    end
    for i in 1:min(m, n)
        # (the column with the largest norm of what is left of it)
        best, p = -one(real(T)), i
        for j in i:n
            nrm = zero(real(T))
            for r in i:m
                nrm += abs2(A[r, j])
            end
            if nrm > best
                best, p = nrm, j
            end
        end
        if p != i
            for r in 1:m
                A[r, i], A[r, p] = A[r, p], A[r, i]
            end
            jpvt[i], jpvt[p] = jpvt[p], jpvt[i]
        end
        tau[i] = householder!(A, i)
        reflect_left!(A, A, i, tau[i], i+1:n, true)
    end
    return A, tau, jpvt
end
static_geqp3!(A::AbstractMatrix{T}, jpvt::AbstractVector{BlasInt}) where {T} = static_geqp3!(A, jpvt, Vector{T}(undef, min(size(A)...)))
static_geqp3!(A::AbstractMatrix) = static_geqp3!(A, zeros(BlasInt, size(A, 2)))
function static_ormqr!(side::AbstractChar, trans::AbstractChar, A::AbstractMatrix, tau::AbstractVector, C::AbstractMatrix)
    k = length(tau)
    adjoint = trans != 'N'
    if side == 'L'
        for i in (adjoint ? (1:k) : (k:-1:1))
            reflect_left!(C, A, i, tau[i], 1:size(C, 2), adjoint)
        end
    else
        for i in (adjoint ? (k:-1:1) : (1:k))
            reflect_right!(C, A, i, tau[i], adjoint)
        end
    end
    return C
end
# the incremental estimate of the condition number (`dlaic1`), for real numbers
function static_laic1!(job::Integer, x::AbstractVector{T}, sest::T, w::AbstractVector{T}, gamma::T) where {T<:Union{Float32,Float64}}
    eps = Base.eps(T) / 2
    alpha = zero(T)
    for i in eachindex(x)
        alpha += x[i] * w[i]
    end
    absalp, absgam, absest = abs(alpha), abs(gamma), abs(sest)
    s = c = sestpr = zero(T)
    if job == 1
        if iszero(sest)
            s1 = max(absgam, absalp)
            if iszero(s1)
                s, c, sestpr = zero(T), one(T), zero(T)
            else
                s, c = alpha / s1, gamma / s1
                tmp = sqrt(s * s + c * c)
                s /= tmp
                c /= tmp
                sestpr = s1 * tmp
            end
        elseif absgam <= eps * absest
            s, c = one(T), zero(T)
            tmp = max(absest, absalp)
            s1, s2 = absest / tmp, absalp / tmp
            sestpr = tmp * sqrt(s1 * s1 + s2 * s2)
        elseif absalp <= eps * absest
            s1, s2 = absgam, absest
            if s1 <= s2
                s, c, sestpr = one(T), zero(T), s2
            else
                s, c, sestpr = zero(T), one(T), s1
            end
        elseif absest <= eps * absalp || absest <= eps * absgam
            s1, s2 = absgam, absalp
            if s1 <= s2
                tmp = s1 / s2
                s = sqrt(one(T) + tmp * tmp)
                sestpr = s2 * s
                c = (gamma / s2) / s
                s = copysign(one(T), alpha) / s
            else
                tmp = s2 / s1
                c = sqrt(one(T) + tmp * tmp)
                sestpr = s1 * c
                s = (alpha / s1) / c
                c = copysign(one(T), gamma) / c
            end
        else
            zeta1, zeta2 = alpha / absest, gamma / absest
            b = (one(T) - zeta1 * zeta1 - zeta2 * zeta2) / 2
            c = zeta1 * zeta1
            t = b > 0 ? c / (b + sqrt(b * b + c)) : sqrt(b * b + c) - b
            sine, cosine = -zeta1 / t, -zeta2 / (one(T) + t)
            tmp = sqrt(sine * sine + cosine * cosine)
            s, c = sine / tmp, cosine / tmp
            sestpr = sqrt(t + one(T)) * absest
        end
    else
        if iszero(sest)
            sestpr = zero(T)
            if max(absgam, absalp) == 0
                sine, cosine = one(T), zero(T)
            else
                sine, cosine = -gamma, alpha
            end
            s1 = max(abs(sine), abs(cosine))
            s, c = sine / s1, cosine / s1
            tmp = sqrt(s * s + c * c)
            s /= tmp
            c /= tmp
        elseif absgam <= eps * absest
            s, c, sestpr = zero(T), one(T), absgam
        elseif absalp <= eps * absest
            s1, s2 = absgam, absest
            if s1 <= s2
                s, c, sestpr = zero(T), one(T), s1
            else
                s, c, sestpr = one(T), zero(T), s2
            end
        elseif absest <= eps * absalp || absest <= eps * absgam
            s1, s2 = absgam, absalp
            if s1 <= s2
                tmp = s1 / s2
                c = sqrt(one(T) + tmp * tmp)
                sestpr = absest * (tmp / c)
                s = -(gamma / s2) / c
                c = copysign(one(T), alpha) / c
            else
                tmp = s2 / s1
                s = sqrt(one(T) + tmp * tmp)
                sestpr = absest / s
                c = (alpha / s1) / s
                s = -copysign(one(T), gamma) / s
            end
        else
            zeta1, zeta2 = alpha / absest, gamma / absest
            norma = max(one(T) + zeta1 * zeta1 + abs(zeta1 * zeta2), abs(zeta1 * zeta2) + zeta2 * zeta2)
            test = one(T) + 2 * (zeta1 - zeta2) * (zeta1 + zeta2)
            if test >= 0
                b = (zeta1 * zeta1 + zeta2 * zeta2 + one(T)) / 2
                c = zeta2 * zeta2
                t = c / (b + sqrt(abs(b * b - c)))
                sine, cosine = zeta1 / (one(T) - t), -zeta2 / t
                sestpr = sqrt(t + 4 * eps * eps * norma) * absest
            else
                b = (zeta2 * zeta2 + zeta1 * zeta1 - one(T)) / 2
                c = zeta1 * zeta1
                t = b >= 0 ? -c / (b + sqrt(b * b + c)) : b - sqrt(b * b + c)
                sine, cosine = -zeta1 / t, -zeta2 / (one(T) + t)
                sestpr = sqrt(one(T) + t + 4 * eps * eps * norma) * absest
            end
            tmp = sqrt(sine * sine + cosine * cosine)
            s, c = sine / tmp, cosine / tmp
        end
    end
    return sestpr, s, c
end
# (the least squares problems of matrices that have not the rank of their size are not solved here)
static_tzrzf!(A::AbstractMatrix) = error("least squares problems of rank deficient matrices are not yet supported in pure Julia")
static_ormrz!(side::AbstractChar, trans::AbstractChar, A::AbstractMatrix, tau::AbstractVector, C::AbstractMatrix) = error("least squares problems of rank deficient matrices are not yet supported in pure Julia")

## Eigenvalue problems of symmetric and Hermitian matrices, and of symmetric tridiagonal ones (included by `StaticRuntimeLinearAlgebraExt.jl`)
#
# LAPACK reduces a matrix to the tridiagonal form by Householder reflectors (`sytrd`, `hetrd`), and finds the eigenvalues and vectors of that with an implicit QL iteration (`steqr`) or by
# the methods that it has for them (`stemr`: the representations that are relatively robust; `stedc`: divide and conquer). Here the first is the same (the reflectors are the ones that LAPACK has, and so are
# the tridiagonal matrix and the factors that `hetrd!` gives), and the second is the implicit QL iteration, which gives the eigenvalues to the accuracy of the matrix (not to the relative accuracy of each, which
# `stemr` has for tridiagonal matrices that define their eigenvalues better than that), and the eigenvectors that it has are orthonormal to rounding. Which of `syev!`, `syevd!` and `syevr!` is called does not change what is done.

using LinearAlgebra: LAPACKException, PosDefException, checksquare, norm, I, tril, triu

# the Hermitian matrix of which the triangle `uplo` is stored, in full
function full_hermitian(A::AbstractMatrix{T}, uplo::AbstractChar) where {T}
    n = size(A, 1)
    F = Matrix{T}(undef, n, n)
    for j in 1:n, i in 1:n
        F[i, j] = (uplo == 'L' ? i >= j : i <= j) ? A[i, j] : conj(A[j, i])
        i == j && (F[i, j] = real(F[i, j]))
    end
    return F
end

# the reflector `H = I - tau * [1; v] * [1; v]'` with `H' * [alpha; x] = [beta; 0]` (`larfg`: `beta` is real): the vector `x` is made `v`, and `beta` and `tau` are returned
function larfg!(alpha::T, x::AbstractVector{T}) where {T}
    R = real(T)
    xnorm = isempty(x) ? zero(R) : norm(x)
    iszero(xnorm) && iszero(imag(alpha)) && return alpha, zero(T)
    beta = -copysign(sqrt(abs2(alpha) + xnorm^2), real(alpha))
    tau = T <: Complex ? complex((beta - real(alpha)) / beta, -imag(alpha) / beta) : convert(T, (beta - alpha) / beta)
    scale = inv(alpha - beta)
    for i in eachindex(x)
        x[i] *= scale
    end
    return convert(T, beta), tau
end

# `w = tau * A[r0:r0+m-1, r0:r0+m-1] * v` for the Hermitian matrix of which the triangle `uplo` is stored (the diagonal is real)
function hermitian_matvec!(w::AbstractVector{T}, A::AbstractMatrix{T}, r0::Int, m::Int, uplo::AbstractChar, v::AbstractVector{T}, tau::T) where {T}
    fill!(w, zero(T))
    @inbounds for k in 1:m
        vk = v[k]
        if uplo == 'L'
            w[k] += real(A[r0+k-1, r0+k-1]) * vk
            for j in k+1:m
                a = A[r0+j-1, r0+k-1]
                w[j] += a * vk
                w[k] += conj(a) * v[j]
            end
        else
            w[k] += real(A[r0+k-1, r0+k-1]) * vk
            for j in 1:k-1
                a = A[r0+j-1, r0+k-1]
                w[j] += a * vk
                w[k] += conj(a) * v[j]
            end
        end
    end
    @inbounds for j in 1:m
        w[j] *= tau
    end
    return w
end

# `A -= v * w' + w * v'` on the triangle `uplo` of the `m` by `m` block of `A` that starts at `r0`
function hermitian_rank2!(A::AbstractMatrix{T}, r0::Int, m::Int, uplo::AbstractChar, v::AbstractVector{T}, w::AbstractVector{T}) where {T}
    @inbounds for k in 1:m
        for j in (uplo == 'L' ? (k:m) : (1:k))
            A[r0+j-1, r0+k-1] -= v[j] * conj(w[k]) + w[j] * conj(v[k])
        end
        T <: Complex && (A[r0+k-1, r0+k-1] = real(A[r0+k-1, r0+k-1]))
    end
end

# the reduction to a real symmetric tridiagonal matrix `T = Q' * A * Q` (`hetd2`): the reflectors replace the triangle of `A` that is not the diagonal and the one next to it, the diagonal is `d`, the one next to it
# is `e`, and `tau` are the factors of the reflectors
function static_hetrd!(uplo::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    n = checksquare(A)
    R = real(T)
    d = zeros(R, n)
    e = zeros(R, max(n - 1, 0))
    tau = zeros(T, max(n - 1, 0))
    n == 0 && return A, tau, d, e
    if uplo == 'L'
        T <: Complex && (A[1, 1] = real(A[1, 1]))
        for i in 1:n-1
            m = n - i
            beta, taui = larfg!(A[i+1, i], i + 1 < n ? view(A, i+2:n, i) : view(A, 1:0, i))
            e[i] = real(beta)
            if !iszero(taui)
                A[i+1, i] = one(T)
                v = view(A, i+1:n, i)
                w = Vector{T}(undef, m)
                hermitian_matvec!(w, A, i + 1, m, 'L', v, taui)
                s = zero(T)
                for j in 1:m
                    s += conj(w[j]) * v[j]
                end
                a2 = -(taui * s) / 2
                for j in 1:m
                    w[j] += a2 * v[j]
                end
                hermitian_rank2!(A, i + 1, m, 'L', v, w)
            elseif T <: Complex
                A[i+1, i+1] = real(A[i+1, i+1])
            end
            A[i+1, i] = convert(T, e[i])
            d[i] = real(A[i, i])
            tau[i] = taui
        end
        d[n] = real(A[n, n])
    else
        T <: Complex && (A[n, n] = real(A[n, n]))
        for i in n-1:-1:1
            beta, taui = larfg!(A[i, i+1], view(A, 1:i-1, i + 1))
            e[i] = real(beta)
            if !iszero(taui)
                A[i, i+1] = one(T)
                v = view(A, 1:i, i + 1)
                w = Vector{T}(undef, i)
                hermitian_matvec!(w, A, 1, i, 'U', v, taui)
                s = zero(T)
                for j in 1:i
                    s += conj(w[j]) * v[j]
                end
                a2 = -(taui * s) / 2
                for j in 1:i
                    w[j] += a2 * v[j]
                end
                hermitian_rank2!(A, 1, i, 'U', v, w)
            elseif T <: Complex
                A[i, i] = real(A[i, i])
            end
            A[i, i+1] = convert(T, e[i])
            d[i+1] = real(A[i+1, i+1])
            tau[i] = taui
        end
        d[1] = real(A[1, 1])
    end
    return A, tau, d, e
end

# the reflectors of `hetrd!`, as the vectors that they are made of and their factors, in the order that `Q` is the product of them (`Q = H(1) * ... * H(n-1)` for `'L'`, and `Q = H(n-1) * ... * H(1)` for `'U'`)
function tridiagonal_reflectors(uplo::AbstractChar, A::AbstractMatrix{T}, tau::AbstractVector{T}) where {T}
    n = size(A, 1)
    out = Tuple{Vector{T},T,UnitRange{Int}}[]
    if uplo == 'L'
        for i in 1:n-1
            v = T[one(T); A[i+2:n, i]]
            push!(out, (v, tau[i], i+1:n))
        end
    else
        for i in n-1:-1:1 # (`H(i)` has `v(i) = 1` and `v(1:i-1)` in column `i + 1`)
            v = T[A[1:i-1, i+1]; one(T)]
            push!(out, (v, tau[i], 1:i))
        end
    end
    return out
end
# `C = H * C` (`H = I - tau v v'`), for the rows `rows` of `C`, or `C = C * H` for its columns: `tau` is conjugated for `H'`
function apply_reflector!(side::AbstractChar, C::AbstractMatrix{T}, v::AbstractVector{T}, tau::T, rows::UnitRange{Int}) where {T}
    iszero(tau) && return C
    if side == 'L'
        for j in 1:size(C, 2)
            s = zero(T)
            @inbounds for (k, r) in enumerate(rows)
                s += conj(v[k]) * C[r, j]
            end
            s *= tau
            @inbounds for (k, r) in enumerate(rows)
                C[r, j] -= v[k] * s
            end
        end
    else
        for i in 1:size(C, 1)
            s = zero(T)
            @inbounds for (k, r) in enumerate(rows)
                s += C[i, r] * v[k]
            end
            s *= tau
            @inbounds for (k, r) in enumerate(rows)
                C[i, r] -= s * conj(v[k])
            end
        end
    end
    return C
end
function static_ormtr!(side::AbstractChar, uplo::AbstractChar, trans::AbstractChar, A::AbstractMatrix{T}, tau::AbstractVector{T}, C::AbstractMatrix{T}) where {T<:BlasFloat}
    refl = tridiagonal_reflectors(uplo, A, tau)
    adjoint = trans != 'N'
    # `Q * C = H1 (H2 (... C))`: the last is applied first; for `Q' * C` the first; `C * Q = ((C H1) H2) ...`, and `C * Q'` with the last first
    order = (side == 'L') != adjoint ? reverse(refl) : refl
    for (v, t, rows) in order
        apply_reflector!(side, C, v, adjoint ? conj(t) : t, rows)
    end
    return C
end
# `Q` of `hetrd!`, in `A`
function static_orgtr!(uplo::AbstractChar, A::AbstractMatrix{T}, tau::AbstractVector{T}) where {T<:BlasFloat}
    n = size(A, 1)
    refl = tridiagonal_reflectors(uplo, A, tau)
    Q = Matrix{T}(I, n, n)
    for (v, t, rows) in reverse(refl)
        apply_reflector!('L', Q, v, t, rows)
    end
    copyto!(A, Q)
    return A
end

# The eigenvalues of the symmetric tridiagonal matrix of the diagonal `d` and the off-diagonal `e0` (which is `e0[i]` between the rows `i` and `i + 1`), in ascending order in `d`, by the implicit QL
# iteration with shifts (`tql2` of EISPACK, which `steqr` is of LAPACK): and the rotations that it makes are applied to the columns of `V`, which are then the eigenvectors (of the matrix that `V` was made
# of the tridiagonal form: the identity, for the matrix itself). Returns the index of the eigenvalue that did not converge, or 0.
function tridiagonal_ql!(d::AbstractVector{R}, e0::AbstractVector{R}, V::Union{Nothing,AbstractMatrix}) where {R<:AbstractFloat}
    n = length(d)
    e = zeros(R, n + 1)
    for i in 1:n-1
        e[i] = e0[i]
    end
    f = zero(R)
    tst1 = zero(R)
    epsilon = eps(R)
    for l in 1:n
        tst1 = max(tst1, abs(d[l]) + abs(e[l]))
        m = l
        while m < n && abs(e[m]) > epsilon * tst1
            m += 1
        end
        if m > l
            iter = 0
            while true
                iter += 1
                iter > 60 && return l
                g = d[l]
                p = (d[l+1] - g) / (2 * e[l])
                r = hypot(p, one(R))
                p < 0 && (r = -r)
                d[l] = e[l] / (p + r)
                d[l+1] = e[l] * (p + r)
                dl1 = d[l+1]
                h = g - d[l]
                for i in l+2:n
                    d[i] -= h
                end
                f += h
                p = d[m]
                c = one(R); c2 = c; c3 = c
                el1 = e[l+1]
                s = zero(R); s2 = zero(R)
                for i in m-1:-1:l
                    c3 = c2
                    c2 = c
                    s2 = s
                    g = c * e[i]
                    h = c * p
                    r = hypot(p, e[i])
                    e[i+1] = s * r
                    s = e[i] / r
                    c = p / r
                    p = c * d[i] - s * g
                    d[i+1] = h + s * (c * g + s * d[i])
                    if V !== nothing
                        @inbounds for k in 1:size(V, 1)
                            t = V[k, i+1]
                            V[k, i+1] = s * V[k, i] + c * t
                            V[k, i] = c * V[k, i] - s * t
                        end
                    end
                end
                p = -s * s2 * c3 * el1 * e[l] / dl1
                e[l] = s * p
                d[l] = c * p
                abs(e[l]) <= epsilon * tst1 && break
            end
        end
        d[l] += f
        e[l] = zero(R)
    end
    # ascending
    for i in 1:n-1
        k = i
        p = d[i]
        for j in i+1:n
            if d[j] < p
                k = j
                p = d[j]
            end
        end
        if k != i
            d[k] = d[i]
            d[i] = p
            if V !== nothing
                @inbounds for r in 1:size(V, 1)
                    V[r, i], V[r, k] = V[r, k], V[r, i]
                end
            end
        end
    end
    return 0
end

# the indices of the eigenvalues (ascending in `w`) that `range` asks for: all, those in `(vl, vu]`, or the `il`th to the `iu`th
function selected_eigenvalues(w::AbstractVector, range::AbstractChar, vl, vu, il::Integer, iu::Integer)
    range in ('A', 'V', 'I') || throw(ArgumentError("range must be 'A', 'V' or 'I', but $range was passed"))
    n = length(w)
    if range == 'A'
        return collect(1:n)
    elseif range == 'V'
        vl < vu || throw(ArgumentError("vl must be less than vu"))
        return [i for i in 1:n if vl < w[i] <= vu]
    end
    (1 <= il <= max(iu, 1) && iu <= n) || (n == 0 && il == 1 && iu == 0) || throw(ArgumentError("invalid index range: il = $il, iu = $iu for n = $n"))
    return collect(il:iu)
end

# eigenvalues, and the eigenvectors of the Hermitian matrix of which the triangle `uplo` of `A` is stored, and what was asked of them
function hermitian_eigen!(jobz::AbstractChar, uplo::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    jobz in ('N', 'V') || throw(ArgumentError("jobz must be 'N' or 'V', but $jobz was passed"))
    uplo in ('U', 'L') || throw(ArgumentError("uplo must be 'U' or 'L', but $uplo was passed"))
    n = checksquare(A)
    _, tau, d, e = static_hetrd!(uplo, A)
    V = nothing
    if jobz == 'V'
        V = copy(A)
        static_orgtr!(uplo, V, tau)
    end
    info = tridiagonal_ql!(d, e, V)
    info == 0 || throw(LAPACKException(info))
    return d, V
end
function static_syevr!(jobz::AbstractChar, range::AbstractChar, uplo::AbstractChar, A::AbstractMatrix{T}, vl::Real, vu::Real, il::Integer, iu::Integer, abstol::Real) where {T<:BlasFloat}
    n = checksquare(A)
    w, V = hermitian_eigen!(jobz, uplo, A)
    sel = selected_eigenvalues(w, range, vl, vu, il, iu)
    return w[sel], jobz == 'V' ? V[:, sel] : Matrix{T}(undef, n, 0)
end
static_syevr!(jobz::AbstractChar, A::AbstractMatrix) = static_syevr!(jobz, 'A', 'U', A, 0.0, 0.0, 0, 0, -1.0)
function static_syev!(jobz::AbstractChar, uplo::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    w, V = hermitian_eigen!(jobz, uplo, A)
    V === nothing || copyto!(A, V)
    return w, A
end
static_syevd!(jobz::AbstractChar, uplo::AbstractChar, A::AbstractMatrix) = static_syev!(jobz, uplo, A)

# the generalized problem of a symmetric (Hermitian) matrix and a positive definite one: `A x = lambda B x` (`itype` 1), `A B x = lambda x` (2), `B A x = lambda x` (3). `B` is factored (`B = L L'`, or `U' U`), the problem
# is made into the standard one of `C` (`sygst`), and the eigenvectors of that are taken back
function static_sygvd!(itype::Integer, jobz::AbstractChar, uplo::AbstractChar, A::AbstractMatrix{T}, B::AbstractMatrix{T}) where {T<:BlasFloat}
    itype in 1:3 || throw(ArgumentError("itype must be 1, 2 or 3, but $itype was passed"))
    n = checksquare(A)
    n == checksquare(B) || throw(DimensionMismatch("dimensions of A, ($n,$n), and B, ($(checksquare(B)),$(checksquare(B))), must match"))
    _, info = static_potrf!(uplo, B)
    info == 0 || throw(PosDefException(info))
    F = full_hermitian(A, uplo)
    one_, zero_ = one(T), zero(T)
    low = uplo == 'L'
    Fac = low ? tril(B) : triu(B) # (the factor: `L`, or `U`)
    if itype == 1 # C = inv(L) A inv(L'), or inv(U') A inv(U)
        static_trsm!('L', uplo, low ? 'N' : 'C', 'N', one_, Fac, F)
        static_trsm!('R', uplo, low ? 'C' : 'N', 'N', one_, Fac, F)
    else          # C = L' A L, or U A U'
        P = similar(F)
        static_gemm!(low ? 'C' : 'N', 'N', one_, Fac, F, zero_, P)
        static_gemm!('N', low ? 'N' : 'C', one_, P, Fac, zero_, F)
    end
    for j in 1:n, i in 1:j # (the matrix is Hermitian: what rounding made different is not)
        v = (F[i, j] + conj(F[j, i])) / 2
        F[i, j] = v
        F[j, i] = conj(v)
    end
    w, V = hermitian_eigen!(jobz, 'L', F)
    if jobz == 'V'
        if itype == 3 # x = L y, or U' y
            static_trmm!('L', uplo, low ? 'N' : 'C', 'N', one_, Fac, V)
        else          # x = inv(L') y, or inv(U) y
            static_trsm!('L', uplo, low ? 'C' : 'N', 'N', one_, Fac, V)
        end
        copyto!(A, V)
    end
    return w, A, B
end

## symmetric tridiagonal matrices

static_stev!(job::AbstractChar, dv::AbstractVector{R}, ev::AbstractVector{R}) where {R<:BlasReal} = begin
    n = length(dv)
    job in ('N', 'V') || throw(ArgumentError("job must be 'N' or 'V', but $job was passed"))
    length(ev) == n - 1 || length(ev) == n || throw(DimensionMismatch("ev has length $(length(ev)) but needs $(n - 1)"))
    V = job == 'V' ? Matrix{R}(I, n, n) : nothing
    info = tridiagonal_ql!(dv, ev, V)
    info == 0 || throw(LAPACKException(info))
    dv, V === nothing ? Matrix{R}(undef, n, 0) : V
end
function static_stegr!(jobz::AbstractChar, range::AbstractChar, dv::AbstractVector{R}, ev::AbstractVector{R}, vl::Real, vu::Real, il::Integer, iu::Integer) where {R<:BlasReal}
    n = length(dv)
    w = copy(dv)
    V = jobz == 'V' ? Matrix{R}(I, n, n) : nothing
    info = tridiagonal_ql!(w, ev, V)
    info == 0 || throw(LAPACKException(info))
    sel = selected_eigenvalues(w, range, vl, vu, il, iu)
    return w[sel], V === nothing ? Matrix{R}(undef, n, 0) : V[:, sel]
end
# the blocks of the matrix: where the off-diagonal is zero (`isplit` is the last row of each block)
function tridiagonal_splits(dv::AbstractVector{R}, ev::AbstractVector{R}) where {R}
    n = length(dv)
    splits = Int[]
    for i in 1:n-1
        iszero(ev[i]) && push!(splits, i)
    end
    push!(splits, n)
    return splits
end
function static_stebz!(range::AbstractChar, order::AbstractChar, vl::R, vu::R, il::Integer, iu::Integer, abstol::Real, dv::AbstractVector{R}, ev::AbstractVector{R}) where {R<:BlasReal}
    order in ('B', 'E') || throw(ArgumentError("order must be 'B' or 'E', but $order was passed"))
    n = length(dv)
    splits = tridiagonal_splits(dv, ev)
    values = R[]
    blocks = BlasInt[]
    first_row = 1
    for (b, last_row) in enumerate(splits)
        m = last_row - first_row + 1
        w = copy(dv[first_row:last_row])
        info = tridiagonal_ql!(w, ev[first_row:last_row-1], nothing)
        info == 0 || throw(LAPACKException(info))
        append!(values, w)
        append!(blocks, fill(BlasInt(b), m))
        first_row = last_row + 1
    end
    global_order = sortperm(values)
    sorted = values[global_order]
    sel = selected_eigenvalues(sorted, range, vl, vu, il, iu)
    chosen = global_order[sel] # (indices in `values`)
    # `order = 'B'`: by block, and by value in each; `'E'`: by value
    chosen = order == 'B' ? sort!(chosen; by = i -> (blocks[i], values[i])) : sort!(chosen; by = i -> values[i])
    return values[chosen], blocks[chosen], BlasInt.(splits)
end
# eigenvectors for the eigenvalues `w_in` of the tridiagonal matrix (each of the block that `iblock_in` says): the vectors of the block, taken for the eigenvalue of the block that is the nearest, extended with zeros
function static_stein!(dv::AbstractVector{R}, ev_in::AbstractVector{R}, w_in::AbstractVector{R}, iblock_in::AbstractVector{BlasInt}, isplit_in::AbstractVector{BlasInt}) where {R<:BlasReal}
    n = length(dv)
    m = length(w_in)
    Z = zeros(R, n, m)
    first_row = 1
    for (b, last_row) in enumerate(isplit_in)
        last_row = Int(last_row)
        rows = first_row:last_row
        mb = length(rows)
        wanted = [k for k in 1:m if iblock_in[k] == b]
        if !isempty(wanted)
            w = copy(dv[rows])
            V = Matrix{R}(I, mb, mb)
            info = tridiagonal_ql!(w, ev_in[first_row:last_row-1], V)
            info == 0 || throw(LAPACKException(info))
            used = falses(mb)
            for k in wanted
                best, bj = Inf, 0
                for j in 1:mb
                    used[j] && continue
                    dist = abs(w[j] - w_in[k])
                    dist < best && ((best, bj) = (dist, j))
                end
                bj == 0 && (bj = argmin(abs.(w .- w_in[k])))
                used[bj] = true
                for (r, row) in enumerate(rows)
                    Z[row, k] = V[r, bj]
                end
            end
        end
        first_row = last_row + 1
    end
    return Z
end


## The rest of the BLAS and LAPACK that `LinearAlgebra` calls on common paths (`axpby!`, `copytrito!`, `rot!`, ...)

# `Y = a * X + b * Y` (`axpby!`): where `b` is zero `Y` is not read, as the library's
function static_axpby!(n::Integer, a, X, incx::Integer, b, Y, incy::Integer)
    GC.@preserve X Y begin
        px, py = ptr(X), ptr(Y)
        T = eltype(py)
        alpha, beta = convert(T, a), convert(T, b)
        ix, iy = static_start(n, incx), static_start(n, incy)
        for i in 0:Int(n)-1
            x = unsafe_load(px, ix + i * incx + 1)
            y = iszero(beta) ? zero(T) : beta * unsafe_load(py, iy + i * incy + 1)
            unsafe_store!(py, alpha * x + y, iy + i * incy + 1)
        end
    end
    return Y
end
function static_axpby!(a::Number, X::AbstractArray, b::Number, Y::AbstractArray)
    length(X) == length(Y) || throw(DimensionMismatch("x has length $(length(X)), but y has length $(length(Y))"))
    return static_axpby!(length(X), a, X, stride(X, 1), b, Y, stride(Y, 1))
end

function static_blascopy!(n::Integer, X, incx::Integer, Y, incy::Integer)
    GC.@preserve X Y begin
        px, py = ptr(X), ptr(Y)
        ix, iy = static_start(n, incx), static_start(n, incy)
        for i in 0:Int(n)-1
            unsafe_store!(py, unsafe_load(px, ix + i * incx + 1), iy + i * incy + 1)
        end
    end
    return Y
end

# the index of the first element of the largest `abs` (`|re| + |im|` for complex numbers, as the library's), and 0 where there is none
function static_iamax(n::Integer, X, incx::Integer)
    (n < 1 || incx <= 0) && return BlasInt(0)
    GC.@preserve X begin
        px = ptr(X)
        best, k = -one(real(eltype(px))), 0
        for i in 0:Int(n)-1
            x = unsafe_load(px, i * incx + 1)
            m = abs(real(x)) + abs(imag(x))
            if m > best
                best, k = m, i + 1
            end
        end
    end
    return BlasInt(k)
end
static_iamax(X::AbstractArray) = static_iamax(length(X), X, stride(X, 1))

# the plane rotation `x = c x + s y`, `y = c y - s x`
function static_rot!(n::Integer, X, incx::Integer, Y, incy::Integer, c, s)
    GC.@preserve X Y begin
        px, py = ptr(X), ptr(Y)
        T = eltype(px)
        ix, iy = static_start(n, incx), static_start(n, incy)
        for i in 0:Int(n)-1
            x = unsafe_load(px, ix + i * incx + 1)
            y = unsafe_load(py, iy + i * incy + 1)
            unsafe_store!(px, c * x + s * y, ix + i * incx + 1)
            unsafe_store!(py, c * y - s * x, iy + i * incy + 1)
        end
    end
    return X, Y
end

# `A += alpha * x * x.'` (`syr!`), or `x * x'` with a real `alpha` and a real diagonal (`her!`), on the triangle `uplo`
function rank_one_update!(uplo::AbstractChar, alpha, x::AbstractVector, A::AbstractMatrix, hermitian::Bool)
    n = checksquare(A)
    length(x) == n || throw(DimensionMismatch("A has size ($n,$n), but x has length $(length(x))"))
    T = eltype(A)
    a = convert(T, alpha)
    for j in 1:n
        xj = hermitian ? conj(x[j]) : x[j]
        for i in (uplo == 'U' ? (1:j) : (j:n))
            A[i, j] += a * x[i] * xj
        end
        hermitian && (A[j, j] = real(A[j, j]))
    end
    return A
end
static_syr!(uplo::AbstractChar, alpha::Real, x::AbstractVector, A::AbstractMatrix) = rank_one_update!(uplo, alpha, x, A, false)
static_syr!(uplo::AbstractChar, alpha::Number, x::AbstractVector, A::AbstractMatrix) = rank_one_update!(uplo, alpha, x, A, false)
static_her!(uplo::AbstractChar, alpha::Real, x::AbstractVector, A::AbstractMatrix) = rank_one_update!(uplo, alpha, x, A, true)

# `b = op(A) * b` for the triangle `uplo` of `A` (`trmv!`)
function static_trmv!(uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, A::AbstractMatrix, b::AbstractVector)
    n = checksquare(A)
    length(b) == n || throw(DimensionMismatch("A has size ($n,$n), but b has length $(length(b))"))
    T = eltype(b)
    x = collect(b)
    unit = diag == 'U'
    upper = uplo == 'U'
    for i in 1:n
        s = zero(T)
        for j in 1:n
            # element `(r, c)` of `op(A)` is `A[r, c]` for 'N', and `A[c, r]` (conjugated for 'C') otherwise
            r, c = trans == 'N' ? (i, j) : (j, i)
            (upper ? r <= c : r >= c) || continue
            a = r == c && unit ? one(T) : A[r, c]
            trans == 'C' && (a = conj(a))
            s += a * x[j]
        end
        b[i] = s
    end
    return b
end

# the triangle `uplo` of `A` copied to `B` (`lacpy!`), or all of it
function static_lacpy!(B::AbstractMatrix, A::AbstractMatrix, uplo::AbstractChar)
    m, n = size(A)
    (size(B, 1) >= m && size(B, 2) >= n) || throw(DimensionMismatch("B has size $(size(B)), but A has size $(size(A))"))
    for j in 1:n
        rows = uplo == 'U' ? (1:min(j, m)) : uplo == 'L' ? (j:m) : (1:m)
        for i in rows
            B[i, j] = A[i, j]
        end
    end
    return B
end

# one thread, whatever is asked
static_set_num_threads(args...; kwargs...) = nothing
static_get_num_threads(args...; kwargs...) = 1

## The functions that have no replacement in Julia

# The functions of BLAS and LAPACK that are called with a library: in a program for a target that cannot load one (WebAssembly, another system or architecture than the host's: `libraries` is `:replace` there, unless it is
# given), the functions that have no replacement written in Julia are these, which say so (the table `:cross`, which is where `replace_on_target!` finds a function for any target that is not the host's, after `:replace`).
const LIBRARY_FUNCTIONS = let found = Pair{Module,Symbol}[]
    for (M, wanted) in ((BLAS, name -> endswith(string(name), "!") || name in (:dot, :dotc, :dotu, :nrm2, :asum, :iamax, :get_config) || startswith(string(name), "lbt_")),
                        (LAPACK, name -> (endswith(string(name), "!") && !startswith(string(name), "_")) || name === :version))
        for name in names(M; all = true)
            s = string(name)
            (startswith(s, "#") || startswith(s, "@") || name in (:eval, :include)) && continue
            isdefined(M, name) && getfield(M, name) isa Function && wanted(name) && push!(found, M => name)
        end
    end
    found
end
for (M, name) in LIBRARY_FUNCTIONS
    stub = Symbol("no_library_", M, "_", name)
    message = "$(M).$(name) is a function of a library: a program for this target cannot load one, and `libraries = :replace` has no replacement written in Julia for it. " *
              "(What has one: matrix and vector products, `lu`, `cholesky`, `qr`, `\\`, `inv`, `det`, the eigenproblems of symmetric and Hermitian matrices, and triangular solves. Make the program with `libraries = :replace`: see `libraries` in the documentation of `compile_executable`.)"
    @eval $stub(args...; kwargs...) = error($message)
end

function __init__()
    for (f, g) in ((BLAS.dot, static_dot), (BLAS.dotc, static_dotc), (BLAS.dotu, static_dotu), (BLAS.nrm2, static_nrm2), (BLAS.asum, static_asum), (BLAS.axpy!, static_axpy!), (BLAS.scal!, static_scal!),
                   (BLAS.gemv!, static_gemv!), (BLAS.ger!, static_ger!), (BLAS.symv!, static_symv!), (BLAS.hemv!, static_hemv!),
                   (BLAS.gemm!, static_gemm!), (BLAS.symm!, static_symm!), (BLAS.hemm!, static_hemm!), (BLAS.syrk!, static_syrk!), (BLAS.herk!, static_herk!),
                   (BLAS.trsv!, static_trsv!), (BLAS.trsm!, static_trsm!), (BLAS.trmm!, static_trmm!),
                   (LAPACK.trtrs!, static_trtrs!), (LAPACK.geqp3!, static_geqp3!), (LAPACK.ormqr!, static_ormqr!), (LAPACK.laic1!, static_laic1!), (LAPACK.tzrzf!, static_tzrzf!), (LAPACK.ormrz!, static_ormrz!),
                   (LAPACK.getri!, static_getri!), (LAPACK.getrf!, static_getrf!), (LAPACK.getrs!, static_getrs!), (LAPACK.potrf!, static_potrf!), (LAPACK.potrs!, static_potrs!),
                   (LAPACK.syevr!, static_syevr!), (LAPACK.syev!, static_syev!), (LAPACK.syevd!, static_syevd!), (LAPACK.sygvd!, static_sygvd!), (LAPACK.hetrd!, static_hetrd!), (LAPACK.ormtr!, static_ormtr!), (LAPACK.orgtr!, static_orgtr!),
                   (LAPACK.stev!, static_stev!), (LAPACK.stegr!, static_stegr!), (LAPACK.stebz!, static_stebz!), (LAPACK.stein!, static_stein!),
                   (BLAS.axpby!, static_axpby!), (BLAS.blascopy!, static_blascopy!), (BLAS.iamax, static_iamax), (BLAS.rot!, static_rot!), (BLAS.syr!, static_syr!), (BLAS.her!, static_her!), (BLAS.trmv!, static_trmv!),
                   (LAPACK.lacpy!, static_lacpy!), (BLAS.set_num_threads, static_set_num_threads), (BLAS.get_num_threads, static_get_num_threads))
        StaticRuntime.replace_on_target!(:replace, f, g) # (`libraries = :replace`, which is the default for the targets that cannot load a library: in place of the one that backs BLAS)
    end
    # (the others, for such a target: an error that says so, in place of a call of a library that is not there)
    for (M, name) in LIBRARY_FUNCTIONS
        StaticRuntime.replace_on_target!(:cross, getfield(M, name), getfield(@__MODULE__, Symbol("no_library_", M, "_", name)))
    end
end

end
