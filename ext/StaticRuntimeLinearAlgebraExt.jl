# What a compiled program needs in LinearAlgebra that Base's code does not give it.
#
# `LAPACK.gees!` (the Schur factorization of a real matrix) and `LAPACK.trsen!` (the reordering of one) return
# eigenvalues that are real or complex depending on the matrix, so their results are a `Union` of two tuple types, and
# `schur!` and `ordschur` splat that into `Schur(...)`, which is a call of `Core._apply_iterate` over a `Union` that
# cannot be compiled. Indexing the result instead is split by the compiler into the two cases, so `schur` returns a
# `Union` of two `Schur` types, as it does in Julia.
#
# The rest, and nearly all of this file, is BLAS and LAPACK written in Julia. Its sections (each starts with `## `):
#   shared helpers (checks of arguments, scaling); level 1; level 2; the product of matrices; triangular solves and products; LU and Cholesky; Bunch-Kaufman; eigenproblems of symmetric, Hermitian and tridiagonal
#   matrices; Householder reflectors and QR; the SVD; eigenproblems of other matrices; others; the functions with no replacement, and `__init__`, which registers the replacements.
# A replacement of `f!` is `static_f!`, with the arguments and the results of the library's, and it checks them as the library does.
module StaticRuntimeLinearAlgebraExt

using StaticRuntime: StaticRuntime, @override
using LinearAlgebra: LinearAlgebra, BLAS, Schur, LAPACK, BlasFloat, BlasInt, Tridiagonal, SymTridiagonal
using LinearAlgebra: LAPACKException, PosDefException, SingularException, checksquare, chkstride1, I, tril, triu
using LinearAlgebra.LAPACK: chktrans, chkside, chkuplo, chkdiag

# The memory of a tridiagonal matrix, for the check of whether a copy to or from one needs another first (`Base.mightalias`, as in `copyto!`, `lu` and `\`). Base leaves out a band that is empty and `du2` if there
# is none, so the length of the tuple is not known and its splat is a dynamic call. Here such a band has the memory of the diagonal again, which is not empty where the answer is used.
band_id(band::Vector, diagonal::Vector) = Base.dataids(isempty(band) ? diagonal : band)[1]

@override Base.dataids(S::SymTridiagonal{<:Any, <:Vector}) = (band_id(S.dv, S.dv), band_id(S.ev, S.dv))

@override function Base.dataids(M::Tridiagonal{<:Any, <:Vector})
    du2 = isdefined(M, :du2) ? band_id(M.du2, M.d) : band_id(M.d, M.d)
    return (band_id(M.dl, M.d), band_id(M.d, M.d), band_id(M.du, M.d), du2)
end

@override function LinearAlgebra.schur!(A::StridedMatrix{<:Union{Float32, Float64, ComplexF32, ComplexF64}})
    result = LAPACK.gees!('V', A)
    return Schur(result[1], result[2], result[3])
end

@override function LinearAlgebra._ordschur!(T::StridedMatrix{Ty}, Z::StridedMatrix{Ty}, select::Union{Vector{Bool}, BitVector}) where {Ty<:BlasFloat}
    result = LAPACK.trsen!(convert(Vector{BlasInt}, select), T, Z)
    return (result[1], result[2], result[3])
end

@override function LinearAlgebra.ordschur(schur::Schur, select::Union{Vector{Bool}, BitVector})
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

# The library's functions check their arguments, and so do these: they work with pointers, so a size that is not right would read or write what is not of the arrays. (The characters are checked with LAPACK's
# `chktrans`, `chkside`, `chkuplo` and `chkdiag`, and the columns of a matrix have to be contiguous: `chkstride1`.)
function check_size(name::String, got::Integer, needed::Integer)
    got == needed || throw(DimensionMismatch("$name is $got, but needs to be $needed"))
    return nothing
end

as_matrix(B::AbstractMatrix) = B
as_matrix(b::AbstractVector) = reshape(b, length(b), 1)

# the largest modulus of the entries (NaN if there is one)
function largest_abs(A)
    largest = zero(real(eltype(A)))
    for x in A
        largest = max(largest, abs(x))
    end
    return largest
end

# what to divide a matrix by, whose largest entry has the modulus `largest`, before an iteration that multiplies entries with each other: 1 unless those products would not be numbers
function safe_scale(largest::R) where {R<:AbstractFloat}
    low = sqrt(floatmin(R)) / eps(R)
    return !iszero(largest) && (largest < low || largest > inv(low)) ? largest : one(R)
end

function conjugate_transpose(A::AbstractMatrix{T}) where {T}
    B = Matrix{T}(undef, size(A, 2), size(A, 1))
    for j in axes(B, 2), i in axes(B, 1)
        B[i, j] = conj(A[j, i])
    end
    return B
end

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

# the plane rotation `x = c x + s y`, `y = c y - conj(s) x` (`c` is real)
function static_rot!(n::Integer, X, incx::Integer, Y, incy::Integer, c, s)
    GC.@preserve X Y begin
        px, py = ptr(X), ptr(Y)
        T = eltype(px)
        ix, iy = static_start(n, incx), static_start(n, incy)
        for i in 0:Int(n)-1
            x = unsafe_load(px, ix + i * incx + 1)
            y = unsafe_load(py, iy + i * incy + 1)
            unsafe_store!(px, c * x + s * y, ix + i * incx + 1)
            unsafe_store!(py, c * y - conj(s) * x, iy + i * incy + 1)
        end
    end
    return X, Y
end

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
    chktrans(trans)
    chkstride1(A)
    ylen, xlen = trans == 'N' ? (m, n) : (n, m)
    check_size("the length of x", length(X), xlen)
    check_size("the length of y", length(Y), ylen)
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
# `A += alpha * x * y'` (`y` conjugated, as the library's `ger!`, which is `gerc` for complex numbers)
function static_ger!(alpha, x::AbstractVector, y::AbstractVector, A::AbstractMatrix)
    m, n = size(A)
    T = eltype(A)
    a = convert(T, alpha)
    chkstride1(A)
    check_size("the length of x", length(x), m)
    check_size("the length of y", length(y), n)
    GC.@preserve x y A begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        with_contiguous(pointer(x), m, stride(x, 1)) do px
            for j in 1:n
                axpy_loop!(mat_at(pa, lda, 1, j), px, a * conj(unsafe_load(pointer(y), (j - 1) * stride(y, 1) + 1)), m)
            end
        end
    end
    return A
end

# symmetric and Hermitian matrices times a vector or matrix: the triangle that is not stored is made (a copy of the matrix, which is the size of what is multiplied by it, and which the product that follows is not slower for)
function full_symmetric(A::AbstractMatrix{T}, uplo::AbstractChar, hermitian::Bool) where {T}
    chkuplo(uplo)
    n = checksquare(A)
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
    chkuplo(uplo)
    chktrans(trans)
    chkdiag(diag)
    chkstride1(A)
    n = checksquare(A)
    check_size("the length of x", length(x), n)
    GC.@preserve A x begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        with_contiguous(pointer(x), n, stride(x, 1), true) do cx
            trsv_loop!(uplo, trans, diag, n, pa, lda, cx)
        end
    end
    return x
end

# `A += alpha * x * x.'` (`syr!`), or `x * x'` with a real `alpha` and a real diagonal (`her!`), on the triangle `uplo`
function rank_one_update!(uplo::AbstractChar, alpha, x::AbstractVector, A::AbstractMatrix, hermitian::Bool)
    chkuplo(uplo)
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
    chkuplo(uplo)
    chktrans(trans)
    chkdiag(diag)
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
    chktrans(transA); chktrans(transB)
    chkstride1(A, B, C)
    k = size(A, transA == 'N' ? 2 : 1)
    check_size("the number of rows of op(A)", size(A, transA == 'N' ? 1 : 2), m)
    check_size("the number of rows of op(B)", size(B, transB == 'N' ? 1 : 2), k)
    check_size("the number of columns of op(B)", size(B, transB == 'N' ? 2 : 1), n)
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
    chkuplo(uplo)
    chktrans(trans)
    chkstride1(A, C)
    n = checksquare(C)
    k = size(A, trans == 'N' ? 2 : 1)
    check_size("the number of rows of op(A)", size(A, trans == 'N' ? 1 : 2), n)
    GC.@preserve A C begin
        rank_k_ptr!(uplo, trans, hermitian, alpha, pointer(A), max(1, stride(A, 2)), n, k, beta, pointer(C), max(1, stride(C, 2)))
    end
    return C
end
static_syrk!(uplo::AbstractChar, trans::AbstractChar, alpha, A::AbstractVecOrMat, beta, C::AbstractMatrix) = rank_k!(uplo, trans, false, alpha, A, beta, C)
static_herk!(uplo::AbstractChar, trans::AbstractChar, alpha, A::AbstractVecOrMat, beta, C::AbstractMatrix) = rank_k!(uplo, trans, true, alpha, A, beta, C)

# the product of a symmetric or Hermitian matrix (the triangle `uplo` of `A`) and a matrix, on the left or the right: of the matrix that is made of it
function static_symm!(side::AbstractChar, uplo::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix, beta, C::AbstractMatrix)
    chkside(side)
    F = full_symmetric(A, uplo, false)
    return side == 'L' ? static_gemm!('N', 'N', alpha, F, B, beta, C) : static_gemm!('N', 'N', alpha, B, F, beta, C)
end
function static_hemm!(side::AbstractChar, uplo::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix, beta, C::AbstractMatrix)
    chkside(side)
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
# `X op(A) = alpha B` in place, for the `m` by `n` matrix at `B`: it is `op(A)' X' = alpha' B'`, a solve from the left of the transpose of `B`, which is made (and its solution is taken back).
# For `op = N`: `A' X' = alpha B'`; for `T`: `A X' = alpha B'`; for `C`: `A X^H = alpha' B^H`, which is the conjugates of the two.
function trsm_right!(uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, m::Int, n::Int, alpha::T, A::Ptr{T}, lda::Int, B::Ptr{T}, ldb::Int) where {T}
    conjugated = trans == 'C' && T <: Complex
    Bt = Matrix{T}(undef, n, m)
    for j in 1:n, i in 1:m
        v = mload(B, ldb, i, j)
        Bt[j, i] = conjugated ? conj(v) : v
    end
    GC.@preserve Bt begin
        scale_matrix!(pointer(Bt), n, n, m, conjugated ? conj(alpha) : alpha)
        trsm_left!(uplo, trans == 'N' ? 'T' : 'N', diag, n, m, A, lda, pointer(Bt), n)
    end
    for j in 1:n, i in 1:m
        v = Bt[j, i]
        mstore!(B, conjugated ? conj(v) : v, ldb, i, j)
    end
    return nothing
end
# the checks of `trsm!` and `trmm!`: `A` is square, of the side of `B` that it multiplies
function check_triangular(side::AbstractChar, uplo::AbstractChar, trans::AbstractChar, diag::AbstractChar, A::AbstractMatrix, B::AbstractVecOrMat)
    chkside(side)
    chkuplo(uplo)
    chktrans(trans)
    chkdiag(diag)
    chkstride1(A, B)
    check_size("the order of A", checksquare(A), size(B, side == 'L' ? 1 : 2))
    return nothing
end
function static_trsm!(side::AbstractChar, uplo::AbstractChar, transa::AbstractChar, diag::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix)
    check_triangular(side, uplo, transa, diag, A, B)
    m, n = size(B)
    a = convert(eltype(B), alpha)
    GC.@preserve A B begin
        pa, lda = pointer(A), max(1, stride(A, 2))
        pb, ldb = pointer(B), max(1, stride(B, 2))
        if side == 'L'
            scale_matrix!(pb, ldb, m, n, a)
            trsm_left!(uplo, transa, diag, m, n, pa, lda, pb, ldb)
        else
            trsm_right!(uplo, transa, diag, m, n, a, pa, lda, pb, ldb)
        end
    end
    return B
end
# `B = alpha * op(A) * B` or `B = alpha * B * op(A)` for the triangle of `A`: of the matrix that is made of it (the zeros, and the unit diagonal where it is one)
function static_trmm!(side::AbstractChar, uplo::AbstractChar, transa::AbstractChar, diag::AbstractChar, alpha, A::AbstractMatrix, B::AbstractMatrix)
    check_triangular(side, uplo, transa, diag, A, B)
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
    check_triangular('L', uplo, trans, diag, A, B)
    n = size(A, 1)
    if diag == 'N'
        for i in 1:n
            iszero(A[i, i]) && throw(LinearAlgebra.SingularException(i))
        end
    end
    static_trsm!('L', uplo, trans, diag, one(eltype(B)), A, as_matrix(B))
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
    chkstride1(A)
    m, n = size(A)
    check_size("the length of ipiv", length(ipiv), min(m, n))
    info = 0
    GC.@preserve A ipiv begin
        info = getrf_rec!(m, n, pointer(A), max(1, stride(A, 2)), pointer(ipiv))
    end
    return A, ipiv, convert(BlasInt, info)
end
static_getrf!(A::AbstractMatrix; check::Bool = true) = static_getrf!(A, Vector{BlasInt}(undef, min(size(A)...)); check)
function static_getrs!(trans::AbstractChar, A::AbstractMatrix, ipiv::AbstractVector{BlasInt}, B::AbstractVecOrMat)
    chktrans(trans)
    chkstride1(A, B)
    n = checksquare(A)
    check_size("the number of rows of B", size(B, 1), n)
    check_size("the length of ipiv", length(ipiv), n)
    Bm = as_matrix(B)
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
    n = checksquare(A)
    for i in 1:n
        iszero(A[i, i]) && throw(LAPACKException(i))
    end
    X = Matrix{T}(I, n, n)
    static_getrs!('N', A, ipiv, X)
    copyto!(A, X)
    return A
