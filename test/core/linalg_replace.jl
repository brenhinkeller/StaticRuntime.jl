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
            LA.static_axpy!(n, T(0.7), x, incx, y1, incy)
            BLAS.axpy!(n, T(0.7), x, incx, y2, incy)
            @test near(y1, y2)
            x1, x2 = copy(x), copy(x)
            LA.static_scal!(n, T(1.5), x1, incx)
            BLAS.scal!(n, T(1.5), x2, incx)
            @test near(x1, x2)
        end
        # the norm of what overflows or underflows if it is squared, and a scal by zero does not keep a NaN
        R = real(T)
        @test LA.static_nrm2(T[floatmax(R) / 2, floatmax(R) / 2]) ≈ floatmax(R) / 2 * sqrt(R(2)) rtol = 10 * eps(R)
        @test LA.static_nrm2(T[floatmin(R) * 4, floatmin(R) * 4]) ≈ floatmin(R) * 4 * sqrt(R(2)) rtol = 10 * eps(R)
        v = T[NaN, 1]
        LA.static_scal!(T(0), v)
        @test all(iszero, v)
    end

    @testset "gemv: $T" for T in types
        for (m, n) in ((0, 3), (3, 0), (1, 1), (5, 7), (33, 18), (100, 64)), trans in ('N', 'T', 'C'), (alpha, beta) in ((one(T), zero(T)), (T(0.5), T(2)), (zero(T), T(3)))
            A = rand(rng, T, m, n)
            xlen, ylen = trans == 'N' ? (n, m) : (m, n)
            x, y = rand(rng, T, xlen), rand(rng, T, ylen)
            beta == 0 && fill!(y, T(NaN) * 0 + 7) # (not read)
            y1, y2 = copy(y), copy(y)
            LA.static_gemv!(trans, alpha, A, x, beta, y1)
            BLAS.gemv!(trans, alpha, A, x, beta, y2)
            @test near(y1, y2)
        end
        # strided: a row of a matrix, and a view of a matrix
        A = rand(rng, T, 20, 20); X = rand(rng, T, 20, 20); Y = rand(rng, T, 20, 20)
        y1, y2 = copy(Y), copy(Y)
        LA.static_gemv!('N', T(1.5), view(A, 2:11, 3:14), view(X, 4, 1:12), T(0.5), view(y1, 1:10, 5))
        BLAS.gemv!('N', T(1.5), view(A, 2:11, 3:14), view(X, 4, 1:12), T(0.5), view(y2, 1:10, 5))
        @test near(y1, y2)
    end

    @testset "gemm: $T" for T in types
        for m in (0, 1, 3, 8, 17, 50), n in (1, 6, 7, 40), k in (0, 1, 5, 33, 270), ta in ('N', 'T', 'C'), tb in ('N', 'T', 'C')
            (m * n * k > 40_000) && continue
            A = rand(rng, T, ta == 'N' ? (m, k) : (k, m))
            B = rand(rng, T, tb == 'N' ? (k, n) : (n, k))
            for (alpha, beta) in ((one(T), zero(T)), (T(0.5), T(2)))
                C = rand(rng, T, m, n)
                beta == 0 && fill!(C, T(7)) # (not read)
                C1, C2 = copy(C), copy(C)
                LA.static_gemm!(ta, tb, alpha, A, B, beta, C1)
                BLAS.gemm!(ta, tb, alpha, A, B, beta, C2)
                @test near(C1, C2; tol = 1e4)
            end
        end
        # a product that needs the blocks of the kernel to be more than one in each direction, and a view
        A, B = rand(rng, T, 130, 300), rand(rng, T, 300, 70)
        C1, C2 = zeros(T, 130, 70), zeros(T, 130, 70)
        LA.static_gemm!('N', 'N', one(T), A, B, zero(T), C1)
        BLAS.gemm!('N', 'N', one(T), A, B, zero(T), C2)
        @test near(C1, C2; tol = 1e4)
        P = rand(rng, T, 40, 40)
        Q = rand(rng, T, 40, 40)
        S1 = rand(rng, T, 40, 40)
        S2 = copy(S1)
        LA.static_gemm!('N', 'C', T(2), view(P, 3:20, 5:30), view(Q, 1:12, 7:32), T(1), view(S1, 2:19, 4:15))
        BLAS.gemm!('N', 'C', T(2), view(P, 3:20, 5:30), view(Q, 1:12, 7:32), T(1), view(S2, 2:19, 4:15))
        @test near(S1, S2; tol = 1e4)
    end

    @testset "rank-k updates, symmetric and triangular products: $T" for T in types
        for n in (1, 5, 40, 130), k in (1, 7, 60), uplo in ('U', 'L'), trans in ('N', 'T')
            A = rand(rng, T, trans == 'N' ? (n, k) : (k, n))
            C = rand(rng, T, n, n)
            C1, C2 = copy(C), copy(C)
            LA.static_syrk!(uplo, trans, T(0.5), A, T(2), C1)
            BLAS.syrk!(uplo, trans, T(0.5), A, T(2), C2)
            @test near(C1, C2; tol = 1e4)
            if T <: Complex
                R = real(T)
                C1, C2 = copy(C), copy(C)
                tc = trans == 'N' ? 'N' : 'C'
                A = rand(rng, T, tc == 'N' ? (n, k) : (k, n))
                LA.static_herk!(uplo, tc, R(0.5), A, R(2), C1)
                BLAS.herk!(uplo, tc, R(0.5), A, R(2), C2)
                @test near(C1, C2; tol = 1e4)
            end
        end
        for side in ('L', 'R'), uplo in ('U', 'L')
            A = rand(rng, T, 12, 12); B = rand(rng, T, 12, 12); C = rand(rng, T, 12, 12)
            C1, C2 = copy(C), copy(C)
            LA.static_symm!(side, uplo, T(0.5), A, B, T(2), C1)
            BLAS.symm!(side, uplo, T(0.5), A, B, T(2), C2)
            @test near(C1, C2; tol = 1e4)
            if T <: Complex
                C1, C2 = copy(C), copy(C)
                LA.static_hemm!(side, uplo, T(0.5), A, B, T(2), C1)
                BLAS.hemm!(side, uplo, T(0.5), A, B, T(2), C2)
                @test near(C1, C2; tol = 1e4)
            end
            for transa in ('N', 'T', 'C'), diag in ('N', 'U')
                B1, B2 = copy(B), copy(B)
                LA.static_trmm!(side, uplo, transa, diag, T(0.5), A, B1)
                BLAS.trmm!(side, uplo, transa, diag, T(0.5), A, B2)
                @test near(B1, B2; tol = 1e4)
            end
        end
        x, y = rand(rng, T, 12), rand(rng, T, 12)
        A = rand(rng, T, 12, 12)
        y1, y2 = copy(y), copy(y)
        LA.static_symv!('U', T(0.5), A, x, T(2), y1)
        BLAS.symv!('U', T(0.5), A, x, T(2), y2)
        @test near(y1, y2)
        if !(T <: Complex) # (`ger!` of BLAS is for real numbers: `geru!` and `gerc!` are the complex ones)
            A1, A2 = copy(A), copy(A)
            LA.static_ger!(T(0.5), x, y, A1)
            BLAS.ger!(T(0.5), x, y, A2)
            @test near(A1, A2)
        end
    end

    @testset "Triangular solves: $T" for T in types
        for n in (1, 5, 63, 64, 65, 130), nrhs in (1, 9, 70), side in ('L', 'R'), uplo in ('U', 'L'), transa in ('N', 'T', 'C'), diag in ('N', 'U')
            n * nrhs * n > 600_000 && continue
            A = rand(rng, T, n, n) + n * I # (well conditioned)
            B = side == 'L' ? rand(rng, T, n, nrhs) : rand(rng, T, nrhs, n)
            B1, B2 = copy(B), copy(B)
            LA.static_trsm!(side, uplo, transa, diag, T(0.5), A, B1)
            BLAS.trsm!(side, uplo, transa, diag, T(0.5), A, B2)
            @test near(B1, B2; tol = 1e4)
        end
        for n in (1, 7, 100), uplo in ('U', 'L'), trans in ('N', 'T', 'C'), diag in ('N', 'U')
            A = rand(rng, T, n, n) + n * I
            x = rand(rng, T, n)
            x1, x2 = copy(x), copy(x)
            LA.static_trsv!(uplo, trans, diag, A, x1)
            BLAS.trsv!(uplo, trans, diag, A, x2)
            @test near(x1, x2; tol = 1e4)
        end
        # a strided right-hand side
        A = rand(rng, T, 9, 9) + 9I
        Bs = rand(rng, T, 18)
        b1, b2 = copy(Bs), copy(Bs)
        LA.static_trsv!('U', 'N', 'N', A, view(b1, 1:2:18))
        BLAS.trsv!('U', 'N', 'N', A, view(b2, 1:2:18))
        @test near(b1, b2; tol = 1e4)
    end

    @testset "LU and Cholesky: $T" for T in types
        for (m, n) in ((1, 1), (2, 2), (5, 3), (3, 5), (9, 9), (40, 40), (64, 100), (100, 64), (130, 130), (257, 257))
            A = rand(rng, T, m, n)
            F1, F2 = copy(A), copy(A)
            _, ip1, i1 = LA.static_getrf!(F1)
            _, ip2, i2 = LAPACK.getrf!(F2)
            @test i1 == i2 && ip1 == ip2 && near(F1, F2; tol = 1e5)
        end
        # singular
        S = rand(rng, T, 6, 6)
        S[:, 3] .= 0
        _, _, info = LA.static_getrf!(copy(S))
        @test info == LAPACK.getrf!(copy(S))[3] == 3
        # solving, with the factors
        for n in (1, 4, 50, 150), nrhs in (1, 3), trans in ('N', 'T', 'C')
            A = rand(rng, T, n, n) + n * I
            B = rand(rng, T, n, nrhs)
            F, ipiv, _ = LA.static_getrf!(copy(A))
            X1 = copy(B)
            LA.static_getrs!(trans, F, ipiv, X1)
            @test near(X1, trans == 'N' ? A \ B : trans == 'T' ? transpose(A) \ B : A' \ B; tol = 1e5)
        end
        for n in (1, 3, 40, 150)
            A = rand(rng, T, n, n) + n * I
            F, ipiv, _ = LA.static_getrf!(copy(A))
            Ainv = copy(F)
            LA.static_getri!(Ainv, ipiv)
            @test near(Ainv * A, Matrix{T}(I, n, n); tol = 1e5)
        end
        for n in (1, 2, 5, 24, 25, 60, 150), uplo in ('U', 'L')
            B = rand(rng, T, n, n)
            A = B * B' + n * I
            C1, C2 = copy(A), copy(A)
            _, i1 = LA.static_potrf!(uplo, C1)
            _, i2 = LAPACK.potrf!(uplo, C2)
            tri(M) = uplo == 'U' ? triu(M) : tril(M)
            @test i1 == i2 == 0 && near(tri(C1), tri(C2); tol = 1e5)
            rhs = rand(rng, T, n, 2)
            X = copy(rhs)
            LA.static_potrs!(uplo, C1, X)
            @test near(A * X, rhs; tol = 1e5)
        end
        # not positive definite
        N = Matrix{T}(I, 40, 40)
        N[30, 30] = -1
        @test LA.static_potrf!('L', copy(N))[2] == LAPACK.potrf!('L', copy(N))[2] == 30
    end

    @testset "Bunch-Kaufman: $T" for T in types
        symmetric(X) = X + transpose(X) # (symmetric, not Hermitian, for a complex type)
        tri(M, uplo) = uplo == 'U' ? triu(M) : tril(M)
        # indefinite matrices (most of them need blocks of 2 by 2), and ones with a zero diagonal, which need them all
        zerodiag(n) = (X = symmetric(rand(rng, T, n, n)); X[diagind(X)] .= 0; X)
        for n in (0, 1, 2, 3, 4, 5, 8, 17, 40, 100), uplo in ('U', 'L'), make in (n -> symmetric(rand(rng, T, n, n)), zerodiag, n -> symmetric(rand(rng, T, n, n)) + 3I)
            A = make(n)
            F1, F2 = copy(A), copy(A)
            _, ip1, i1 = LA.static_sytrf!(uplo, F1)
            _, ip2, i2 = LAPACK.sytrf!(uplo, F2)
            @test i1 == i2 && ip1 == ip2 && near(tri(F1, uplo), tri(F2, uplo); tol = 1e5)
            (n == 0 || i1 != 0) && continue # (a matrix that is singular, such as the 1 by 1 matrix of a zero diagonal, is solved with below)
            # solving with the factors, and the inverse
            B = rand(rng, T, n, 2)
            X1, X2 = copy(B), copy(B)
            LA.static_sytrs!(uplo, F1, ip1, X1)
            LAPACK.sytrs!(uplo, F2, ip2, X2)
            @test near(X1, X2; tol = 1e5) && near(A * X1, B; tol = 1e6)
            v1, v2 = copy(B[:, 1]), copy(B[:, 1])
            LA.static_sytrs!(uplo, F1, ip1, v1)
            LAPACK.sytrs!(uplo, F2, ip2, v2)
            @test near(v1, v2; tol = 1e5)
            I1, I2 = copy(F1), copy(F2)
            LA.static_sytri!(uplo, I1, ip1)
            LAPACK.sytri!(uplo, I2, ip2)
            @test near(tri(I1, uplo), tri(I2, uplo); tol = 1e6)
        end
        # the triangle that is not stored is not changed
        A = symmetric(rand(rng, T, 6, 6))
        F = copy(A)
        LA.static_sytrf!('U', F)
        @test tril(F, -1) == tril(A, -1)
        F = copy(A)
        LA.static_sytrf!('L', F)
        @test triu(F, 1) == triu(A, 1)
        # singular: a column of zeros, as `info` says (and a zero block of `D` is not inverted)
        S = symmetric(rand(rng, T, 6, 6))
        S[:, 3] .= 0
        S[3, :] .= 0
        for uplo in ('U', 'L')
            _, ip1, i1 = LA.static_sytrf!(uplo, copy(S))
            _, _, i2 = LAPACK.sytrf!(uplo, copy(S))
            @test i1 == i2 > 0
            @test_throws LAPACKException LA.static_sytri!(uplo, LA.static_sytrf!(uplo, copy(S))[1], ip1)
        end
        # what `\`, `inv` and `bunchkaufman` of a symmetric matrix that is not positive definite give
        A = symmetric(rand(rng, T, 12, 12))
        b = rand(rng, T, 12)
        @test near(Symmetric(A) \ b, A \ b; tol = 1e6)
        @test near(inv(Symmetric(A)), inv(A); tol = 1e6)
    end

    @testset "Symmetric eigenproblems: $T" for T in types
        R = real(T)
        for n in (0, 1, 2, 3, 5, 12, 40), uplo in ('U', 'L')
            tol = 200 * eps(R) * max(n, 1)
            X = rand(rng, T, n, n)
            A = X + X'
            H = Hermitian(A, uplo == 'U' ? :U : :L)
            ref = eigvals(H)
            scale = max(1, norm(A))
            w, V = LA.static_syevr!('V', 'A', uplo, copy(A), 0.0, 0.0, 0, 0, -1.0)
            @test isapprox(w, ref; atol = tol * scale)
            @test norm(Matrix(H) * V - V * Diagonal(w)) <= tol * scale
            @test norm(V' * V - I) <= tol
            if n >= 3
                w2, V2 = LA.static_syevr!('V', 'I', uplo, copy(A), 0.0, 0.0, 2, n - 1, -1.0)
                @test isapprox(w2, ref[2:n-1]; atol = tol * scale) && size(V2) == (n, n - 2)
                w3, _ = LA.static_syevr!('N', 'V', uplo, copy(A), R((ref[1] + ref[2]) / 2), R((ref[n - 1] + ref[n]) / 2), 0, 0, -1.0)
                @test length(w3) == n - 2
            end
            F = copy(A)
            _, tau, d, e = LA.static_hetrd!(uplo, F)
            _, _, d2, e2 = LAPACK.hetrd!(uplo, copy(A))
            @test isapprox(d, d2; atol = tol * scale) && isapprox(abs.(e), abs.(e2); atol = tol * scale)
            Q = copy(F)
            LA.static_orgtr!(uplo, Q, tau)
            @test norm(Q' * A * Q - Matrix(SymTridiagonal(d, e))) <= tol * scale
            C = rand(rng, T, n, 3)
            C0 = copy(C)
            LA.static_ormtr!('L', uplo, 'N', F, tau, C)
            @test norm(C - Q * C0) <= tol * max(1, norm(C0))
            B = let Bx = rand(rng, T, n, n)
                Bx' * Bx + n * I
            end
            for itype in 1:3
                w, Vg, _ = LA.static_sygvd!(itype, 'V', uplo, copy(A), copy(B))
                wr, = LAPACK.sygvd!(itype, 'N', uplo, copy(A), copy(B))
                @test isapprox(w, wr; atol = 1e4 * eps(R) * max(1, maximum(abs, wr; init = zero(R))))
            end
        end
    end

    @testset "Symmetric tridiagonal eigenproblems: $R" for R in (Float64, Float32)
        for n in (1, 2, 3, 10, 40)
            dv, ev = rand(rng, R, n), rand(rng, R, n - 1)
            Tm = SymTridiagonal(dv, ev)
            ref = eigvals(Tm)
            w, Z = LA.static_stev!('V', copy(dv), copy(ev))
            @test isapprox(w, ref; atol = 100 * eps(R) * n) && norm(Matrix(Tm) * Z - Z * Diagonal(w)) <= 100 * eps(R) * n
            w, _ = LA.static_stegr!('V', 'A', copy(dv), copy(ev), 0.0, 0.0, 1, n)
            @test isapprox(w, ref; atol = 100 * eps(R) * n)
            if n >= 3
                ev[2] = 0 # (two blocks)
                vals, ib, isp = LA.static_stebz!('A', 'B', R(0), R(0), 1, n, -1.0, dv, ev)
                rv, rib, risp = LAPACK.stebz!('A', 'B', R(0), R(0), 1, n, -1.0, dv, ev)
                @test isapprox(vals, rv; atol = 100 * eps(R) * n) && ib == rib && isp == risp
                Z = LA.static_stein!(dv, ev, vals, ib, isp)
                @test norm(Matrix(SymTridiagonal(dv, ev)) * Z - Z * Diagonal(vals)) <= 1000 * eps(R) * n
            end
        end
    end

    @testset "Other BLAS and LAPACK: $T" for T in types
        R = real(T)
        tol = 100 * eps(R)
        for n in (0, 1, 5, 17), (incx, incy) in ((1, 1), (2, 3), (-1, 2))
            x, y = rand(rng, T, 1 + max(0, n - 1) * abs(incx)), rand(rng, T, 1 + max(0, n - 1) * abs(incy))
            a, b = rand(rng, T), (n == 5 ? zero(T) : rand(rng, T))
            @test isapprox(LA.static_axpby!(n, a, x, incx, b, copy(y), incy), BLAS.axpby!(n, a, x, incx, b, copy(y), incy); rtol = tol)
            @test LA.static_blascopy!(n, x, incx, copy(y), incy) == BLAS.blascopy!(n, x, incx, copy(y), incy)
            @test LA.static_iamax(n, x, abs(incx)) == BLAS.iamax(n, x, abs(incx))
            c, s = rand(rng, R), rand(rng, R)
            rx, ry = LA.static_rot!(n, copy(x), incx, copy(y), incy, c, s)
            bx, by = BLAS.rot!(n, copy(x), incx, copy(y), incy, c, s)
            @test isapprox(rx, bx; rtol = tol) && isapprox(ry, by; rtol = tol)
        end
        @test LA.static_axpby!(T(2), T[1, 2, 3], T(3), T[1, 1, 1]) == T[5, 7, 9]
        for n in (0, 1, 4, 9), uplo in ('U', 'L')
            x, A = rand(rng, T, n), rand(rng, T, n, n)
            @test isapprox(LA.static_syr!(uplo, T(0.5), x, copy(A)), BLAS.syr!(uplo, T(0.5), x, copy(A)); rtol = tol)
            T <: Complex && @test isapprox(LA.static_her!(uplo, R(0.5), x, copy(A)), BLAS.her!(uplo, R(0.5), x, copy(A)); rtol = tol)
            for trans in ('N', 'T', 'C'), diag in ('N', 'U')
                trans == 'C' && !(T <: Complex) && continue
                bb = rand(rng, T, n)
                @test isapprox(LA.static_trmv!(uplo, trans, diag, A, copy(bb)), BLAS.trmv!(uplo, trans, diag, A, copy(bb)); rtol = tol * n)
            end
            for u in ('U', 'L', 'A')
                @test LA.static_lacpy!(zeros(T, n, n), A, u) == LAPACK.lacpy!(zeros(T, n, n), A, u)
            end
        end
        @test LA.static_get_num_threads() == 1 && LA.static_set_num_threads(4) === nothing
    end

    # (shapes that are taller and wider, and than a block; entries that are all zero, of less than full rank, and so large or small that their squares are not numbers)
    kinds = (:random, :zero, :lowrank, :huge, :tiny)
    function matrix_of(::Type{T}, m, n, kind) where {T}
        R = real(T)
        kind == :zero && return zeros(T, m, n)
        kind == :lowrank && (r = min(2, m, n); return rand(rng, T, m, r) * rand(rng, T, r, n))
        A = rand(rng, T, m, n) .- T(0.5)
        return kind == :huge ? A .* (floatmax(R) / 10_000) : kind == :tiny ? A .* (floatmin(R) * 10_000) : A
    end
    shapes = ((1, 1), (1, 4), (4, 1), (5, 5), (7, 4), (4, 7), (40, 40), (100, 37), (37, 100))
    largest(X) = maximum(abs, X; init = zero(real(eltype(X))))

    @testset "QR: $T" for T in types
        for (m, n) in shapes, kind in kinds
            A = matrix_of(T, m, n, kind)
            k = min(m, n)
            tol = 50 * max(m, n) * eps(real(T))
            scale = max(largest(A), floatmin(real(T)))
            F, Tm = LA.static_geqrt!(copy(A), min(k, 36))
            R = triu(F)[1:k, :]
            Q = LA.static_gemqrt!('L', 'N', F, Tm, Matrix{T}(I, m, m))
            @test largest(Q'Q - I) < tol && largest((Q[:, 1:k] * R - A) ./ scale) < tol
            C, D = rand(rng, T, m, 3), rand(rng, T, 3, m)
            for trans in ('N', T <: Complex ? 'C' : 'T')
                op = trans == 'N' ? Q : Matrix(Q')
                @test largest(LA.static_gemqrt!('L', trans, F, Tm, copy(C)) - op * C) < 3tol
                @test largest(LA.static_gemqrt!('R', trans, F, Tm, copy(D)) - D * op) < 3tol
            end
            G, tau = LA.static_geqrf!(copy(A))
            Qk = LA.static_orgqr!(G[:, 1:k], tau)
            @test largest(Qk'Qk - I) < tol && largest((Qk * R - A) ./ scale) < tol
            if kind == :random # (the factors that LAPACK gives)
                H, sigma = LAPACK.geqrf!(copy(A))
                @test largest((G - H) ./ scale) < 100tol && largest(tau - sigma) < 100tol
            end
        end
    end

    @testset "SVD: $T" for T in types
        for (m, n) in shapes, kind in kinds
            A = matrix_of(T, m, n, kind)
            k = min(m, n)
            tol = 50 * max(m, n) * eps(real(T))
            scale = max(largest(A), floatmin(real(T)))
            values = LAPACK.gesdd!('N', copy(A))[2]
            for (U, S, Vt) in (LA.static_gesdd!('S', copy(A)), LA.static_gesdd!('A', copy(A)), LA.static_gesvd!('A', 'A', copy(A)), LA.static_gesvd!('S', 'S', copy(A)))
                @test issorted(S; rev = true) && largest((S - values) ./ scale) < tol
                @test largest((U[:, 1:k] * Diagonal(S) * Vt[1:k, :] - A) ./ scale) < tol
                @test largest(U'U - I) < tol && largest(Vt * Vt' - I) < tol
            end
            @test largest((LA.static_gesdd!('N', copy(A))[2] - values) ./ scale) < tol
            U, S, Vt = LA.static_gesdd!('O', copy(A))
            @test largest((U[:, 1:k] * Diagonal(S) * Vt[1:k, :] - A) ./ scale) < tol
        end
        @test_throws ArgumentError LA.static_gesdd!('N', T[1 NaN; 0 1])
    end

    # (random matrices, and ones that the iteration has a harder time with: repeated eigenvalues, defective ones, ones all of the same modulus, and entries whose squares are not numbers)
    function square_of(::Type{T}, n, kind) where {T}
        R = real(T)
        kind == :random && return rand(rng, T, n, n) .- T(0.5)
        kind == :zero && return zeros(T, n, n)
        kind == :identity && return Matrix{T}(I, n, n)
        kind == :jordan && return T[i == j ? 2 : j == i + 1 ? 1 : 0 for i in 1:n, j in 1:n]
        kind == :cycle && return T[mod1(j + 1, n) == i for i in 1:n, j in 1:n]
        kind == :repeated && (Q = Matrix(qr(rand(rng, T, n, n)).Q); return Q * Diagonal(T[iseven(i) ? 1 : 2 for i in 1:n]) * Q')
        kind == :rotations && return T[(isodd(i) && j == i + 1) ? -i : (isodd(j) && i == j + 1) ? j : 0 for i in 1:n, j in 1:n]
        kind == :huge && return rand(rng, T, n, n) .* (floatmax(R) / 1000)
        return rand(rng, T, n, n) .* (floatmin(R) * 1000)
    end
    square_kinds = (:random, :zero, :identity, :jordan, :cycle, :repeated, :rotations, :huge, :tiny)
    # the eigenvectors as complex ones, from how the library stores the pairs of a real matrix
    function unpack(w, V)
        eltype(V) <: Complex && return V
        C = complex(float.(V))
        for j in findall(x -> imag(x) > 0, w)
            C[:, j] = complex.(V[:, j], V[:, j + 1])
            C[:, j + 1] = conj.(C[:, j])
        end
        return C
    end
    ordered(v) = sort(v; by = x -> (real(x), imag(x)))

    @testset "Schur form and eigenvectors: $T" for T in types
        R = real(T)
        t = T <: Complex ? 'C' : 'T'
        for n in (0, 1, 2, 3, 5, 8, 30), kind in square_kinds
            A = square_of(T, n, kind)
            tol = 100 * max(n, 1) * eps(R)
            scale = max(largest(A), floatmin(R))
            H, tau = LA.static_gehrd!(copy(A))
            Q = LA.static_orghr!(1, n, copy(H), tau)
            @test largest(Q'Q - I) < tol && largest((Q * triu(H, -1) * Q' - A) ./ scale) < tol
            if n > 0
                C = rand(rng, T, n, 3)
                @test largest(LA.static_ormhr!('L', 'N', 1, n, H, tau, copy(C)) - Q * C) < tol
                @test largest(LA.static_ormhr!('R', t, 1, n, H, tau, Matrix(C')) - C' * Q') < tol
            end
            S, Z, w = LA.static_gees!('V', copy(A))
            @test largest(Z'Z - I) < tol && largest((Z * S * Z' - A) ./ scale) < tol && all(iszero, tril(S, T <: Complex ? -1 : -2))
            for balance in ('N', 'B')
                out = LA.static_geevx!(balance, 'V', 'V', 'N', copy(A))
                values = T <: Complex ? out[2] : complex.(out[2], out[3])
                VL = unpack(values, T <: Complex ? out[3] : out[4])
                VR = unpack(values, T <: Complex ? out[4] : out[5])
                B, lambda = complex(A) ./ scale, values ./ scale
                @test largest(B * VR - VR * Diagonal(lambda)) < 10tol && largest(VL' * B - Diagonal(lambda) * VL') < 10tol
                @test all(j -> abs(norm(view(VR, :, j)) - 1) < tol, 1:n)
            end
            if n > 0
                select = BlasInt[rand(rng, Bool) for _ in 1:n]
                S2, Z2, w2 = LA.static_trsen!('N', 'V', select, copy(S), copy(Z))
                @test largest(Z2'Z2 - I) < 10tol && largest((Z2 * S2 * Z2' - A) ./ scale) < 100tol && all(iszero, tril(S2, T <: Complex ? -1 : -2))
                if kind == :random
                    picked = [w[i] for i in 1:n if select[i] != 0 || (T <: Real && imag(w[i]) != 0 && select[imag(w[i]) > 0 ? i + 1 : i - 1] != 0)]
                    @test largest(ordered(w2[1:length(picked)]) - ordered(picked)) < 1000tol
                    @test largest(ordered(w) - ordered(LAPACK.gees!('V', copy(A))[3])) < 1000tol
                end
            end
        end
        # the same eigenvalues and eigenvectors as the library's. A vector of unit length is defined up to a factor of modulus 1 (a sign, for a real one), which the libraries of different systems don't choose alike
        A = rand(rng, T, 12, 12)
        function sorted_eigen(o)
            found = T <: Complex ? o[2] : complex.(o[2], o[3])
            columns = unpack(found, o[T <: Complex ? 4 : 5])
            p = sortperm(found; by = x -> (real(x), imag(x)))
            return found[p], columns[:, p]
        end
        values, V = sorted_eigen(LA.static_geevx!('N', 'N', 'V', 'N', copy(A)))
        expected, W = sorted_eigen(LAPACK.geevx!('N', 'N', 'V', 'N', copy(A)))
        @test isapprox(values, expected; rtol = 2000 * eps(R))
        for j in axes(V, 2)
            factor = sign(dot(view(V, :, j), view(W, :, j)))
            @test isapprox(view(V, :, j) .* factor, view(W, :, j); rtol = 2000 * eps(R))
        end
        @test_throws ArgumentError LA.static_geev!('N', 'N', T[1 Inf; 0 1])
        # balancing: `D \ A * D`
        A = T[i == j ? 1 : R(10)^(i - j) for i in 1:5, j in 1:5]
        B = copy(A)
        _, _, d = LA.static_gebal!('B', B)
        @test B ≈ Diagonal(d) \ A * Diagonal(d) && opnorm(B, 1) < opnorm(A, 1) / 10
    end

    @testset "gesv: $T" for T in types
        for n in (1, 5, 40), columns in (1, 3)
            A, B = rand(rng, T, n, n) + n * I, rand(rng, T, n, columns)
            X, F, ipiv = LA.static_gesv!(copy(A), copy(B))
            Y, G, jpiv = LAPACK.gesv!(copy(A), copy(B))
            @test near(X, Y) && near(F, G) && ipiv == jpiv
        end
        @test_throws LAPACKException LA.static_gesv!(zeros(T, 2, 2), ones(T, 2))
    end

    @testset "Sylvester's equation: $T" for T in types
        t = T <: Complex ? 'C' : 'T'
        for m in (1, 2, 5, 13), n in (1, 3, 6)
            A = LA.static_gees!('V', rand(rng, T, m, m))[1]
            B = LA.static_gees!('V', rand(rng, T, n, n) + 10I)[1]
            negated = LA.static_gees!('V', Matrix(-B))[1]
            C = rand(rng, T, m, n)
            for transa in ('N', t), transb in ('N', t), sign in (1, -1)
                Bs = sign == 1 ? B : negated
                X, scale = LA.static_trsyl!(transa, transb, A, Bs, copy(C), sign)
                left, right = transa == 'N' ? A : Matrix(A'), transb == 'N' ? Bs : Matrix(Bs')
                @test scale == 1 && largest(left * X + sign * X * right - C) < 100 * eps(real(T)) * max(1, largest(X) * (norm(A) + norm(Bs)))
            end
        end
    end

    @testset "Arguments are checked as the library checks them" begin
        A, B, x = [2.0 0; 0 2], ones(3, 3), ones(3)
        skipped = view([4.0 1; 9 9; 1 3], 1:2:3, :) # (the columns are not contiguous in memory)
        @test_throws DimensionMismatch LA.static_gemv!('N', 1.0, B, ones(2), 0.0, zeros(3))
        @test_throws DimensionMismatch LA.static_gemv!('N', 1.0, B, x, 0.0, zeros(2))
        @test_throws DimensionMismatch LA.static_ger!(1.0, x, ones(2), copy(B))
        @test_throws DimensionMismatch LA.static_trsv!('U', 'N', 'N', copy(B), ones(2))
        @test_throws DimensionMismatch LA.static_gemm!('N', 'N', 1.0, ones(3, 2), B, 0.0, zeros(3, 3))
        @test_throws DimensionMismatch LA.static_gemm!('N', 'N', 1.0, B, B, 0.0, zeros(2, 3))
        @test_throws DimensionMismatch LA.static_syrk!('U', 'N', 1.0, B, 0.0, zeros(2, 2))
        @test_throws DimensionMismatch LA.static_trsm!('L', 'U', 'N', 'N', 1.0, A, copy(B))
        @test_throws DimensionMismatch LA.static_potrf!('U', ones(2, 3))
        @test_throws DimensionMismatch LA.static_potrs!('U', A, ones(3))
        @test_throws DimensionMismatch LA.static_getrf!(copy(B), zeros(BlasInt, 2))
        @test_throws DimensionMismatch LA.static_sytrf!('U', ones(2, 3))
        @test_throws DimensionMismatch LA.static_sytrf!('U', copy(A), zeros(BlasInt, 3))
        @test_throws DimensionMismatch LA.static_sytrs!('U', A, zeros(BlasInt, 2), ones(3))
        @test_throws ArgumentError LA.static_sytrf!('X', copy(A))
        @test_throws DimensionMismatch LA.static_getrs!('N', B, zeros(BlasInt, 3), ones(2))
        @test_throws DimensionMismatch LA.static_ormqr!('L', 'N', B, ones(3), ones(2, 2))
        @test_throws ArgumentError LA.static_potrf!('X', copy(A))
        @test_throws ArgumentError LA.static_gemm!('X', 'N', 1.0, B, B, 0.0, zeros(3, 3))
        @test_throws ArgumentError LA.static_symv!('X', 1.0, B, x, 0.0, zeros(3))
        @test_throws ErrorException LA.static_gemv!('N', 1.0, skipped, ones(2), 0.0, zeros(2))
        @test_throws ErrorException LA.static_potrf!('U', skipped)
        F = [1.0 2; 2 4]
        pivots = LA.static_getrf!(F)[2]
        @test_throws LAPACKException LA.static_getri!(F, pivots)
    end

    @testset "Complex rank-one updates and rotations: $T" for T in (ComplexF64, ComplexF32)
        x, y, A = rand(rng, T, 5), rand(rng, T, 5), rand(rng, T, 5, 5)
        @test near(LA.static_ger!(T(2 + im), x, y, copy(A)), BLAS.ger!(T(2 + im), x, y, copy(A)))
        c, s = real(T)(0.6), T(0.8im)
        ours, theirs = (copy(x), copy(y)), (copy(x), copy(y))
        LA.static_rot!(5, ours[1], 1, ours[2], 1, c, s)
        BLAS.rot!(5, theirs[1], 1, theirs[2], 1, c, s)
        @test near(ours[1], theirs[1]) && near(ours[2], theirs[2])
    end

    @testset "Entries whose squares are not numbers: $T" for T in (Float64, Float32, ComplexF64, ComplexF32)
        R = real(T)
        M = rand(rng, T, 6, 6)
        H = M + M'
        for scale in (sqrt(floatmax(R)) * 1000, sqrt(floatmin(R)) / 1000), uplo in ('U', 'L')
            expected = LAPACK.syev!('N', uplo, copy(H))
            @test isapprox(LA.static_syev!('N', uplo, H .* R(scale)) ./ R(scale), expected; rtol = 100 * eps(R))
            # (the pivots of the QR factorization are chosen by the norms of the columns)
            graded = M * Diagonal(R[1, 6, 2, 5, 3, 4])
            @test LA.static_geqp3!(graded .* R(scale))[3] == LAPACK.geqp3!(copy(graded))[3]
        end
    end

    @testset "inv of a Cholesky factor, pivoted Cholesky, condition estimates and LQ: $T" for T in types
        R = real(T)
        for n in (1, 2, 5, 12, 40)
            B = rand(rng, T, n, n)
            P = B * B' + n * I
            for uplo in ('U', 'L')
                F = cholesky(Hermitian(P), check = true)
                factor = uplo == 'U' ? Matrix(F.U) : Matrix(F.L)
                @test near(LA.static_potri!(uplo, copy(factor))[uplo == 'U' ? triu(trues(n, n)) : tril(trues(n, n))], LAPACK.potri!(uplo, copy(factor))[uplo == 'U' ? triu(trues(n, n)) : tril(trues(n, n))])
                # (pivoted: for a matrix of a lower rank the pivots that come after the true rank are rounding errors, which are not the library's)
                half = max(1, n ÷ 2)
                for (A, known) in ((P, n), (let C = rand(rng, T, n, half); C * C' end, half))
                    for tol in (-1.0, 1e-6)
                        A1, p1, r1, i1 = LA.static_pstrf!(uplo, copy(A), tol)
                        A2, p2, r2, i2 = LAPACK.pstrf!(uplo, copy(A), tol)
                        known == n && @test (p1, r1, i1) == (p2, r2, i2)
                        # (the rank that is found is at least the true one, and at most `n`: after the true rank what is left of the matrix is rounding errors, so where each stops is not the library's)
                        @test known <= r1 <= n && known <= r2 <= n
                        # (the factor, as far as the rank: what it is of the matrix is checked, not the library's rounding)
                        keep = min(known, r1, r2)
                        L = uplo == 'U' ? triu(A1)' : tril(A1)
                        @test norm((L * L')[1:keep, 1:keep] - A[p1, p1][1:keep, 1:keep]) <= 1e3 * eps(R) * max(1, norm(A))
                    end
                end
            end
            # (the estimate is of the 1-norm of the inverse, from below: it is the true one or less, and the library's to the digits that the two paths of the estimate agree to)
            M = rand(rng, T, n, n) + 2 * I
            lufact = lu(M)
            for normtype in ('1', 'I')
                anorm = opnorm(M, normtype == '1' ? 1 : Inf)
                found = LA.static_gecon!(normtype, copy(lufact.factors), R(anorm))
                truth = 1 / (anorm * opnorm(inv(M), normtype == '1' ? 1 : Inf))
                @test found >= truth * (1 - 100 * eps(R)) && found <= 10 * truth + 100 * eps(R)
                @test isapprox(found, LAPACK.gecon!(normtype, copy(lufact.factors), R(anorm)); rtol = 1e-2)
            end
        end
        for (m, n) in ((3, 5), (5, 5), (6, 3), (1, 4), (4, 1))
            A = rand(rng, T, m, n)
            F1, tau1 = LA.static_gelqf!(copy(A))
            F2, tau2 = LAPACK.gelqf!(copy(A))
            @test near(F1, F2; tol = 1e4) && near(tau1, tau2; tol = 1e4)
            for side in ('L', 'R'), trans in (T <: Complex ? ('N', 'C') : ('N', 'T'))
                C = side == 'L' ? rand(rng, T, n, 3) : rand(rng, T, 3, n)
                @test near(LA.static_ormlq!(side, trans, F2, tau2, copy(C)), LAPACK.ormlq!(side, trans, F2, tau2, copy(C)); tol = 1e4)
            end
            if m <= n
                @test near(LA.static_orglq!(copy(F2), tau2), LAPACK.orglq!(copy(F2), tau2); tol = 1e4)
                @test near(Matrix(lq(A).Q), Matrix(lq(A).Q))
            end
        end
        @test_throws SingularException LA.static_potri!('U', zeros(T, 2, 2))
    end

    @testset "The functions that have no replacement are errors that say so" begin
        stubs = Dict(first(p) => last(p) for p in StaticRuntime.REGISTRY.replacements[:cross])
        for f in (LAPACK.ggsvd3!, LAPACK.ggev!, LAPACK.hetrf!, LAPACK.gges!, LAPACK.trtri!, BLAS.get_config)
            @test haskey(stubs, f)
            err = try stubs[f](); nothing catch e e end
            @test err isa ErrorException && occursin(string(nameof(f)), err.msg) && occursin("libraries = :replace", err.msg)
        end
        replaced = StaticRuntime.REGISTRY.replacements[:replace]
        @test haskey(replaced, LAPACK.syevr!) && haskey(replaced, LAPACK.lacpy!) && haskey(replaced, BLAS.gemm!)
    end
end
