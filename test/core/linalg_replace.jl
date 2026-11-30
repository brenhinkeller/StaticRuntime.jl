using LinearAlgebra
using LinearAlgebra: BLAS, LAPACK, BlasInt
using Random

# The functions of BLAS and LAPACK that are written in Julia (`ext/StaticRuntimeLinearAlgebraExt.jl`: what a program for WebAssembly, another system or architecture than the host's, and `libraries = :replace` call) against the
# library's, for the shapes, strides, options and types that they take. (These are called here as Julia: what a program does with them is tested with the programs.)

@testset "BLAS and LAPACK in Julia" begin
    LA = Base.get_extension(StaticRuntime, :StaticRuntimeLinearAlgebraExt)
    rng = Random.Xoshiro(0xb1a5)
    types = (Float64, Float32, ComplexF64, ComplexF32)
    near(a, b; tol = 1e3) = isapprox(a, b; rtol = tol * eps(real(eltype(b))), atol = tol * eps(real(eltype(b))) * max(1, maximum(abs, filter(isfinite, b); init = 0)), nans = true)
    sizes = (0, 1, 2, 3, 5, 8, 9, 17, 31, 64, 100)

    @testset "Level 1: $T" for T in types
        for n in (0, 1, 2, 7, 33, 1000), (incx, incy) in ((1, 1), (2, 1), (1, 3), (-1, 2))
            x, y = rand(rng, T, 1 + max(0, n - 1) * abs(incx)), rand(rng, T, 1 + max(0, n - 1) * abs(incy))
            if T <: Complex
                @test near([LA.static_dotc(n, x, incx, y, incy)], [BLAS.dotc(n, x, incx, y, incy)])
                @test near([LA.static_dotu(n, x, incx, y, incy)], [BLAS.dotu(n, x, incx, y, incy)])
            else
                @test near([LA.static_dot(n, x, incx, y, incy)], [BLAS.dot(n, x, incx, y, incy)])
            end
            @test isapprox(LA.static_nrm2(n, x, incx), BLAS.nrm2(n, x, incx); rtol = 100 * eps(real(T)))
            @test isapprox(LA.static_asum(n, x, incx), BLAS.asum(n, x, incx); rtol = 100 * eps(real(T)))
            y1, y2 = copy(y), copy(y)
            LA.static_axpy!(n, T(0.7), x, incx, y1, incy); BLAS.axpy!(n, T(0.7), x, incx, y2, incy)
            @test near(y1, y2)
            x1, x2 = copy(x), copy(x)
            LA.static_scal!(n, T(1.5), x1, incx); BLAS.scal!(n, T(1.5), x2, incx)
            @test near(x1, x2)
        end
        # the norm of what overflows or underflows if it is squared, and a scal by zero does not keep a NaN
        R = real(T)
        @test LA.static_nrm2(T[floatmax(R) / 2, floatmax(R) / 2]) ≈ floatmax(R) / 2 * sqrt(R(2)) rtol = 10 * eps(R)
        @test LA.static_nrm2(T[floatmin(R) * 4, floatmin(R) * 4]) ≈ floatmin(R) * 4 * sqrt(R(2)) rtol = 10 * eps(R)
        v = T[NaN, 1]; LA.static_scal!(T(0), v); @test all(iszero, v)
    end

    @testset "gemv: $T" for T in types
        for (m, n) in ((0, 3), (3, 0), (1, 1), (5, 7), (33, 18), (100, 64)), trans in ('N', 'T', 'C'), (alpha, beta) in ((one(T), zero(T)), (T(0.5), T(2)), (zero(T), T(3)))
            A = rand(rng, T, m, n)
            xlen, ylen = trans == 'N' ? (n, m) : (m, n)
            x, y = rand(rng, T, xlen), rand(rng, T, ylen)
            beta == 0 && fill!(y, T(NaN) * 0 + 7) # (not read)
            y1, y2 = copy(y), copy(y)
            LA.static_gemv!(trans, alpha, A, x, beta, y1); BLAS.gemv!(trans, alpha, A, x, beta, y2)
            @test near(y1, y2)
        end
        # strided: a row of a matrix, and a view of a matrix
        A = rand(rng, T, 20, 20); X = rand(rng, T, 20, 20); Y = rand(rng, T, 20, 20)
        y1, y2 = copy(Y), copy(Y)
        LA.static_gemv!('N', T(1.5), view(A, 2:11, 3:14), view(X, 4, 1:12), T(0.5), view(y1, 1:10, 5)); BLAS.gemv!('N', T(1.5), view(A, 2:11, 3:14), view(X, 4, 1:12), T(0.5), view(y2, 1:10, 5))
        @test near(y1, y2)
    end

    @testset "gemm: $T" for T in types
        for m in (0, 1, 3, 8, 17, 50), n in (1, 6, 7, 40), k in (0, 1, 5, 33, 270), ta in ('N', 'T', 'C'), tb in ('N', 'T', 'C')
            (m * n * k > 40_000) && continue
            A = rand(rng, T, ta == 'N' ? (m, k) : (k, m)); B = rand(rng, T, tb == 'N' ? (k, n) : (n, k))
            for (alpha, beta) in ((one(T), zero(T)), (T(0.5), T(2)))
                C = rand(rng, T, m, n)
                beta == 0 && fill!(C, T(7)) # (not read)
                C1, C2 = copy(C), copy(C)
                LA.static_gemm!(ta, tb, alpha, A, B, beta, C1); BLAS.gemm!(ta, tb, alpha, A, B, beta, C2)
                @test near(C1, C2; tol = 1e4)
            end
        end
        # a product that needs the blocks of the kernel to be more than one in each direction, and a view
        A, B = rand(rng, T, 130, 300), rand(rng, T, 300, 70)
        C1, C2 = zeros(T, 130, 70), zeros(T, 130, 70)
        LA.static_gemm!('N', 'N', one(T), A, B, zero(T), C1); BLAS.gemm!('N', 'N', one(T), A, B, zero(T), C2)
        @test near(C1, C2; tol = 1e4)
        P = rand(rng, T, 40, 40); Q = rand(rng, T, 40, 40); S1 = rand(rng, T, 40, 40); S2 = copy(S1)
        LA.static_gemm!('N', 'C', T(2), view(P, 3:20, 5:30), view(Q, 1:12, 7:32), T(1), view(S1, 2:19, 4:15)); BLAS.gemm!('N', 'C', T(2), view(P, 3:20, 5:30), view(Q, 1:12, 7:32), T(1), view(S2, 2:19, 4:15))
        @test near(S1, S2; tol = 1e4)
    end

    @testset "rank-k updates, symmetric and triangular products: $T" for T in types
        for n in (1, 5, 40, 130), k in (1, 7, 60), uplo in ('U', 'L'), trans in ('N', 'T')
            A = rand(rng, T, trans == 'N' ? (n, k) : (k, n)); C = rand(rng, T, n, n)
            C1, C2 = copy(C), copy(C)
            LA.static_syrk!(uplo, trans, T(0.5), A, T(2), C1); BLAS.syrk!(uplo, trans, T(0.5), A, T(2), C2)
            @test near(C1, C2; tol = 1e4)
            if T <: Complex
                R = real(T)
                C1, C2 = copy(C), copy(C)
                tc = trans == 'N' ? 'N' : 'C'
                A = rand(rng, T, tc == 'N' ? (n, k) : (k, n))
                LA.static_herk!(uplo, tc, R(0.5), A, R(2), C1); BLAS.herk!(uplo, tc, R(0.5), A, R(2), C2)
                @test near(C1, C2; tol = 1e4)
            end
        end
        for side in ('L', 'R'), uplo in ('U', 'L')
            A = rand(rng, T, 12, 12); B = rand(rng, T, 12, 12); C = rand(rng, T, 12, 12)
            C1, C2 = copy(C), copy(C)
            LA.static_symm!(side, uplo, T(0.5), A, B, T(2), C1); BLAS.symm!(side, uplo, T(0.5), A, B, T(2), C2)
            @test near(C1, C2; tol = 1e4)
            if T <: Complex
                C1, C2 = copy(C), copy(C)
                LA.static_hemm!(side, uplo, T(0.5), A, B, T(2), C1); BLAS.hemm!(side, uplo, T(0.5), A, B, T(2), C2)
                @test near(C1, C2; tol = 1e4)
            end
            for transa in ('N', 'T', 'C'), diag in ('N', 'U')
                B1, B2 = copy(B), copy(B)
                LA.static_trmm!(side, uplo, transa, diag, T(0.5), A, B1); BLAS.trmm!(side, uplo, transa, diag, T(0.5), A, B2)
                @test near(B1, B2; tol = 1e4)
            end
        end
        x, y = rand(rng, T, 12), rand(rng, T, 12); A = rand(rng, T, 12, 12)
        y1, y2 = copy(y), copy(y)
        LA.static_symv!('U', T(0.5), A, x, T(2), y1); BLAS.symv!('U', T(0.5), A, x, T(2), y2)
        @test near(y1, y2)
        if !(T <: Complex) # (`ger!` of BLAS is for real numbers: `geru!` and `gerc!` are the complex ones)
            A1, A2 = copy(A), copy(A)
            LA.static_ger!(T(0.5), x, y, A1); BLAS.ger!(T(0.5), x, y, A2)
            @test near(A1, A2)
        end
    end

    @testset "Triangular solves: $T" for T in types
        for n in (1, 5, 63, 64, 65, 130), nrhs in (1, 9, 70), side in ('L', 'R'), uplo in ('U', 'L'), transa in ('N', 'T', 'C'), diag in ('N', 'U')
            n * nrhs * n > 600_000 && continue
            A = rand(rng, T, n, n) + n * I # (well conditioned)
            B = side == 'L' ? rand(rng, T, n, nrhs) : rand(rng, T, nrhs, n)
            B1, B2 = copy(B), copy(B)
            LA.static_trsm!(side, uplo, transa, diag, T(0.5), A, B1); BLAS.trsm!(side, uplo, transa, diag, T(0.5), A, B2)
            @test near(B1, B2; tol = 1e4)
        end
        for n in (1, 7, 100), uplo in ('U', 'L'), trans in ('N', 'T', 'C'), diag in ('N', 'U')
            A = rand(rng, T, n, n) + n * I; x = rand(rng, T, n)
            x1, x2 = copy(x), copy(x)
            LA.static_trsv!(uplo, trans, diag, A, x1); BLAS.trsv!(uplo, trans, diag, A, x2)
            @test near(x1, x2; tol = 1e4)
        end
        # a strided right-hand side
        A = rand(rng, T, 9, 9) + 9I; Bs = rand(rng, T, 18); b1, b2 = copy(Bs), copy(Bs)
        LA.static_trsv!('U', 'N', 'N', A, view(b1, 1:2:18)); BLAS.trsv!('U', 'N', 'N', A, view(b2, 1:2:18))
        @test near(b1, b2; tol = 1e4)
    end

    @testset "LU and Cholesky: $T" for T in types
        for (m, n) in ((1, 1), (2, 2), (5, 3), (3, 5), (9, 9), (40, 40), (64, 100), (100, 64), (130, 130), (257, 257))
            A = rand(rng, T, m, n)
            F1, F2 = copy(A), copy(A)
            _, ip1, i1 = LA.static_getrf!(F1); _, ip2, i2 = LAPACK.getrf!(F2)
            @test i1 == i2 && ip1 == ip2 && near(F1, F2; tol = 1e5)
        end
        # singular
        S = rand(rng, T, 6, 6); S[:, 3] .= 0
        _, _, info = LA.static_getrf!(copy(S)); @test info == LAPACK.getrf!(copy(S))[3] == 3
        # solving, with the factors
        for n in (1, 4, 50, 150), nrhs in (1, 3), trans in ('N', 'T', 'C')
            A = rand(rng, T, n, n) + n * I; B = rand(rng, T, n, nrhs)
            F, ipiv, _ = LA.static_getrf!(copy(A))
            X1 = copy(B); LA.static_getrs!(trans, F, ipiv, X1)
            @test near(X1, trans == 'N' ? A \ B : trans == 'T' ? transpose(A) \ B : A' \ B; tol = 1e5)
        end
        for n in (1, 3, 40, 150)
            A = rand(rng, T, n, n) + n * I; F, ipiv, _ = LA.static_getrf!(copy(A)); Ainv = copy(F)
            LA.static_getri!(Ainv, ipiv)
            @test near(Ainv * A, Matrix{T}(I, n, n); tol = 1e5)
        end
        for n in (1, 2, 5, 24, 25, 60, 150), uplo in ('U', 'L')
            B = rand(rng, T, n, n); A = B * B' + n * I
            C1, C2 = copy(A), copy(A)
            _, i1 = LA.static_potrf!(uplo, C1); _, i2 = LAPACK.potrf!(uplo, C2)
            tri(M) = uplo == 'U' ? triu(M) : tril(M)
            @test i1 == i2 == 0 && near(tri(C1), tri(C2); tol = 1e5)
            rhs = rand(rng, T, n, 2); X = copy(rhs); LA.static_potrs!(uplo, C1, X)
            @test near(A * X, rhs; tol = 1e5)
        end
        # not positive definite
        N = Matrix{T}(I, 40, 40); N[30, 30] = -1
        @test LA.static_potrf!('L', copy(N))[2] == LAPACK.potrf!('L', copy(N))[2] == 30
    end
end