end
# `A X = B`, by the LU factorization (`exp` of a matrix calls it)
function static_gesv!(A::AbstractMatrix{T}, B::AbstractVecOrMat{T}) where {T<:BlasFloat}
    n = checksquare(A)
    size(B, 1) == n || throw(DimensionMismatch("B has leading dimension $(size(B, 1)), but needs $n"))
    _, ipiv, info = static_getrf!(A)
    info == 0 || throw(LAPACKException(info))
    static_getrs!('N', A, ipiv, B)
    return B, A, ipiv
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
        trsm_right!('L', 'C', 'N', n2, n1, one(T), A, lda, a21, lda)
        rank_k_ptr!('L', 'N', T <: Complex, -one(R), a21, lda, n2, n1, one(R), a22, lda)
    end
    info = potrf_rec!(uplo, n2, a22, lda)
    return info == 0 ? 0 : info + n1
end
function static_potrf!(uplo::AbstractChar, A::AbstractMatrix{T}) where {T}
    chkuplo(uplo)
    chkstride1(A)
    n = checksquare(A)
    info = 0
    GC.@preserve A begin
        info = potrf_rec!(uplo, n, pointer(A), max(1, stride(A, 2)))
    end
    return A, convert(BlasInt, info)
end
function static_potrs!(uplo::AbstractChar, A::AbstractMatrix, B::AbstractVecOrMat)
    chkuplo(uplo)
    chkstride1(A, B)
    n = checksquare(A)
    check_size("the number of rows of B", size(B, 1), n)
    Bm = as_matrix(B)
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

## The Bunch-Kaufman factorization of a symmetric matrix (`sytrf!`, `sytrs!`, `sytri!`)

# `A = U D U^T` or `L D L^T` of the triangle `uplo`, where `D` is made of blocks of 1 by 1 and 2 by 2 on the diagonal, with the rows and columns exchanged as `ipiv` says: LAPACK's `sytf2`, the algorithm of Bunch and Kaufman
# with the choice of the pivot that bounds the growth of the entries (`alpha = (1 + sqrt(17)) / 8`), a column at a time. The matrix is symmetric, not Hermitian, for a complex type (`hetrf!` has no replacement). The
# size of an entry of a complex number is `abs1`, as in the library. For a block of 1 by 1 at `k`, `ipiv[k]` is the row that `k` was exchanged with, and for one of 2 by 2 at `k-1, k` (upper) or `k, k+1` (lower)
# both are minus the row that the second was exchanged with. `info` is greater than zero where `D[info, info]` is exactly zero (the matrix is singular; the factorization is made all the same)
function first_max_abs1(A::AbstractMatrix, rows, col::Int)
    best, at = -one(real(eltype(A))), first(rows)
    for i in rows
        v = abs1(A[i, col])
        if v > best
            best, at = v, i
        end
    end
    return at
end
function first_max_abs1_row(A::AbstractMatrix, row::Int, cols)
    best, at = -one(real(eltype(A))), first(cols)
    for j in cols
        v = abs1(A[row, j])
        if v > best
            best, at = v, j
        end
    end
    return at
end
function sytf2!(upper::Bool, A::AbstractMatrix{T}, ipiv::AbstractVector{BlasInt}) where {T}
    n = size(A, 1)
    R = real(T)
    alpha = (one(R) + sqrt(R(17))) / 8
    info = 0
    k = upper ? n : 1
    while upper ? k >= 1 : k <= n
        kstep = 1
        kp = k
        absakk = abs1(A[k, k])
        imax, colmax = k, zero(R)
        if upper ? k > 1 : k < n
            imax = upper ? first_max_abs1(A, 1:k-1, k) : first_max_abs1(A, k+1:n, k)
            colmax = abs1(A[imax, k])
        end
        if iszero(max(absakk, colmax)) || isnan(absakk)
            info == 0 && (info = k) # (a column of zeros: nothing to do for it)
        else
            if absakk < alpha * colmax
                # the largest entry of the row `imax` outside the diagonal (of the part of it that is stored, and of the column `imax`)
                if upper
                    jmax = first_max_abs1_row(A, imax, imax+1:k)
                    rowmax = abs1(A[imax, jmax])
                    if imax > 1
                        rowmax = max(rowmax, abs1(A[first_max_abs1(A, 1:imax-1, imax), imax]))
                    end
                else
                    jmax = first_max_abs1_row(A, imax, k:imax-1)
                    rowmax = abs1(A[imax, jmax])
                    if imax < n
                        rowmax = max(rowmax, abs1(A[first_max_abs1(A, imax+1:n, imax), imax]))
                    end
                end
                if absakk >= alpha * colmax * (colmax / rowmax)
                    kp = k
                elseif abs1(A[imax, imax]) >= alpha * rowmax
                    kp = imax
                else
                    kp = imax
                    kstep = 2
                end
            end
            kk = upper ? k - kstep + 1 : k + kstep - 1
            if kp != kk
                # (rows and columns `kk` and `kp`, of the triangle that is stored)
                if upper
                    for i in 1:kp-1
                        A[i, kk], A[i, kp] = A[i, kp], A[i, kk]
                    end
                    for j in kp+1:kk-1
                        A[j, kk], A[kp, j] = A[kp, j], A[j, kk]
                    end
                else
                    for i in kp+1:n
                        A[i, kk], A[i, kp] = A[i, kp], A[i, kk]
                    end
                    for j in 1:kp-kk-1
                        A[kk + j, kk], A[kp, kk + j] = A[kp, kk + j], A[kk + j, kk]
                    end
                end
                A[kk, kk], A[kp, kp] = A[kp, kp], A[kk, kk]
                if kstep == 2
                    if upper
                        A[k - 1, k], A[kp, k] = A[kp, k], A[k - 1, k]
                    else
                        A[k + 1, k], A[kp, k] = A[kp, k], A[k + 1, k]
                    end
                end
            end
            # the part of the matrix that is left, made of what is taken out with the column or the two columns of this step
            if kstep == 1
                r = one(T) / A[k, k]
                if upper
                    for j in 1:k-1
                        t = r * A[j, k]
                        for i in 1:j
                            A[i, j] -= A[i, k] * t
                        end
                    end
                    for i in 1:k-1
                        A[i, k] *= r
                    end
                elseif k < n
                    for j in k+1:n
                        t = r * A[j, k]
                        for i in j:n
                            A[i, j] -= A[i, k] * t
                        end
                    end
                    for i in k+1:n
                        A[i, k] *= r
                    end
                end
            elseif upper
                if k > 2
                    d12 = A[k - 1, k]
                    d22 = A[k - 1, k - 1] / d12
                    d11 = A[k, k] / d12
                    d12 = (one(T) / (d11 * d22 - one(T))) / d12
                    for j in k-2:-1:1
                        wkm1 = d12 * (d11 * A[j, k - 1] - A[j, k])
                        wk = d12 * (d22 * A[j, k] - A[j, k - 1])
                        for i in j:-1:1
                            A[i, j] -= A[i, k] * wk + A[i, k - 1] * wkm1
                        end
                        A[j, k] = wk
                        A[j, k - 1] = wkm1
                    end
                end
            elseif k < n - 1
                d21 = A[k + 1, k]
                d11 = A[k + 1, k + 1] / d21
                d22 = A[k, k] / d21
                d21 = (one(T) / (d11 * d22 - one(T))) / d21
                for j in k+2:n
                    wk = d21 * (d11 * A[j, k] - A[j, k + 1])
                    wkp1 = d21 * (d22 * A[j, k + 1] - A[j, k])
                    for i in j:n
                        A[i, j] -= A[i, k] * wk + A[i, k + 1] * wkp1
                    end
                    A[j, k] = wk
                    A[j, k + 1] = wkp1
                end
            end
        end
        if kstep == 1
            ipiv[k] = kp
        else
            ipiv[k] = -kp
            ipiv[upper ? k - 1 : k + 1] = -kp
        end
        k += upper ? -kstep : kstep
    end
    return info
end
function static_sytrf!(uplo::AbstractChar, A::AbstractMatrix{T}, ipiv::AbstractVector{BlasInt}) where {T<:BlasFloat}
    chkuplo(uplo)
    chkstride1(A)
    n = checksquare(A)
    check_size("the length of ipiv", length(ipiv), n)
    info = sytf2!(uplo == 'U', A, ipiv)
    return A, ipiv, convert(BlasInt, info)
end
static_sytrf!(uplo::AbstractChar, A::AbstractMatrix{<:BlasFloat}) = static_sytrf!(uplo, A, Vector{BlasInt}(undef, size(A, 1)))
# `A X = B` with the factors: `D` is solved with, and the rows exchanged as `ipiv` says, with a part of the matrix `U` or `L` before and after (LAPACK's `sytrs`)
function static_sytrs!(uplo::AbstractChar, A::AbstractMatrix{T}, ipiv::AbstractVector{BlasInt}, B::AbstractVecOrMat{T}) where {T<:BlasFloat}
    chkuplo(uplo)
    chkstride1(A, B)
    n = checksquare(A)
    check_size("the number of rows of B", size(B, 1), n)
    check_size("the length of ipiv", length(ipiv), n)
    Bm = as_matrix(B)
    nrhs = size(Bm, 2)
    one_ = one(T)
    swaprows!(i, j) = i == j || for c in 1:nrhs
        Bm[i, c], Bm[j, c] = Bm[j, c], Bm[i, c]
    end
    # (the block of 2 by 2 on the diagonal, solved with: `[akm1 ak]` is scaled by its off-diagonal entry)
    function solve_block!(r1, r2, a11, a22, a12)
        akm1, ak = a11 / a12, a22 / a12
        denom = akm1 * ak - one_
        for c in 1:nrhs
            bkm1, bk = Bm[r1, c] / a12, Bm[r2, c] / a12
            Bm[r1, c] = (ak * bkm1 - bk) / denom
            Bm[r2, c] = (akm1 * bk - bkm1) / denom
        end
    end
    if uplo == 'U'
        k = n
        while k >= 1 # (`U D`: the columns from the last)
            if ipiv[k] > 0
                swaprows!(k, Int(ipiv[k]))
                for c in 1:nrhs, i in 1:k-1
                    Bm[i, c] -= A[i, k] * Bm[k, c]
                end
                for c in 1:nrhs
                    Bm[k, c] /= A[k, k]
                end
                k -= 1
            else
                swaprows!(k - 1, -Int(ipiv[k]))
                for c in 1:nrhs, i in 1:k-2
                    Bm[i, c] -= A[i, k] * Bm[k, c] + A[i, k - 1] * Bm[k - 1, c]
                end
                solve_block!(k - 1, k, A[k - 1, k - 1], A[k, k], A[k - 1, k])
                k -= 2
            end
        end
        k = 1
        while k <= n # (`U'`: from the first)
            if ipiv[k] > 0
                for c in 1:nrhs
                    t = Bm[k, c]
                    for i in 1:k-1
                        t -= A[i, k] * Bm[i, c]
                    end
                    Bm[k, c] = t
                end
                swaprows!(k, Int(ipiv[k]))
                k += 1
            else
                for c in 1:nrhs
                    t, u = Bm[k, c], Bm[k + 1, c]
                    for i in 1:k-1
                        t -= A[i, k] * Bm[i, c]
                        u -= A[i, k + 1] * Bm[i, c]
                    end
                    Bm[k, c], Bm[k + 1, c] = t, u
                end
                swaprows!(k, -Int(ipiv[k]))
                k += 2
            end
        end
    else
        k = 1
        while k <= n # (`L D`)
            if ipiv[k] > 0
                swaprows!(k, Int(ipiv[k]))
                for c in 1:nrhs, i in k+1:n
                    Bm[i, c] -= A[i, k] * Bm[k, c]
                end
                for c in 1:nrhs
                    Bm[k, c] /= A[k, k]
                end
                k += 1
            else
                swaprows!(k + 1, -Int(ipiv[k]))
                for c in 1:nrhs, i in k+2:n
                    Bm[i, c] -= A[i, k] * Bm[k, c] + A[i, k + 1] * Bm[k + 1, c]
                end
                solve_block!(k, k + 1, A[k, k], A[k + 1, k + 1], A[k + 1, k])
                k += 2
            end
        end
        k = n
        while k >= 1 # (`L'`)
            if ipiv[k] > 0
                for c in 1:nrhs
                    t = Bm[k, c]
                    for i in k+1:n
                        t -= A[i, k] * Bm[i, c]
                    end
                    Bm[k, c] = t
                end
                swaprows!(k, Int(ipiv[k]))
                k -= 1
            else
                for c in 1:nrhs
                    t, u = Bm[k, c], Bm[k - 1, c]
                    for i in k+1:n
                        t -= A[i, k] * Bm[i, c]
                        u -= A[i, k - 1] * Bm[i, c]
                    end
                    Bm[k, c], Bm[k - 1, c] = t, u
                end
                swaprows!(k, -Int(ipiv[k]))
                k -= 2
            end
        end
    end
    return B
end
# the inverse, in the triangle `uplo` of `A` (the other is not changed): the factors solve for the columns of the identity. It is singular where a block of 1 by 1 of `D` is zero, or a block of 2 by 2 has no inverse
function static_sytri!(uplo::AbstractChar, A::AbstractMatrix{T}, ipiv::AbstractVector{BlasInt}) where {T<:BlasFloat}
    chkuplo(uplo)
    chkstride1(A)
    n = checksquare(A)
    check_size("the length of ipiv", length(ipiv), n)
    k = 1
    while k <= n
        if ipiv[k] > 0
            iszero(A[k, k]) && throw(LAPACKException(k))
            k += 1
        else
            k += 2
        end
    end
    X = Matrix{T}(I, n, n)
    static_sytrs!(uplo, A, ipiv, X)
    for j in 1:n, i in (uplo == 'U' ? (1:j) : (j:n))
        A[i, j] = X[i, j]
    end
    return A
end

## Eigenvalue problems of symmetric and Hermitian matrices, and of symmetric tridiagonal ones
#
# LAPACK reduces a matrix to the tridiagonal form by Householder reflectors (`sytrd`, `hetrd`), and finds the eigenvalues and vectors of that with an implicit QL iteration (`steqr`) or by
# the methods that it has for them (`stemr`: the representations that are relatively robust; `stedc`: divide and conquer). Here the first is the same (the reflectors are the ones that LAPACK has, and so are
# the tridiagonal matrix and the factors that `hetrd!` gives), and the second is the implicit QL iteration, which gives the eigenvalues to the accuracy of the matrix (not to the relative accuracy of each, which
# `stemr` has for tridiagonal matrices that define their eigenvalues better than that), and the eigenvectors that it has are orthonormal to rounding. Which of `syev!`, `syevd!` and `syevr!` is called does not change what is done.

# `w = tau * A[r0:r0+m-1, r0:r0+m-1] * v` for the Hermitian matrix of which the triangle `uplo` is stored (the diagonal is real)
function hermitian_matvec!(w::AbstractVector{T}, A::AbstractMatrix{T}, r0::Int, m::Int, uplo::AbstractChar, v::AbstractVector{T}, tau::T) where {T}
    fill!(w, zero(T))
    @inbounds for k in 1:m
        vk = v[k]
        w[k] += real(A[r0 + k - 1, r0 + k - 1]) * vk
        for j in (uplo == 'L' ? (k+1:m) : (1:k-1))
            a = A[r0 + j - 1, r0 + k - 1]
            w[j] += a * vk
            w[k] += conj(a) * v[j]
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
            A[r0 + j - 1, r0 + k - 1] -= v[j] * conj(w[k]) + w[j] * conj(v[k])
        end
        T <: Complex && (A[r0 + k - 1, r0 + k - 1] = real(A[r0 + k - 1, r0 + k - 1]))
    end
end

# `H' * B * H` for the block `B` of `A` of order `m` that starts at `r0` (its triangle `uplo`), with the reflector of `v` and `tau`: `B - v w' - w v'`
function two_sided_reflect!(A::AbstractMatrix{T}, r0::Int, m::Int, uplo::AbstractChar, v::AbstractVector{T}, tau::T) where {T}
    w = Vector{T}(undef, m)
    hermitian_matvec!(w, A, r0, m, uplo, v, tau)
    s = zero(T)
    for j in 1:m
        s += conj(w[j]) * v[j]
    end
    a = -(tau * s) / 2
    for j in 1:m
        w[j] += a * v[j]
    end
    hermitian_rank2!(A, r0, m, uplo, v, w)
    return nothing
end

# the reduction to a real symmetric tridiagonal matrix `T = Q' * A * Q` (`hetd2`): the reflectors replace the triangle of `A` that is not the diagonal and the one next to it, the diagonal is `d`, the one next to it
# is `e`, and `tau` are the factors of the reflectors
function static_hetrd!(uplo::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    chkuplo(uplo)
    n = checksquare(A)
    R = real(T)
    d = zeros(R, n)
    e = zeros(R, max(n - 1, 0))
    tau = zeros(T, max(n - 1, 0))
    n == 0 && return A, tau, d, e
    if uplo == 'L'
        T <: Complex && (A[1, 1] = real(A[1, 1]))
        for i in 1:n-1
            beta, taui = larfg!(A[i + 1, i], i + 1 < n ? view(A, i+2:n, i) : view(A, 1:0, i))
            e[i] = real(beta)
            if !iszero(taui)
                A[i + 1, i] = one(T)
                two_sided_reflect!(A, i + 1, n - i, 'L', view(A, i+1:n, i), taui)
            elseif T <: Complex
                A[i + 1, i + 1] = real(A[i + 1, i + 1])
            end
            A[i + 1, i] = convert(T, e[i])
            d[i] = real(A[i, i])
            tau[i] = taui
        end
        d[n] = real(A[n, n])
    else
        T <: Complex && (A[n, n] = real(A[n, n]))
        for i in n-1:-1:1
            beta, taui = larfg!(A[i, i + 1], view(A, 1:i-1, i + 1))
            e[i] = real(beta)
            if !iszero(taui)
                A[i, i + 1] = one(T)
                two_sided_reflect!(A, 1, i, 'U', view(A, 1:i, i + 1), taui)
            elseif T <: Complex
                A[i, i] = real(A[i, i])
            end
            A[i, i + 1] = convert(T, e[i])
            d[i + 1] = real(A[i + 1, i + 1])
            tau[i] = taui
        end
        d[1] = real(A[1, 1])
    end
    return A, tau, d, e
end

# the reflectors of `hetrd!`, as the vectors that they are made of and their factors, in the order that `Q` is the product of them (`Q = H(1) * ... * H(n-1)` for `'L'`, and `Q = H(n-1) * ... * H(1)` for `'U'`)
function tridiagonal_reflectors(uplo::AbstractChar, A::AbstractMatrix{T}, tau::AbstractVector{T}) where {T}
    n = size(A, 1)
    out = Tuple{Vector{T}, T, UnitRange{Int}}[]
    if uplo == 'L'
        for i in 1:n-1
            v = T[one(T); A[i+2:n, i]]
            push!(out, (v, tau[i], i+1:n))
        end
    else
        for i in n-1:-1:1 # (`H(i)` has `v(i) = 1` and `v(1:i-1)` in column `i + 1`)
            v = T[A[1:i-1, i + 1]; one(T)]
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
    chkside(side)
    chkuplo(uplo)
    chktrans(trans)
    check_size("the order of Q", checksquare(A), size(C, side == 'L' ? 1 : 2))
    check_size("the length of tau", length(tau), max(size(A, 1) - 1, 0))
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
    chkuplo(uplo)
    n = checksquare(A)
    check_size("the length of tau", length(tau), max(n - 1, 0))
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
function tridiagonal_ql!(d::AbstractVector{R}, e0::AbstractVector{R}, V::Union{Nothing, AbstractMatrix}) where {R<:AbstractFloat}
    n = length(d)
    e = zeros(R, n + 1)
    for i in 1:n-1
        e[i] = e0[i]
    end
    factor = safe_scale(max(largest_abs(d), largest_abs(e)))
    if !isone(factor)
        for i in 1:n
            d[i] /= factor
            e[i] /= factor
        end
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
                p = (d[l + 1] - g) / (2 * e[l])
                r = hypot(p, one(R))
                p < 0 && (r = -r)
                d[l] = e[l] / (p + r)
                d[l + 1] = e[l] * (p + r)
                dl1 = d[l + 1]
                h = g - d[l]
                for i in l+2:n
                    d[i] -= h
                end
                f += h
                p = d[m]
                c = one(R)
                c2 = c
                c3 = c
                el1 = e[l + 1]
                s = zero(R); s2 = zero(R)
                for i in m-1:-1:l
                    c3 = c2
                    c2 = c
                    s2 = s
                    g = c * e[i]
                    h = c * p
                    r = hypot(p, e[i])
                    e[i + 1] = s * r
                    s = e[i] / r
                    c = p / r
                    p = c * d[i] - s * g
                    d[i + 1] = h + s * (c * g + s * d[i])
                    if V !== nothing
                        @inbounds for k in 1:size(V, 1)
                            t = V[k, i + 1]
                            V[k, i + 1] = s * V[k, i] + c * t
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
    if !isone(factor)
        for i in 1:n
            d[i] *= factor
        end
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
    return w[sel], jobz == 'V' ? V[:, sel] : Matrix{T}(undef, T <: Complex ? 1 : n, 0)
end
static_syevr!(jobz::AbstractChar, A::AbstractMatrix) = static_syevr!(jobz, 'A', 'U', A, 0.0, 0.0, 0, 0, -1.0)
function static_syev!(jobz::AbstractChar, uplo::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    w, V = hermitian_eigen!(jobz, uplo, A)
    V === nothing && return w # (as the library: the eigenvalues alone for `jobz = 'N'`)
    copyto!(A, V)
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
    F = full_symmetric(A, uplo, true)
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
    check_size("the length of ev", length(ev), max(n - 1, 0))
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


## Householder reflectors and the QR factorizations (`geqp3!`, `geqrf!`, `orgqr!`, `ormqr!`, `geqrt!`, `gemqrt!`)

# Householder reflectors `H = I - tau * [1; v] * [1; v]'`, as LAPACK has them (so that the factors are the ones that LAPACK gives), for QR and for the reductions to the Hessenberg and tridiagonal forms
# the one with `H' * [alpha; x] = [beta; 0]` (`larfg`: `beta` is real): `x` is made `v`, and `beta` and `tau` are returned. The squares are of what is scaled by the largest entry, so that none overflows or is lost to underflow
function larfg!(alpha::T, x::AbstractVector{T}) where {T}
    R = real(T)
    big = largest_abs(x)
    iszero(big) && iszero(imag(alpha)) && return alpha, zero(T)
    big = max(big, abs(alpha))
    total = zero(R)
    for v in x
        total += abs2(v / big)
    end
    beta = -copysign(sqrt(abs2(alpha / big) + total) * big, real(alpha))
    tau = T <: Complex ? complex((beta - real(alpha)) / beta, -imag(alpha) / beta) : T((beta - alpha) / beta)
    divisor = alpha - beta
    for i in eachindex(x)
        x[i] /= divisor
    end
    return convert(T, beta), tau
end
# the reflector of column `i` of `A`, from its diagonal down: `v` replaces what is below the diagonal, and `beta` the diagonal
function householder!(A::AbstractMatrix, i::Integer)
    beta, tau = larfg!(A[i, i], view(A, i+1:size(A, 1), i))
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
    chkstride1(A)
    check_size("the length of jpvt", length(jpvt), n)
    check_size("the length of tau", length(tau), min(m, n))
    for j in 1:n
        jpvt[j] = j
    end
    for i in 1:min(m, n)
        # (the column with the largest norm of what is left of it)
        best, p = -one(real(T)), i
        for j in i:n
            nrm = static_nrm2(view(A, i:m, j))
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
    chkside(side)
    chktrans(trans)
    k = length(tau)
    check_size("the order of Q", size(A, 1), size(C, side == 'L' ? 1 : 2))
    k <= size(A, 1) || throw(DimensionMismatch("there are $k reflectors, more than the order of Q, $(size(A, 1))"))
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
function static_laic1!(job::Integer, x::AbstractVector{T}, sest::T, w::AbstractVector{T}, gamma::T) where {T<:Union{Float32, Float64}}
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

## QR without pivoting, by blocks

# The panel of the columns `cols` of `A` factored, a reflector for each column, applied to the columns of the panel that follow it
function qr_panel!(A::AbstractMatrix, tau::AbstractVector, cols::UnitRange{Int})
    for i in cols
        tau[i] = householder!(A, i)
        reflect_left!(A, A, i, tau[i], i+1:last(cols), true)
    end
    return A
end

# the vectors of the reflectors that are in the `k` columns of `A` from `first`, as a matrix (of the rows from `first` on): ones on the diagonal and zeros above it
function reflector_vectors(A::AbstractMatrix{T}, first::Int, k::Int) where {T}
    V = zeros(T, size(A, 1) - first + 1, k)
    for j in 1:k
        V[j, j] = one(T)
        for i in j+1:size(V, 1)
            V[i, j] = A[first + i - 1, first + j - 1]
        end
    end
    return V
end

# the upper triangular `F` of the product of the reflectors: `H(1) ... H(k) = I - V F V'` (`larft`)
function block_factor!(F::AbstractMatrix{T}, V::AbstractMatrix{T}, tau::AbstractVector{T}, first::Int) where {T}
    m, k = size(V)
    w = zeros(T, k)
    for i in 1:k
        t = tau[first + i - 1]
        for j in 1:i-1
            s = zero(T)
            for r in i:m
                s += conj(V[r, j]) * V[r, i]
            end
            w[j] = -t * s
        end
        for j in 1:i-1
            s = zero(T)
            for l in j:i-1
                s += F[j, l] * w[l]
            end
            F[j, i] = s
        end
        F[i, i] = t
        for j in i+1:k
            F[j, i] = zero(T)
        end
    end
    return F
end

# `C = (I - V F V') C` (`F'` for the adjoint), or `C (I - V F V')` for `side = 'R'`: products of matrices
function apply_block!(side::AbstractChar, adjoint_::Bool, V::Matrix{T}, F::Matrix{T}, C::StridedMatrix{T}) where {T}
    (isempty(C) || isempty(V)) && return C
    k = size(V, 2)
    c = T <: Complex ? 'C' : 'T'
    o = one(T)
    z = zero(T)
    if side == 'L'
        W = Matrix{T}(undef, k, size(C, 2))
        static_gemm!(c, 'N', o, V, C, z, W)
        FW = Matrix{T}(undef, k, size(C, 2))
        static_gemm!(adjoint_ ? c : 'N', 'N', o, F, W, z, FW)
        static_gemm!('N', 'N', -o, V, FW, o, C)
    else
        W = Matrix{T}(undef, size(C, 1), k)
        static_gemm!('N', 'N', o, C, V, z, W)
        WF = Matrix{T}(undef, size(C, 1), k)
        static_gemm!('N', adjoint_ ? c : 'N', o, W, F, z, WF)
        static_gemm!('N', c, -o, WF, V, o, C)
    end
    return C
end

const QR_BLOCK = 32

# `A = Q R`, by panels of `nb` columns, each applied to the rest as one block. `store(first, F)` is given the triangular factor of each
function qr_blocked!(A::StridedMatrix{T}, tau::AbstractVector{T}, nb::Int, store::S) where {T, S}
    m, n = size(A)
    k = min(m, n)
    for first in 1:nb:k
        ib = min(nb, k - first + 1)
        qr_panel!(A, tau, first:first+ib-1)
        V = reflector_vectors(A, first, ib)
        F = block_factor!(zeros(T, ib, ib), V, tau, first)
        store(first, F)
        first + ib <= n && apply_block!('L', true, V, F, view(A, first:m, first+ib:n))
    end
    # (a matrix wider than it is high: the columns after the last reflector were updated by the blocks above)
    return A
end

function static_geqrf!(A::AbstractMatrix{T}, tau::AbstractVector{T}) where {T<:BlasFloat}
    length(tau) == min(size(A)...) || throw(DimensionMismatch("tau has length $(length(tau)), but needs $(min(size(A)...))"))
    qr_blocked!(A, tau, QR_BLOCK, (first, F) -> nothing)
    return A, tau
end
static_geqrf!(A::AbstractMatrix{T}) where {T<:BlasFloat} = static_geqrf!(A, Vector{T}(undef, min(size(A)...)))

function static_geqrt!(A::AbstractMatrix{T}, Tm::AbstractMatrix{T}) where {T<:BlasFloat}
    k = min(size(A)...)
    nb = size(Tm, 1)
    size(Tm, 2) == k || throw(DimensionMismatch("T has $(size(Tm, 2)) columns, but needs $k"))
    (k == 0 || 1 <= nb <= k) || throw(DimensionMismatch("block size $nb must be between 1 and $k"))
    fill!(Tm, zero(T))
    function copy_block!(first, F)
        for j in axes(F, 2), i in 1:j
            Tm[i, first + j - 1] = F[i, j]
        end
    end
    qr_blocked!(A, Vector{T}(undef, k), max(nb, 1), copy_block!)
    return A, Tm
end
static_geqrt!(A::AbstractMatrix{T}, nb::Integer) where {T<:BlasFloat} = static_geqrt!(A, Matrix{T}(undef, Int(nb), min(size(A)...)))

# `Q C`, `Q' C`, `C Q` or `C Q'` for the `Q` of `geqrt!`, a block at a time
function static_gemqrt!(side::AbstractChar, trans::AbstractChar, V::AbstractMatrix{T}, Tm::AbstractMatrix{T}, C::AbstractVecOrMat{T}) where {T<:BlasFloat}
    Cm = as_matrix(C)
    nb, k = size(Tm)
    len = side == 'L' ? size(Cm, 1) : size(Cm, 2)
    size(V, 1) == len || throw(DimensionMismatch("V has $(size(V, 1)) rows, but needs $len"))
    k <= len || throw(DimensionMismatch("wrong value for k = $k"))
    adjoint_ = trans != 'N'
    firsts = 1:max(nb, 1):k
    # (`Q = Q(1) Q(2) ...`: from the left, `Q C` takes the last block first, and `Q' C` the first)
    forward = (side == 'L') == adjoint_
    for b in (forward ? (1:length(firsts)) : (length(firsts):-1:1))
        first = firsts[b]
        ib = min(nb, k - first + 1)
        W = reflector_vectors(V, first, ib)
        F = Matrix{T}(undef, ib, ib)
        for j in 1:ib, i in 1:ib
            F[i, j] = i <= j ? Tm[i, first + j - 1] : zero(T)
        end
        part = side == 'L' ? view(Cm, first:size(Cm, 1), :) : view(Cm, :, first:size(Cm, 2))
        apply_block!(side, adjoint_, W, F, part)
    end
    return C
end

# the first columns of `Q` of the first `k` reflectors, in `A`
function static_orgqr!(A::AbstractMatrix{T}, tau::AbstractVector{T}, k::Integer = length(tau)) where {T<:BlasFloat}
    m = size(A, 1)
    n = min(m, size(A, 2))
    k <= n || throw(DimensionMismatch("invalid number of reflectors: k = $k should be <= n = $n"))
    Q = Matrix{T}(I, m, n)
    static_ormqr!('L', 'N', A, view(tau, 1:Int(k)), Q)
    for j in 1:n, i in 1:m
        A[i, j] = Q[i, j]
    end
    return n < size(A, 2) ? A[:, 1:n] : A
end

## The singular value decomposition (`gesvd!`, `gesdd!`), by the one-sided Jacobi method

# The columns of `G` are rotated, two at a time, until each is orthogonal to the others (to the rounding of the two): the rotations are collected in `V`. Then `A V = G`, and the lengths of the columns of `G` are the
# singular values. It finds the small ones to the accuracy that they are determined to (more than the reduction to a bidiagonal matrix does), and is slower than that for large matrices. False where it does not converge.
function jacobi_columns!(G::Matrix{T}, V::Union{Nothing, Matrix{T}}) where {T}
    m, n = size(G)
    R = real(T)
    tol = sqrt(R(m)) * eps(R)
    for sweep in 1:60
        rotated = false
        for p in 1:n-1, q in p+1:n
            alpha = zero(R)
            beta = zero(R)
            gamma = zero(T)
            @inbounds @simd for i in 1:m
                x, y = G[i, p], G[i, q]
                alpha += abs2(x)
                beta += abs2(y)
                gamma += conj(x) * y
            end
            g = abs(gamma)
            (g > tol * sqrt(alpha) * sqrt(beta) && g > floatmin(R)) || continue
            rotated = true
            phase = conj(gamma / g)
            zeta = (beta - alpha) / (2g)
            t = copysign(one(R), zeta) / (abs(zeta) + hypot(one(R), zeta))
            c = inv(hypot(one(R), t))
            s = c * t
            rotate_columns!(G, p, q, c, s, phase)
            V === nothing || rotate_columns!(V, p, q, c, s, phase)
        end
        rotated || return true
    end
    return false
end

function rotate_columns!(M::Matrix{T}, p::Int, q::Int, c, s, phase::T) where {T}
    @inbounds @simd for i in axes(M, 1)
        x, y = M[i, p], M[i, q] * phase
        M[i, p] = c * x - s * y
        M[i, q] = s * x + c * y
    end
    return M
end

# The SVD of `B`, which has at least as many rows as columns: `U` (`nu` columns: as many as `B` has, or as it has rows; none for `nu = 0`), the singular values, largest first, and `V` (`nothing` where it is not asked for)
function jacobi_svd(B::Matrix{T}, nu::Int, wantv::Bool) where {T}
    m, n = size(B)
    R = real(T)
    # (scaled so that the squares of the entries neither overflow nor underflow)
    big = largest_abs(B)
    isfinite(big) || throw(ArgumentError("matrix contains Infs or NaNs"))
    scale = iszero(big) ? one(R) : big
    for i in eachindex(B)
        B[i] /= scale
    end
    # (the rotations are made of the triangle of a QR factorization, which is `n` by `n`)
    tau = Vector{T}(undef, n)
    G = B
    if m > n
        qr_blocked!(B, tau, QR_BLOCK, (first, F) -> nothing)
        G = zeros(T, n, n)
        for j in 1:n, i in 1:j
            G[i, j] = B[i, j]
        end
    end
    V = wantv ? Matrix{T}(I, n, n) : nothing
    # (`G` is changed by the rotations)
    jacobi_columns!(G === B ? B : G, V) || throw(LAPACKException(1))
    s = Vector{R}(undef, n)
    for j in 1:n
        t = zero(R)
        for i in axes(G, 1)
            t += abs2(G[i, j])
        end
        s[j] = sqrt(t)
    end
    order = collect(1:n)
    for i in 2:n # (by insertion, largest first)
        j = i
        while j > 1 && s[order[j - 1]] < s[order[j]]
            order[j - 1], order[j] = order[j], order[j - 1]
            j -= 1
        end
    end
    sorted = Vector{R}(undef, n)
    for j in 1:n
        sorted[j] = s[order[j]] * scale
    end
    Vs = V === nothing ? nothing : V[:, order]
    U = zeros(T, m, nu)
    if nu > 0
        # the columns of `G` of unit length; the ones of a singular value that is zero, and those past the `n`th, are made to complete a basis (of the `Q` of a QR factorization of the others)
        r = size(G, 1)
        W = zeros(T, r, n)
        rank = 0
        for j in 1:n
            sj = s[order[j]]
            sj > floatmin(R) / eps(R) || break
            rank = j
            for i in 1:r
                W[i, j] = G[i, order[j]] / sj
            end
        end
        nq = min(nu, r) # (the columns of the basis of the `r` rows of `G` that are wanted)
        Ur = zeros(T, r, nq)
        for j in 1:min(rank, nq), i in 1:r
            Ur[i, j] = W[i, j]
        end
        if rank < nq
            F = W[:, 1:rank]
            ftau = Vector{T}(undef, min(r, rank))
            qr_blocked!(F, ftau, QR_BLOCK, (first, H) -> nothing)
            E = zeros(T, r, nq - rank)
            for j in 1:nq-rank
                E[rank + j, j] = one(T)
            end
            static_ormqr!('L', 'N', F, ftau, E)
            for j in 1:nq-rank, i in 1:r
                Ur[i, rank + j] = E[i, j]
            end
        end
        for j in 1:nq, i in 1:r
            U[i, j] = Ur[i, j]
        end
        if m > n
            for j in n+1:nu
                U[j, j] = one(T)
            end
            static_ormqr!('L', 'N', B, tau, U)
        end
    end
    return U, sorted, Vs
end

# `(U, S, VT)` with as many columns of `U` as `nu` and rows of `VT` as `nvt` (0, the smaller dimension, or the whole of it)
function svd_factors(A::AbstractMatrix{T}, nu::Int, nvt::Int) where {T}
    m, n = size(A)
    if m >= n
        U, s, V = jacobi_svd(Matrix{T}(A), nu, nvt > 0)
        VT = V === nothing ? Matrix{T}(undef, n, 0) : conjugate_transpose(V) # (empty as the library's)
        return U, s, VT
    end
    # (the transpose is the one that has more rows than columns: its `U` is `V`)
    V, s, U = jacobi_svd(conjugate_transpose(A), nvt, nu > 0)
    VT = conjugate_transpose(V)
    return U === nothing ? Matrix{T}(undef, m, 0) : U, s, nvt > 0 ? VT : Matrix{T}(undef, n, 0)
end

function overwrite!(A::AbstractMatrix, B::AbstractMatrix)
    for j in axes(B, 2), i in axes(B, 1)
        A[i, j] = B[i, j]
    end
    return A
end

function static_gesvd!(jobu::AbstractChar, jobvt::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    (jobu in ('A', 'S', 'O', 'N') && jobvt in ('A', 'S', 'O', 'N')) || throw(ArgumentError("jobu and jobvt must be 'A', 'S', 'O' or 'N'"))
    (jobu == 'O' && jobvt == 'O') && throw(ArgumentError("jobu and jobvt cannot both be O"))
    m, n = size(A)
    k = min(m, n)
    U, S, VT = svd_factors(A, jobu == 'A' ? m : jobu == 'N' ? 0 : k, jobvt == 'A' ? n : jobvt == 'N' ? 0 : k)
    if jobu == 'O'
        overwrite!(A, U)
        return A, S, VT
    elseif jobvt == 'O'
        overwrite!(A, VT)
        return U, S, A
    end
    return U, S, VT
end

function static_gesdd!(job::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    job in ('A', 'S', 'O', 'N') || throw(ArgumentError("job must be 'A', 'S', 'O' or 'N'"))
    m, n = size(A)
    k = min(m, n)
    job == 'N' && return svd_factors(A, 0, 0)
    job == 'A' && return svd_factors(A, m, n)
    job == 'S' && return svd_factors(A, k, k)
    if m >= n
        U, S, VT = svd_factors(A, k, n)
        overwrite!(A, U)
        return A, S, VT
    end
    U, S, VT = svd_factors(A, m, k)
    overwrite!(A, VT)
    return U, S, A
end

## Eigenvalue problems of matrices that are not symmetric: balancing, the Hessenberg form, the Schur form (the QR iteration), eigenvectors, the reordering of a Schur form, and Sylvester's equation
#
# Made to be correct and simple, and not fast: nothing here is blocked.

function check_finite(A)
    all(isfinite, A) || throw(ArgumentError("matrix contains Infs or NaNs"))
    return nothing
end

# Balancing: rows and columns are scaled by powers of two (`A -> D⁻¹ A D`) until their norms are alike. (The library can also permute, to find eigenvalues that stand alone: not done here, so `ilo, ihi` are `1, n`.)
function static_gebal!(job::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    job in ('N', 'P', 'S', 'B') || throw(ArgumentError("job must be 'N', 'P', 'S' or 'B'"))
    n = checksquare(A)
    check_finite(A)
    R = real(T)
    scale = ones(R, n)
    (job == 'S' || job == 'B') || return BlasInt(1), BlasInt(n), scale
    small = floatmin(R) / eps(R) * 2
    large = inv(small)
    changed = true
    while changed
        changed = false
        for i in 1:n
            column_max = zero(R)
            row_max = zero(R)
            for j in 1:n
                column_max = max(column_max, abs(A[j, i]))
                row_max = max(row_max, abs(A[i, j]))
            end
            (iszero(column_max) || iszero(row_max)) && continue
            c = zero(R)
            r = zero(R)
            for j in 1:n
                c += abs2(A[j, i] / column_max)
                r += abs2(A[i, j] / row_max)
            end
            c = sqrt(c) * column_max
            r = sqrt(r) * row_max
            (isfinite(c) && isfinite(r)) || continue
            total = c + r
            g = r / 2
            f = one(R)
            while c < g && max(f, c, column_max) < large && min(r, g, row_max) > small
                f *= 2; c *= 2; column_max *= 2
                r /= 2; g /= 2; row_max /= 2
            end
            g = c / 2
            while g >= r && max(r, row_max) < large && min(f, c, g, column_max) > small
                f /= 2; c /= 2; g /= 2; column_max /= 2
                r *= 2; row_max *= 2
            end
            c + r >= R(0.95) * total && continue
            (f < 1 && scale[i] < 1 && f * scale[i] <= small) && continue
            (f > 1 && scale[i] > 1 && scale[i] >= large / f) && continue
            scale[i] *= f
            changed = true
            for j in 1:n
                A[i, j] /= f
            end
            for j in 1:n
                A[j, i] *= f
            end
        end
    end
    return BlasInt(1), BlasInt(n), scale
end

# the eigenvectors of the balanced matrix made those of the matrix
function static_gebak!(job::AbstractChar, side::AbstractChar, ilo::Integer, ihi::Integer, scale::AbstractVector, V::AbstractMatrix)
    (job == 'S' || job == 'B') || return V
    for j in axes(V, 2), i in Int(ilo):Int(ihi)
        V[i, j] = side == 'R' ? V[i, j] * scale[i] : V[i, j] / scale[i]
    end
    return V
end

# `A = Q H Q'` with `H` upper Hessenberg: reflector `i` is below the subdiagonal in column `i`, and `Q = H(ilo) ... H(ihi-1)`
function static_gehrd!(ilo::Integer, ihi::Integer, A::AbstractMatrix{T}) where {T<:BlasFloat}
    n = checksquare(A)
    check_finite(A)
    tau = zeros(T, max(0, n - 1))
    for i in Int(ilo):Int(ihi)-1
        v = view(A, i+1:Int(ihi), i:i)
        tau[i] = householder!(v, 1)
        reflect_right!(view(A, 1:Int(ihi), i+1:Int(ihi)), v, 1, tau[i], false)
        reflect_left!(view(A, i+1:Int(ihi), i+1:n), v, 1, tau[i], 1:n-i, true)
    end
    return A, tau
end
static_gehrd!(A::AbstractMatrix{T}) where {T<:BlasFloat} = static_gehrd!(1, size(A, 1), A)

function static_ormhr!(side::AbstractChar, trans::AbstractChar, ilo::Integer, ihi::Integer, A::AbstractMatrix{T}, tau::AbstractVector{T}, C::AbstractVecOrMat{T}) where {T<:BlasFloat}
    Cm = as_matrix(C)
    adjoint_ = trans != 'N'
    forward = (side == 'L') == adjoint_
    reflectors = Int(ilo):Int(ihi)-1
    for i in (forward ? (first(reflectors):1:last(reflectors)) : (last(reflectors):-1:first(reflectors)))
        v = view(A, i+1:Int(ihi), i:i)
        if side == 'L'
            reflect_left!(view(Cm, i+1:Int(ihi), :), v, 1, tau[i], 1:size(Cm, 2), adjoint_)
        else
            reflect_right!(view(Cm, :, i+1:Int(ihi)), v, 1, tau[i], adjoint_)
        end
    end
    return C
end

# `Q` of `gehrd!`, in `A`
function static_orghr!(ilo::Integer, ihi::Integer, A::AbstractMatrix{T}, tau::AbstractVector{T}) where {T<:BlasFloat}
    n = checksquare(A)
    Q = Matrix{T}(I, n, n)
    static_ormhr!('L', 'N', ilo, ihi, A, tau, Q)
    return overwrite!(A, Q)
end

# the standard form of a 2 by 2 block of a real Schur form, by a rotation (`lanv2`): either upper triangular, or with equal diagonal entries and off-diagonal entries of opposite signs (a pair of complex eigenvalues).
# Gives the block, and the cosine and sine of the rotation
function standardize_2x2(a::R, b::R, c::R, d::R) where {R<:AbstractFloat}
    cs, sn = one(R), zero(R)
    if iszero(c)
    elseif iszero(b)
        cs, sn = zero(R), one(R)
        a, b, c, d = d, -c, zero(R), a
    elseif iszero(a - d) && signbit(b) != signbit(c)
    else
        temp = a - d
        p = temp / 2
        bcmax = max(abs(b), abs(c))
        bcmis = min(abs(b), abs(c)) * copysign(one(R), b) * copysign(one(R), c)
        scl = max(abs(p), bcmax)
        z = p / scl * p + bcmax / scl * bcmis
        if z >= 4 * eps(R)
            # (real eigenvalues)
            z = p + copysign(sqrt(scl) * sqrt(z), p)
            a = d + z
            d -= bcmax / z * bcmis
            t = hypot(c, z)
            cs, sn = z / t, c / t
            b -= c
            c = zero(R)
        else
            # (complex, or real and almost equal: the diagonal entries are made equal)
            sigma = b + c
            t = hypot(sigma, temp)
            cs = sqrt((one(R) + abs(sigma) / t) / 2)
            sn = -(p / (t * cs)) * copysign(one(R), sigma)
            aa = a * cs + b * sn
            bb = -a * sn + b * cs
            cc = c * cs + d * sn
            dd = -c * sn + d * cs
            a = aa * cs + cc * sn
            b = bb * cs + dd * sn
            c = -aa * sn + cc * cs
            d = -bb * sn + dd * cs
            temp = (a + d) / 2
            a = d = temp
            if !iszero(c)
                if iszero(b)
                    b, c = -c, zero(R)
                    cs, sn = -sn, cs
                elseif signbit(b) == signbit(c)
                    # (real after all)
                    sab, sac = sqrt(abs(b)), sqrt(abs(c))
                    p = copysign(sab * sac, c)
                    t = inv(sqrt(abs(b + c)))
                    a = temp + p
                    d = temp - p
                    b -= c
                    c = zero(R)
                    cs1, sn1 = sab * t, sac * t
                    cs, sn = cs * cs1 - sn * sn1, cs * sn1 + sn * cs1
                end
            end
        end
    end
    return a, b, c, d, cs, sn
end

# `H = G H` on the rows `i`, `i + 1` (in the columns `cols`), and `H = H G'` on the columns (in the rows `rows`), for the plane rotation `G = [conj(c) conj(s); -s c]`
function rotate_rows!(H, i::Int, c, s, cols)
    for j in cols
        x, y = H[i, j], H[i + 1, j]
        H[i, j] = conj(c) * x + conj(s) * y
        H[i + 1, j] = c * y - s * x
    end
    return H
end
function rotate_cols!(H, i::Int, c, s, rows)
    for j in rows
        x, y = H[j, i], H[j, i + 1]
        H[j, i] = c * x + s * y
        H[j, i + 1] = conj(c) * y - conj(s) * x
    end
    return H
end

# the 2 by 2 block at `i` of the real quasi-triangular `H` put in standard form (and the rest of `H`, and `Z`, rotated with it)
function standardize_block!(H::AbstractMatrix{R}, Z, i::Int) where {R<:AbstractFloat}
    n = size(H, 1)
    a, b, c, d, cs, sn = standardize_2x2(H[i, i], H[i, i + 1], H[i + 1, i], H[i + 1, i + 1])
    rotate_rows!(H, i, cs, sn, i+2:n)
    rotate_cols!(H, i, cs, sn, 1:i-1)
    H[i, i], H[i, i + 1], H[i + 1, i], H[i + 1, i + 1] = a, b, c, d
    Z === nothing || rotate_cols!(Z, i, cs, sn, axes(Z, 1))
    return nothing
end

# the eigenvalues of a quasi-triangular matrix, in `w`: the diagonal, and a pair for each 2 by 2 block in standard form, the one of positive imaginary part first
function schur_eigenvalues!(w::AbstractVector, H::AbstractMatrix{T}) where {T}
    n = size(H, 1)
    i = 1
    while i <= n
        if i < n && !iszero(H[i + 1, i]) && T <: Real
            im_ = sqrt(abs(H[i, i + 1])) * sqrt(abs(H[i + 1, i]))
            w[i] = complex(H[i, i], im_)
            w[i + 1] = complex(H[i + 1, i + 1], -im_)
            i += 2
        else
            w[i] = H[i, i]
            i += 1
        end
    end
    return w
end

# whether the entry of the subdiagonal in row `k` is nothing beside its neighbors, in the active block `l:i`
function negligible_subdiagonal(H, k::Int, l::Int, i::Int)
    R = real(eltype(H))
    size1(x) = abs(real(x)) + abs(imag(x))
    sub = size1(H[k, k - 1])
    sub <= floatmin(R) * (size(H, 1) / eps(R)) && return true
    around = size1(H[k - 1, k - 1]) + size1(H[k, k])
    if iszero(around)
        k - 2 >= l && (around += size1(H[k - 1, k - 2]))
        k + 1 <= i && (around += size1(H[k + 1, k]))
    end
    sub <= eps(R) * around || return false
    above = size1(H[k - 1, k])
    ab, ba = max(sub, above), min(sub, above)
    difference = size1(H[k - 1, k - 1] - H[k, k])
    aa, bb = max(size1(H[k, k]), difference), min(size1(H[k, k]), difference)
    s = aa + ab
    return ba * (ab / s) <= max(floatmin(R) * (size(H, 1) / eps(R)), eps(R) * (bb * (aa / s)))
end

# The real Schur form of the upper Hessenberg `H`, in place, by the QR iteration with a double shift (`lahqr`); the rotations are applied to the columns of `Z`
function hessenberg_qr!(H::AbstractMatrix{R}, Z, ilo::Int, ihi::Int) where {R<:AbstractFloat}
    n = size(H, 1)
    i = ihi
    limit = 30 * max(10, ihi - ilo + 1)
    while i >= ilo
        l = ilo
        converged = false
        stalled = 0
        for its in 0:limit
            k = i
            while k > l && !negligible_subdiagonal(H, k, l, i)
                k -= 1
            end
            l = k
            l > ilo && (H[l, l - 1] = zero(R))
            if l >= i - 1
                converged = true
                break
            end
            stalled += 1
            # the two shifts: the eigenvalues of the 2 by 2 block at the bottom, or others when that has not converged
            if stalled % 20 == 0
                s = abs(H[i, i - 1]) + abs(H[i - 1, i - 2])
                h11 = R(0.75) * s + H[i, i]
                h12, h21, h22 = R(-0.4375) * s, s, h11
            elseif stalled % 10 == 0
                s = abs(H[l + 1, l]) + abs(H[l + 2, l + 1])
                h11 = R(0.75) * s + H[l, l]
                h12, h21, h22 = R(-0.4375) * s, s, h11
            else
                h11, h21, h12, h22 = H[i - 1, i - 1], H[i, i - 1], H[i - 1, i], H[i, i]
            end
            s = abs(h11) + abs(h12) + abs(h21) + abs(h22)
            rt1r = rt1i = rt2r = rt2i = zero(R)
            if !iszero(s)
                h11 /= s; h12 /= s; h21 /= s; h22 /= s
                tr = (h11 + h22) / 2
                det = (h11 - tr) * (h22 - tr) - h12 * h21
                root = sqrt(abs(det))
                if det >= 0
                    rt1r = rt2r = tr * s
                    rt1i = root * s
                    rt2i = -rt1i
                else
                    rt1r, rt2r = tr + root, tr - root
                    if abs(rt1r - h22) <= abs(rt2r - h22)
                        rt1r = rt2r = rt1r * s
                    else
                        rt1r = rt2r = rt2r * s
                    end
                end
            end
            # where the sweep can start: two small entries of the subdiagonal in a row
            m = i - 2
            v1 = v2 = v3 = zero(R)
            while true
                h21s = H[m + 1, m]
                s = abs(H[m, m] - rt2r) + abs(rt2i) + abs(h21s)
                h21s /= s
                v1 = h21s * H[m, m + 1] + (H[m, m] - rt1r) * ((H[m, m] - rt2r) / s) - rt1i * (rt2i / s)
                v2 = h21s * (H[m, m] + H[m + 1, m + 1] - rt1r - rt2r)
                v3 = h21s * H[m + 2, m + 1]
                s = abs(v1) + abs(v2) + abs(v3)
                v1 /= s; v2 /= s; v3 /= s
                m == l && break
                abs(H[m, m - 1]) * (abs(v2) + abs(v3)) <= eps(R) * abs(v1) * (abs(H[m - 1, m - 1]) + abs(H[m, m]) + abs(H[m + 1, m + 1])) && break
                m -= 1
            end
            # the double shift sweep: the bulge is chased down by reflectors of 3 (and a last one of 2)
            for k in m:i-1
                nr = min(3, i - k + 1)
                if k > m
                    v1, v2 = H[k, k - 1], H[k + 1, k - 1]
                    v3 = nr == 3 ? H[k + 2, k - 1] : zero(R)
                end
                tail = hypot(v2, v3)
                beta, t, u2, u3 = v1, zero(R), zero(R), zero(R)
                if !iszero(tail)
                    beta = -copysign(hypot(v1, tail), v1)
                    t = (beta - v1) / beta
                    u2 = v2 / (v1 - beta)
                    u3 = v3 / (v1 - beta)
                end
                if k > m
                    H[k, k - 1] = beta
                    H[k + 1, k - 1] = zero(R)
                    k < i - 1 && (H[k + 2, k - 1] = zero(R))
                elseif m > l
                    H[k, k - 1] *= one(R) - t
                end
                for j in k:n
                    total = H[k, j] + u2 * H[k + 1, j]
                    nr == 3 && (total += u3 * H[k + 2, j])
                    total *= t
                    H[k, j] -= total
                    H[k + 1, j] -= total * u2
                    nr == 3 && (H[k + 2, j] -= total * u3)
                end
                for j in 1:min(k + 3, i)
                    total = H[j, k] + u2 * H[j, k + 1]
                    nr == 3 && (total += u3 * H[j, k + 2])
                    total *= t
                    H[j, k] -= total
                    H[j, k + 1] -= total * u2
                    nr == 3 && (H[j, k + 2] -= total * u3)
                end
                if Z !== nothing
                    for j in axes(Z, 1)
                        total = Z[j, k] + u2 * Z[j, k + 1]
                        nr == 3 && (total += u3 * Z[j, k + 2])
                        total *= t
                        Z[j, k] -= total
                        Z[j, k + 1] -= total * u2
                        nr == 3 && (Z[j, k + 2] -= total * u3)
                    end
                end
            end
        end
        converged || throw(LAPACKException(i))
        l == i - 1 && standardize_block!(H, Z, l)
        i = l - 1
    end
    return H
end

# the rotation `G` of `rotate_rows!` that takes `(x, y)` to `(r, 0)`
function complex_rotation(x::T, y::T) where {T}
    r = hypot(abs(x), abs(y))
    iszero(r) && return one(T), zero(T)
    return x / r, y / r
end

# The Schur form (upper triangular) of a complex upper Hessenberg `H`, by the QR iteration with one shift
function hessenberg_qr!(H::AbstractMatrix{T}, Z, ilo::Int, ihi::Int) where {T<:Complex}
    R = real(T)
    n = size(H, 1)
    i = ihi
    limit = 30 * max(10, ihi - ilo + 1)
    while i >= ilo
        l = ilo
        converged = false
        stalled = 0
        for its in 0:limit
            k = i
            while k > l && !negligible_subdiagonal(H, k, l, i)
                k -= 1
            end
            l = k
            l > ilo && (H[l, l - 1] = zero(T))
            if l >= i
                converged = true
                break
            end
            stalled += 1
            # the shift: the eigenvalue of the 2 by 2 block at the bottom that is nearest to its last entry, or another when that has not converged
            shift = H[i, i]
            if stalled % 10 == 0
                shift += R(0.75) * abs(H[i, i - 1])
            else
                a, b, c, d = H[i - 1, i - 1], H[i - 1, i], H[i, i - 1], H[i, i]
                s = abs(a) + abs(b) + abs(c) + abs(d)
                if !iszero(s)
                    half = (a / s - d / s) / 2
                    product = (b / s) * (c / s)
                    root = sqrt(half * half + product)
                    real(conj(half) * root) < 0 && (root = -root)
                    denominator = half + root
                    iszero(denominator) || (shift = d - s * (product / denominator))
                end
            end
            x, y = H[l, l] - shift, H[l + 1, l]
            for k in l:i-1
                k > l && ((x, y) = (H[k, k - 1], H[k + 1, k - 1]))
                c, s = complex_rotation(x, y)
                rotate_rows!(H, k, c, s, max(k - 1, l):n)
                k > l && (H[k + 1, k - 1] = zero(T))
                rotate_cols!(H, k, c, s, 1:min(k + 2, i))
                Z === nothing || rotate_cols!(Z, k, c, s, axes(Z, 1))
            end
        end
        converged || throw(LAPACKException(i))
        i -= 1
    end
    return H
end

# the Schur form of the upper Hessenberg `H` (what is below its subdiagonal is cleared), and its eigenvalues. A matrix with entries so large or small that their products are not numbers is scaled first
function schur_of_hessenberg!(H::AbstractMatrix{T}, Z, ilo::Int, ihi::Int) where {T}
    R = real(T)
    n = size(H, 1)
    for j in 1:n, i in j+2:n
        H[i, j] = zero(T)
    end
    check_finite(H)
    factor = safe_scale(largest_abs(H))
    if !isone(factor)
        for j in 1:n, i in 1:n
            H[i, j] /= factor
        end
    end
    hessenberg_qr!(H, Z, ilo, ihi)
    w = schur_eigenvalues!(Vector{Complex{R}}(undef, n), H)
    if !isone(factor)
        for j in 1:n, i in 1:n
            H[i, j] *= factor
        end
        for i in 1:n
            w[i] *= factor
        end
    end
    return H, w
end

function static_hseqr!(job::AbstractChar, compz::AbstractChar, ilo::Integer, ihi::Integer, H::AbstractMatrix{T}, Z::AbstractMatrix{T}) where {T<:BlasFloat}
    n = checksquare(H)
    if compz == 'I'
        for j in 1:n, i in 1:n
            Z[i, j] = i == j ? one(T) : zero(T)
        end
    end
    _, w = schur_of_hessenberg!(H, compz == 'N' ? nothing : Z, Int(ilo), Int(ihi))
    return H, Z, w
end
static_hseqr!(H::StridedMatrix{T}, Z::StridedMatrix{T}) where {T<:BlasFloat} = static_hseqr!('S', 'V', 1, size(H, 1), H, Z)
static_hseqr!(H::StridedMatrix{T}) where {T<:BlasFloat} = static_hseqr!('S', 'I', 1, size(H, 1), H, similar(H))

# the eigenvalues of a real matrix as the library returns them from `gees!` and `trsen!`: real numbers if they all are
function real_if_all(::Type{T}, w::Vector{Complex{T}}) where {T<:Real}
    wr = T[real(x) for x in w]
    wi = T[imag(x) for x in w]
    return iszero(wi) ? wr : complex.(wr, wi)
end

# `A = Z T Z'`: `T` (in `A`), `Z` (or `nothing`) and the eigenvalues
function schur_factors!(A::AbstractMatrix{T}, wantz::Bool) where {T}
    n = checksquare(A)
    _, tau = static_gehrd!(1, n, A)
    Z = wantz ? static_orghr!(1, n, copy(A), tau) : nothing
    _, w = schur_of_hessenberg!(A, Z, 1, n)
    return Z, w
end

function static_gees!(jobvs::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    n = checksquare(A)
    Z, w = schur_factors!(A, jobvs == 'V')
    vs = Z === nothing ? Matrix{T}(undef, T <: Complex ? 1 : 0, n) : Z # (empty, or not used, as the library's)
    if T <: Complex
        return A, vs, w
    end
    values = real_if_all(T, w)
    return values isa Vector{T} ? (A, vs, values) : (A, vs, values)
end

# `M x = b` for a small `M`, by elimination with partial pivoting, in place (the solution in `b`). A pivot that is smaller than `smallest` is made that: true when one was
function solve_small!(M::Matrix{T}, b::Vector{T}, smallest) where {T}
    n = length(b)
    perturbed = false
    for k in 1:n
        p = k
        for i in k+1:n
            abs(M[i, k]) > abs(M[p, k]) && (p = i)
        end
        if p != k
            for j in 1:n
                M[k, j], M[p, j] = M[p, j], M[k, j]
            end
            b[k], b[p] = b[p], b[k]
        end
        if abs(M[k, k]) < real(smallest)
            M[k, k] = smallest
            perturbed = true
        end
        for i in k+1:n
            f = M[i, k] / M[k, k]
            for j in k+1:n
                M[i, j] -= f * M[k, j]
            end
            b[i] -= f * b[k]
        end
    end
    for k in n:-1:1
        for j in k+1:n
            b[k] -= M[k, j] * b[j]
        end
        b[k] /= M[k, k]
    end
    return perturbed
end

# the eigenvector of the quasi-triangular `S` for its eigenvalue `lambda` at the diagonal entry `k`, by back substitution (in complex numbers, for a real `S` as for a complex one)
function triangular_eigenvector(S::AbstractMatrix, k::Int, lambda::Complex{R}) where {R}
    n = size(S, 1)
    x = zeros(Complex{R}, n)
    top, bottom = k, k
    if k < n && !iszero(S[k + 1, k])
        bottom = k + 1
    elseif k > 1 && !iszero(S[k, k - 1])
        top = k - 1
    end
    if top == bottom
        x[k] = 1
    else
        x[top] = S[top, bottom]
        x[bottom] = lambda - S[top, top]
    end
    smallest = max(eps(R) * (abs(real(lambda)) + abs(imag(lambda))), floatmin(R) / eps(R))
    large = sqrt(floatmax(R)) / max(n, 1)
    j = top - 1
    while j >= 1
        first_ = j > 1 && !iszero(S[j, j - 1]) ? j - 1 : j
        width = j - first_ + 1
        M = Matrix{Complex{R}}(undef, width, width)
        b = zeros(Complex{R}, width)
        for r in 1:width
            row = first_ + r - 1
            for c in 1:width
                M[r, c] = S[row, first_ + c - 1] - (r == c ? lambda : zero(lambda))
            end
            for m in j+1:bottom
                b[r] -= S[row, m] * x[m]
            end
        end
        solve_small!(M, b, Complex{R}(smallest))
        for r in 1:width
            x[first_ + r - 1] = b[r]
        end
        biggest = zero(R)
        for m in first_:bottom
            biggest = max(biggest, abs(real(x[m])), abs(imag(x[m])))
        end
        if biggest > large
            for m in first_:bottom
                x[m] /= biggest
            end
        end
        j = first_ - 1
    end
    return x
end

# the conjugate transpose of `S` with the order of its rows and columns reversed, which is quasi-triangular again: its eigenvectors, reversed, are the left eigenvectors of `S`
function reversed_adjoint(S::AbstractMatrix{T}) where {T}
    n = size(S, 1)
    return T[conj(S[n + 1 - j, n + 1 - i]) for i in 1:n, j in 1:n]
end

# The right eigenvectors (`left = false`) or left ones of the quasi-triangular `S`, taken by `Q` (`nothing`: not taken), in the columns of `V`. For a real `S` a pair of complex eigenvalues has the real part of the vector in its first column
# and the imaginary part in the second, as the library has it. Each is given to `normalize_vector` before it is stored.
function schur_eigenvectors!(V::AbstractMatrix{T}, S::AbstractMatrix{T}, Q, left::Bool, normalize_vector::F) where {T, F}
    n = size(S, 1)
    R = real(T)
    w = schur_eigenvalues!(Vector{Complex{R}}(undef, n), S)
    # (scaled to a largest entry of 1, which the eigenvectors are the same for: the thresholds of the back substitution are for such a matrix)
    largest = largest_abs(S)
    factor = iszero(largest) ? one(R) : largest
    scaled = T[S[i, j] / factor for i in 1:n, j in 1:n]
    M = left ? reversed_adjoint(scaled) : scaled
    k = 1
    while k <= n
        lambda = w[k]
        x = if left
            reverse!(triangular_eigenvector(M, n + 1 - k, conj(lambda / factor)))
        else
            triangular_eigenvector(M, k, lambda / factor)
        end
        v = x
        if Q !== nothing
            v = zeros(Complex{R}, size(Q, 1))
            for j in 1:n, i in axes(Q, 1)
                v[i] += Q[i, j] * x[j]
            end
        end
        normalize_vector(v)
        if T <: Complex
            for i in 1:n
                V[i, k] = v[i]
            end
            k += 1
        elseif iszero(imag(lambda))
            for i in 1:n
                V[i, k] = real(v[i])
            end
            k += 1
        else
            for i in 1:n
                V[i, k] = real(v[i])
                V[i, k + 1] = imag(v[i])
            end
            k += 2
        end
    end
    return V
end

# (the normalization of `trevc`: the largest entry has `|re| + |im| = 1`)
function normalize_largest!(v)
    biggest = zero(real(eltype(v)))
    for x in v
        biggest = max(biggest, abs(real(x)) + abs(imag(x)))
    end
    iszero(biggest) || (v ./= biggest)
    return v
end

Base.@constprop :aggressive function static_trevc!(side::AbstractChar, howmny::AbstractChar, select::AbstractVector{BlasInt}, S::AbstractMatrix{T},
                                                   VL::AbstractMatrix{T} = similar(S), VR::AbstractMatrix{T} = similar(S)) where {T<:BlasFloat}
    side in ('L', 'R', 'B') || throw(ArgumentError("side argument must be 'L' (left eigenvectors), 'R' (right eigenvectors), or 'B' (both)"))
    howmny in ('A', 'B') || throw(ArgumentError("only all the eigenvectors (`howmny` 'A' or 'B') are computed without a library"))
    side == 'R' || schur_eigenvectors!(VL, S, howmny == 'B' ? copy(VL) : nothing, true, normalize_largest!)
    side == 'L' || schur_eigenvectors!(VR, S, howmny == 'B' ? copy(VR) : nothing, false, normalize_largest!)
    side == 'L' && return VL
    side == 'R' && return VR
    return VL, VR
end

# (the normalization of `geev`: unit length; and, where `rotate`, which is for a vector that is complex, the entry of largest modulus real: positive for a complex matrix, and of the sign that its real part had for a real one,
# `keep_sign`, as the library's rotations leave it. A real vector keeps its sign)
function normalize_unit!(v, rotate::Bool, keep_sign::Bool)
    R = real(eltype(v))
    p = 1
    biggest = largest_abs(v)
    iszero(biggest) && return v
    total = zero(R)
    largest = -one(R)
    for i in eachindex(v)
        m = abs2(v[i] / biggest)
        total += m
        m > largest && ((largest, p) = (m, i))
    end
    len = sqrt(total) * biggest
    phase = rotate ? conj(v[p]) / abs(v[p]) : one(eltype(v))
    rotate && keep_sign && signbit(real(v[p])) && (phase = -phase)
    for i in eachindex(v)
        v[i] = v[i] / len * phase
    end
    rotate && (v[p] = real(v[p]))
    return v
end

# the eigenvalues and eigenvectors of `A`, balanced as `balance` says
function general_eigen!(balance::AbstractChar, wantl::Bool, wantr::Bool, A::AbstractMatrix{T}) where {T}
    n = checksquare(A)
    check_finite(A)
    R = real(T)
    ilo, ihi, scale = static_gebal!(balance, A)
    abnrm = zero(R)
    for j in 1:n
        total = zero(R)
        for i in 1:n
            total += abs(A[i, j])
        end
        abnrm = max(abnrm, total)
    end
    Z, w = schur_factors!(A, wantl || wantr)
    VL = wantl ? Matrix{T}(undef, n, n) : Matrix{T}(undef, n, 0) # (empty as the library's are)
    VR = wantr ? Matrix{T}(undef, n, n) : Matrix{T}(undef, n, 0)
    # (the vectors are of the balanced matrix: scaled back, and then normalized)
    back = (side, v) -> begin
        for i in eachindex(v)
            v[i] = side == 'R' ? v[i] * scale[i] : v[i] / scale[i]
        end
        normalize_unit!(v, T <: Complex || any(x -> !iszero(imag(x)), v), T <: Real)
    end
    wantl && schur_eigenvectors!(VL, A, Z, true, v -> back('L', v))
    wantr && schur_eigenvectors!(VR, A, Z, false, v -> back('R', v))
    return w, VL, VR, ilo, ihi, scale, abnrm
end

function static_geevx!(balanc::AbstractChar, jobvl::AbstractChar, jobvr::AbstractChar, sense::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    sense == 'N' || throw(ArgumentError("the condition numbers of eigenvalues (`sense` other than 'N') are not computed without a library"))
    n = checksquare(A)
    R = real(T)
    w, VL, VR, ilo, ihi, scale, abnrm = general_eigen!(balanc, jobvl == 'V', jobvr == 'V', A)
    # (vectors that were not asked for are empty the other way around than `geev!`'s, as the library's are)
    jobvl == 'V' || (VL = Matrix{T}(undef, 0, n))
    jobvr == 'V' || (VR = Matrix{T}(undef, 0, n))
    rconde, rcondv = zeros(R, n), zeros(R, n)
    if T <: Complex
        return A, w, VL, VR, ilo, ihi, scale, abnrm, rconde, rcondv
    else
        return A, T[real(x) for x in w], T[imag(x) for x in w], VL, VR, ilo, ihi, scale, abnrm, rconde, rcondv
    end
end

function static_geev!(jobvl::AbstractChar, jobvr::AbstractChar, A::AbstractMatrix{T}) where {T<:BlasFloat}
    w, VL, VR = general_eigen!('B', jobvl == 'V', jobvr == 'V', A)
    if T <: Complex
        return w, VL, VR
    else
        return T[real(x) for x in w], T[imag(x) for x in w], VL, VR
    end
end

# `op(A) X + isgn X op(B) = C` for quasi-triangular `A` and `B`, `X` in `C`: a block of `X` at a time, from the blocks of the diagonals of `A` and `B`
function static_trsyl!(transa::AbstractChar, transb::AbstractChar, A::AbstractMatrix{T}, B::AbstractMatrix{T}, C::AbstractMatrix{T}, isgn::Int = 1) where {T<:BlasFloat}
    m, n = checksquare(A), checksquare(B)
    size(C) == (m, n) || throw(DimensionMismatch("dimensions of A, ($m,$n), and C, $(size(C)), must match"))
    R = real(T)
    opA = transa == 'N' ? Matrix{T}(A) : conjugate_transpose(A)
    opB = transb == 'N' ? Matrix{T}(B) : conjugate_transpose(B)
    blocksA = diagonal_blocks(A)
    blocksB = diagonal_blocks(B)
    # (`op(A)` upper: the last rows of `X` are found first; `op(B)` upper: the first columns)
    transa == 'N' && reverse!(blocksA)
    transb == 'N' || reverse!(blocksB)
    largest = max(largest_abs(opA), largest_abs(opB))
    smallest = max(eps(R) * largest, floatmin(R) / eps(R))
    for J in blocksB, I in blocksA
        p, q = length(I), length(J)
        M = zeros(T, p * q, p * q)
        b = Vector{T}(undef, p * q)
        for (c, j) in enumerate(J), (r, i) in enumerate(I)
            row = r + (c - 1) * p
            total = C[i, j]
            for k in (transa == 'N' ? (last(I)+1:m) : (1:first(I)-1))
                total -= opA[i, k] * C[k, j]
            end
            for k in (transb == 'N' ? (1:first(J)-1) : (last(J)+1:n))
                total -= isgn * C[i, k] * opB[k, j]
            end
            b[row] = total
            for (r2, i2) in enumerate(I)
                M[row, r2 + (c - 1) * p] += opA[i, i2]
            end
            for (c2, j2) in enumerate(J)
                M[row, r + (c2 - 1) * p] += isgn * opB[j2, j]
            end
        end
        # (a pivot that is nothing: `A` and `-isgn * B` have eigenvalues that are the same, or close)
        solve_small!(M, b, T(smallest)) && throw(LAPACKException(1))
        for (c, j) in enumerate(J), (r, i) in enumerate(I)
            C[i, j] = b[r + (c - 1) * p]
        end
    end
    return C, one(R)
end

block_size(S, j::Int) = j < size(S, 1) && !iszero(S[j + 1, j]) ? 2 : 1

function diagonal_blocks(S::AbstractMatrix)
    blocks = UnitRange{Int}[]
    j = 1
    while j <= size(S, 1)
        w = block_size(S, j)
        push!(blocks, j:j+w-1)
        j += w
    end
    return blocks
end

# The blocks of the diagonal of the Schur form `S` that start at `j` (of `p` rows) and after it (of `q`) exchanged, by a unitary similarity that is applied to `Q` too (`laexc`)
function swap_blocks!(S::AbstractMatrix{T}, Q, j::Int, p::Int, q::Int) where {T}
    n = size(S, 1)
    if p == 1 && q == 1
        a, b = S[j, j], S[j + 1, j + 1]
        if T <: Complex
            c, s = complex_rotation(S[j, j + 1], b - a)
            rotate_rows!(S, j, c, s, j:n)
            rotate_cols!(S, j, c, s, 1:j+1)
            Q === nothing || rotate_cols!(Q, j, c, s, axes(Q, 1))
        else
            r = hypot(S[j, j + 1], b - a)
            iszero(r) && return nothing
            cs, sn = S[j, j + 1] / r, (b - a) / r
            rotate_rows!(S, j, cs, sn, j:n)
            rotate_cols!(S, j, cs, sn, 1:j+1)
            Q === nothing || rotate_cols!(Q, j, cs, sn, axes(Q, 1))
        end
        S[j, j], S[j + 1, j + 1], S[j + 1, j] = b, a, zero(T)
        return nothing
    end
    # the columns of `[-X; I]`, with `A11 X - X A22 = A12`, span the subspace of the eigenvalues of the second block: a QR factorization of them gives the similarity that puts them first
    w = p + q
    M = zeros(T, p * q, p * q)
    b = Vector{T}(undef, p * q)
    block = j:j+w-1
    largest = largest_abs(view(S, block, block))
    for c in 1:q, r in 1:p
        row = r + (c - 1) * p
        b[row] = S[j + r - 1, j + p + c - 1]
        for r2 in 1:p
            M[row, r2 + (c - 1) * p] += S[j + r - 1, j + r2 - 1]
        end
        for c2 in 1:q
            M[row, r + (c2 - 1) * p] -= S[j + p + c2 - 1, j + p + c - 1]
        end
    end
    solve_small!(M, b, T(max(eps(real(T)) * largest, floatmin(real(T)))))
    V = zeros(T, w, q)
    for c in 1:q
        for r in 1:p
            V[r, c] = -b[r + (c - 1) * p]
        end
        V[p + c, c] = one(T)
    end
    tau = Vector{T}(undef, q)
    qr_panel!(V, tau, 1:q)
    U = Matrix{T}(I, w, w)
    static_ormqr!('L', 'N', V, tau, U)
    D = product('C', U, 'N', product('N', S[block, block], 'N', U))
    for c in 1:q, r in q+1:w
        abs(D[r, c]) <= 100 * eps(real(T)) * largest || throw(LAPACKException(1)) # (the blocks are too close to be exchanged)
        D[r, c] = zero(T)
    end
    j + w <= n && (S[block, j+w:n] = product('C', U, 'N', S[block, j+w:n]))
    j > 1 && (S[1:j-1, block] = product('N', S[1:j-1, block], 'N', U))
    S[block, block] = D
    Q === nothing || (Q[:, block] = product('N', Q[:, block], 'N', U))
    if T <: Real
        q == 2 && standardize_block!(S, Q, j)
        p == 2 && standardize_block!(S, Q, j + q)
    end
    return nothing
end

# `op(A) * op(B)`, as a new matrix
function product(transa::AbstractChar, A::Matrix{T}, transb::AbstractChar, B::Matrix{T}) where {T}
    C = Matrix{T}(undef, size(A, transa == 'N' ? 1 : 2), size(B, transb == 'N' ? 2 : 1))
    return static_gemm!(transa, transb, one(T), A, B, zero(T), C)
end

# the block that starts at the row `from` moved up or down until it starts at the row `to` (a block of 2 that comes apart on the way, into two real eigenvalues, is moved one after the other)
function move_block!(S::AbstractMatrix, Q, from::Int, to::Int)
    size_ = block_size(S, from)
    if to < from
        j = from
        while j > to
            above = j > 2 && !iszero(S[j - 1, j - 2]) ? 2 : 1
            swap_blocks!(S, Q, j - above, above, size_)
            j -= above
            if size_ == 2 && block_size(S, j) == 1
                move_block!(S, Q, j + 1, min(j, to) + 1)
                size_ = 1
            end
        end
        return j
    end
    j = from
    while j < to && j + size_ <= size(S, 1)
        below = block_size(S, j + size_)
        swap_blocks!(S, Q, j, size_, below)
        j += below
        size_ == 2 && block_size(S, j) == 1 && (size_ = 1)
    end
    return j
end

function static_trexc!(compq::AbstractChar, ifst::Integer, ilst::Integer, S::AbstractMatrix{T}, Q::AbstractMatrix{T}) where {T<:BlasFloat}
    n = checksquare(S)
    (1 <= ifst <= n && 1 <= ilst <= n) || throw(ArgumentError("ifst and ilst must be between 1 and $n"))
    from, to = Int(ifst), Int(ilst)
    from > 1 && !iszero(S[from, from - 1]) && (from -= 1)
    to > 1 && !iszero(S[to, to - 1]) && (to -= 1)
    move_block!(S, compq == 'V' ? Q : nothing, from, to)
    return S, Q
end
static_trexc!(ifst::Integer, ilst::Integer, S::AbstractMatrix{T}, Q::AbstractMatrix{T}) where {T<:BlasFloat} = static_trexc!('V', ifst, ilst, S, Q)

# the selected eigenvalues moved to the top of the Schur form, in their order
function static_trsen!(job::AbstractChar, compq::AbstractChar, select::AbstractVector{BlasInt}, S::AbstractMatrix{T}, Q::AbstractMatrix{T}) where {T<:BlasFloat}
    job == 'N' || throw(ArgumentError("the condition numbers of a reordered Schur form (`job` other than 'N') are not computed without a library"))
    n = checksquare(S)
    length(select) == n || throw(DimensionMismatch("select has length $(length(select)), but needs $n"))
    placed = 0
    j = 1
    while j <= n
        w = T <: Real ? block_size(S, j) : 1
        wanted = !iszero(select[j]) || (w == 2 && !iszero(select[j + 1]))
        if wanted
            j == placed + 1 || move_block!(S, compq == 'V' ? Q : nothing, j, placed + 1)
            placed += w
        end
        j += w
    end
    R = real(T)
    w = schur_eigenvalues!(Vector{Complex{R}}(undef, n), S)
    if T <: Complex
        return S, Q, w, zero(R), zero(R)
    end
    values = real_if_all(T, w)
    return values isa Vector{T} ? (S, Q, values, zero(R), zero(R)) : (S, Q, values, zero(R), zero(R))
end
static_trsen!(select::AbstractVector{BlasInt}, S::AbstractMatrix{T}, Q::AbstractMatrix{T}) where {T<:BlasFloat} = static_trsen!('N', 'V', select, S, Q)

## Others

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

## Inverse from a Cholesky factor, pivoted Cholesky, condition estimates, and the LQ factorization (`potri!`, `pstrf!`, `gecon!`, `gelqf!`, `ormlq!`, `orglq!`)

# the inverse of `A = L L'` (or `U' U`) from its factor, in the triangle `uplo`: what `inv(cholesky(A))` calls
function static_potri!(uplo::AbstractChar, A::AbstractMatrix{T}) where {T}
    chkuplo(uplo)
    chkstride1(A)
    n = checksquare(A)
    for i in 1:n
        iszero(A[i, i]) && throw(SingularException(i))
    end
    X = Matrix{T}(I, n, n)
    static_potrs!(uplo, A, X)
    for j in 1:n, i in (uplo == 'U' ? (1:j) : (j:n))
        A[i, j] = X[i, j]
    end
    return A
end

# The Cholesky factorization with the largest remaining diagonal element as the pivot each time (LAPACK's `pstf2`), for `tol` the smallest pivot that is accepted (a negative `tol` is `n * eps * the largest diagonal element`):
# `A[piv, piv] = L L'` (or `U' U`), of the rank that was found, with `info = 1` when it is less than `n`. It is written for the upper triangle, and the lower one is that of the adjoint (`u` and `setu!`).
function static_pstrf!(uplo::AbstractChar, A::AbstractMatrix{T}, tol::Real) where {T<:BlasFloat}
    chkuplo(uplo)
    chkstride1(A)
    n = checksquare(A)
    R = real(T)
    upper = uplo == 'U'
    u(i, j) = upper ? A[i, j] : conj(A[j, i])
    setu!(v, i, j) = upper ? (A[i, j] = v) : (A[j, i] = conj(v))
    piv = collect(BlasInt, 1:n)
    n == 0 && return A, piv, convert(BlasInt, 0), convert(BlasInt, 0)
    pvt = 1
    ajj = real(A[1, 1])
    for i in 2:n
        d = real(A[i, i])
        if d > ajj
            pvt, ajj = i, d
        end
    end
    if ajj <= 0 || isnan(ajj)
        return A, piv, convert(BlasInt, 0), convert(BlasInt, 1)
    end
    dstop = tol < 0 ? n * eps(R) * ajj : R(tol)
    work = zeros(R, n)      # (what the rows above have taken off each diagonal element)
    left = Vector{R}(undef, n)
    for j in 1:n
        for i in j:n
            j > 1 && (work[i] += abs2(u(j - 1, i)))
            left[i] = real(u(i, i)) - work[i]
        end
        if j > 1
            pvt = j
            for i in j+1:n
                left[i] > left[pvt] && (pvt = i)
            end
            ajj = left[pvt]
            if ajj <= dstop || isnan(ajj)
                setu!(convert(T, ajj), j, j)
                return A, piv, convert(BlasInt, j - 1), convert(BlasInt, 1)
            end
        end
        if j != pvt
            setu!(u(j, j), pvt, pvt)
            for i in 1:j-1
                a, b = u(i, j), u(i, pvt)
                setu!(b, i, j)
                setu!(a, i, pvt)
            end
            for i in pvt+1:n
                a, b = u(j, i), u(pvt, i)
                setu!(b, j, i)
                setu!(a, pvt, i)
            end
            for i in j+1:pvt-1
                a = conj(u(j, i))
                setu!(conj(u(i, pvt)), j, i)
                setu!(a, i, pvt)
            end
            setu!(conj(u(j, pvt)), j, pvt)
            work[j], work[pvt] = work[pvt], work[j]
            piv[j], piv[pvt] = piv[pvt], piv[j]
        end
        ajj = sqrt(ajj)
        setu!(convert(T, ajj), j, j)
        for k in j+1:n  # (the row `j` after the diagonal, with the rows above it taken out and then divided by the diagonal)
            v = u(j, k)
            for i in 1:j-1
                v -= conj(u(i, j)) * u(i, k)
            end
            setu!(v / ajj, j, k)
        end
    end
    return A, piv, convert(BlasInt, n), convert(BlasInt, 0)
end

# Higham's estimate of the 1-norm of a matrix `B` that is only known by what it does to a vector (LAPACK's `lacn2`): `apply!(x, false)` is `x = B x`, and `apply!(x, true)` is `x = B' x`
lacn_sign(x::Real) = x >= 0 ? one(x) : -one(x)
lacn_sign(x::Complex) = (a = abs(x); a > floatmin(real(x)) ? x / a : one(x))
lacn_same_signs(x::AbstractVector{<:Real}, signs) = all(i -> lacn_sign(x[i]) == signs[i], eachindex(x))
lacn_same_signs(x::AbstractVector{<:Complex}, signs) = false
lacn_size(x::Real) = x
lacn_size(x::Complex) = abs(x)
function estimate_norm1(apply!, n::Int, ::Type{T}) where {T}
    R = real(T)
    x = fill(one(T) / n, n)
    apply!(x, false)
    n == 1 && return R(abs(x[1]))
    est = sum(abs, x)
    signs = map(lacn_sign, x)
    copyto!(x, signs)
    apply!(x, true)
    j = argmax(map(abs, x))
    iter = 2
    while true
        fill!(x, zero(T))
        x[j] = one(T)
        apply!(x, false)
        estold = est
        est = sum(abs, x)
        (lacn_same_signs(x, signs) || est <= estold) && break
        signs = map(lacn_sign, x)
        copyto!(x, signs)
        apply!(x, true)
        jlast = j
        j = argmax(map(abs, x))
        (lacn_size(x[jlast]) != abs(x[j]) && iter < 5) || break
        iter += 1
    end
    altsgn = one(R)
    for i in 1:n
        x[i] = altsgn * (1 + R(i - 1) / (n - 1))
        altsgn = -altsgn
    end
    apply!(x, false)
    temp = 2 * (sum(abs, x) / (3 * n))
    return temp > est ? R(temp) : R(est)
end

# the reciprocal of the condition number of `A` in the 1-norm (`'1'` or `'O'`) or the infinity norm, from its LU factors in `A` and `anorm`, the norm of the matrix
function static_gecon!(normtype::AbstractChar, A::AbstractMatrix{T}, anorm::Real) where {T<:BlasFloat}
    normtype in ('0', '1', 'I') || throw(ArgumentError("argument #1 must be one of '0', '1', or 'I', but is '$normtype'"))
    chkstride1(A)
    n = checksquare(A)
    R = real(T)
    n == 0 && return one(R)
    (anorm == 0 || isinf(anorm)) && return zero(R)
    isnan(anorm) && return R(anorm)
    # (`inv(A) x` is `inv(U) inv(L) x`, and `inv(A)' x` is `inv(L') inv(U') x`; for the infinity norm the matrix whose 1-norm is estimated is `inv(A)'`)
    inverse!(x) = (static_trsv!('L', 'N', 'U', A, x); static_trsv!('U', 'N', 'N', A, x); x)
    inverse_adjoint!(x) = (static_trsv!('U', 'C', 'N', A, x); static_trsv!('L', 'C', 'U', A, x); x)
    apply!(x, adjoint::Bool) = (adjoint == (normtype == 'I') ? inverse!(x) : inverse_adjoint!(x))
    ainvnm = estimate_norm1(apply!, n, T)
    return ainvnm == 0 ? zero(R) : (one(R) / ainvnm) / R(anorm)
end

# The LQ factorization: row `k` of `A` is reflected (conjugated, as LAPACK does) so that `Q = H_k' ... H_1'` and `L` is the lower triangle (the generic `lq!` of LinearAlgebra, which is what `LQPackedQ` expects)
function static_gelqf!(A::AbstractMatrix{T}, tau::AbstractVector{T}) where {T<:BlasFloat}
    chkstride1(A, tau)
    m, n = size(A)
    check_size("the length of tau", length(tau), min(m, n))
    fill!(tau, zero(T))
    for k in 1:min(n - 1 + !(T <: Real), m)
        x = view(A, k, k:n)
        T <: Real || conj!(x)
        tau[k] = LinearAlgebra.reflector!(x)
        LinearAlgebra.reflectorApply!(view(A, k+1:m, k:n), x, tau[k])
        T <: Real || conj!(x)
    end
    return A, tau
end
static_gelqf!(A::AbstractMatrix{T}) where {T<:BlasFloat} = static_gelqf!(A, Vector{T}(undef, min(size(A)...)))

# `Q C`, `Q' C` (`side = 'L'`), `C Q` or `C Q'` of the `Q` of `gelqf!` (`trans` is `'N'`, or `'T'` and `'C'` for the adjoint), by its reflectors, one at a time
function static_ormlq!(side::AbstractChar, trans::AbstractChar, A::AbstractMatrix{T}, tau::AbstractVector{T}, C::AbstractVecOrMat{T}) where {T<:BlasFloat}
    chkside(side)
    chktrans(trans)
    chkstride1(A, tau, C)
    (trans == 'T' && T <: Complex) && throw(ArgumentError("trans = 'T' is not supported for a complex matrix: use 'C'"))
    m, n = ndims(C) == 2 ? size(C) : (size(C, 1), 1)
    nA = size(A, 2)
    side == 'L' && m != nA && throw(DimensionMismatch("for a left-sided multiplication, the first dimension of C, $m, must equal the second dimension of A, $nA"))
    side == 'R' && n != nA && throw(DimensionMismatch("for a right-sided multiplication, the second dimension of C, $n, must equal the second dimension of A, $nA"))
    k = length(tau)
    k <= size(A, 1) || throw(DimensionMismatch("tau has $k elements, but A has $(size(A, 1)) rows"))
    adj = trans != 'N'
    Qv = A'
    if side == 'L'
        for i in (adj ? (k:-1:1) : (1:k))
            LinearAlgebra.reflectorApply!(view(Qv, i:m, i), adj ? conj(tau[i]) : tau[i], view(C, i:m, :))
        end
    else
        for i in (adj ? (1:k) : (k:-1:1))
            LinearAlgebra.reflectorApply!(view(C, :, i:nA), view(Qv, i:nA, i), adj ? tau[i] : conj(tau[i]))
        end
    end
    return C
end

# the first `min(m, n)` rows of `Q`, in `A`
function static_orglq!(A::AbstractMatrix{T}, tau::AbstractVector{T}, k::Integer = length(tau)) where {T<:BlasFloat}
    n = size(A, 2)
    m = min(n, size(A, 1))
    k <= m || throw(DimensionMismatch("invalid number of reflectors: k = $k should be <= m = $m"))
    Q = Matrix{T}(I, m, n)
    static_ormlq!('R', 'N', A, view(tau, 1:Int(k)), Q)
    for j in 1:n, i in 1:m
        A[i, j] = Q[i, j]
    end
    return m < size(A, 1) ? A[1:m, :] : A
end

## The functions that have no replacement in Julia

# The functions of BLAS and LAPACK that are called with a library: in a program for a target that cannot load one (WebAssembly, another system or architecture than the host's: `libraries` is `:replace` there, unless it is
# given), the functions that have no replacement written in Julia are these, which say so (the table `:cross`, which is where `replace_on_target!` finds a function for any target that is not the host's, after `:replace`).
const LIBRARY_FUNCTIONS = let found = Pair{Module, Symbol}[]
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
              "(What has one: matrix and vector products, `lu`, `cholesky`, `qr`, `svd`, `eigen`, `schur`, `\\`, `inv`, `det`, eigenproblems, and triangular solves. Make the program with `libraries = :replace`: see `libraries` in the documentation of `compile_executable`.)"
    @eval $stub(args...; kwargs...) = error($message)
end

function __init__()
    for (f, g) in ((BLAS.dot, static_dot), (BLAS.dotc, static_dotc), (BLAS.dotu, static_dotu), (BLAS.nrm2, static_nrm2), (BLAS.asum, static_asum), (BLAS.axpy!, static_axpy!), (BLAS.scal!, static_scal!),
                   (BLAS.gemv!, static_gemv!), (BLAS.ger!, static_ger!), (BLAS.symv!, static_symv!), (BLAS.hemv!, static_hemv!),
                   (BLAS.gemm!, static_gemm!), (BLAS.symm!, static_symm!), (BLAS.hemm!, static_hemm!), (BLAS.syrk!, static_syrk!), (BLAS.herk!, static_herk!),
                   (BLAS.trsv!, static_trsv!), (BLAS.trsm!, static_trsm!), (BLAS.trmm!, static_trmm!),
                   (LAPACK.trtrs!, static_trtrs!), (LAPACK.geqp3!, static_geqp3!), (LAPACK.ormqr!, static_ormqr!), (LAPACK.laic1!, static_laic1!), (LAPACK.tzrzf!, static_tzrzf!), (LAPACK.ormrz!, static_ormrz!),
                   (LAPACK.geqrf!, static_geqrf!), (LAPACK.orgqr!, static_orgqr!), (LAPACK.geqrt!, static_geqrt!), (LAPACK.gemqrt!, static_gemqrt!), (LAPACK.gesvd!, static_gesvd!), (LAPACK.gesdd!, static_gesdd!),
                   (LAPACK.gebal!, static_gebal!), (LAPACK.gebak!, static_gebak!), (LAPACK.gehrd!, static_gehrd!), (LAPACK.orghr!, static_orghr!), (LAPACK.ormhr!, static_ormhr!), (LAPACK.hseqr!, static_hseqr!),
                   (LAPACK.gees!, static_gees!), (LAPACK.geev!, static_geev!), (LAPACK.geevx!, static_geevx!), (LAPACK.trevc!, static_trevc!), (LAPACK.trexc!, static_trexc!), (LAPACK.trsen!, static_trsen!), (LAPACK.trsyl!, static_trsyl!),
                   (LAPACK.sytrf!, static_sytrf!), (LAPACK.sytrs!, static_sytrs!), (LAPACK.sytri!, static_sytri!),
                   (LAPACK.gesv!, static_gesv!), (LAPACK.getri!, static_getri!), (LAPACK.getrf!, static_getrf!), (LAPACK.getrs!, static_getrs!), (LAPACK.potrf!, static_potrf!), (LAPACK.potrs!, static_potrs!),
                   (LAPACK.syevr!, static_syevr!), (LAPACK.syev!, static_syev!), (LAPACK.syevd!, static_syevd!), (LAPACK.sygvd!, static_sygvd!), (LAPACK.hetrd!, static_hetrd!), (LAPACK.ormtr!, static_ormtr!), (LAPACK.orgtr!, static_orgtr!),
                   (LAPACK.stev!, static_stev!), (LAPACK.stegr!, static_stegr!), (LAPACK.stebz!, static_stebz!), (LAPACK.stein!, static_stein!),
                   (BLAS.axpby!, static_axpby!), (BLAS.blascopy!, static_blascopy!), (BLAS.iamax, static_iamax), (BLAS.rot!, static_rot!), (BLAS.syr!, static_syr!), (BLAS.her!, static_her!), (BLAS.trmv!, static_trmv!),
                   (LAPACK.potri!, static_potri!), (LAPACK.pstrf!, static_pstrf!), (LAPACK.gecon!, static_gecon!), (LAPACK.gelqf!, static_gelqf!), (LAPACK.ormlq!, static_ormlq!), (LAPACK.orglq!, static_orglq!),
                   (LAPACK.lacpy!, static_lacpy!), (BLAS.set_num_threads, static_set_num_threads), (BLAS.get_num_threads, static_get_num_threads))
        StaticRuntime.replace_on_target!(:replace, f, g) # (`libraries = :replace`, which is the default for the targets that cannot load a library: in place of the one that backs BLAS)
    end
    # (the others, for such a target: an error that says so, in place of a call of a library that is not there)
    for (M, name) in LIBRARY_FUNCTIONS
        StaticRuntime.replace_on_target!(:cross, getfield(M, name), getfield(@__MODULE__, Symbol("no_library_", M, "_", name)))
    end
    # (and the same, for `libraries = :replace`, which says so when compiling a call of one that has no replacement above: `warn_unreplaced!`)
    replaced = StaticRuntime.REGISTRY.replacements[:replace]
    for (M, name) in LIBRARY_FUNCTIONS
        f = getfield(M, name)
        haskey(replaced, f) || StaticRuntime.replace_on_target!(:unreplaced, f, getfield(@__MODULE__, Symbol("no_library_", M, "_", name)))
    end
end

end
