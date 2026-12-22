# LinearAlgebra: the library that backs BLAS and LAPACK (libblastrampoline: the binary needs it, and the library that backs it, when it is run), products and factorizations, and the matrix functions of the Schur factorization.
@testset "LinearAlgebra" begin
    # BLAS through libblastrampoline: the program uses the library that was forwarded to when it was compiled
    blas_work() = (a = [sin(i + 2j) for i in 1:30, j in 1:30]; b = [cos(i - j) for i in 1:30, j in 1:30];
                   x = (a + 10I) \ b[:, 1];
                   round(Int, 1000 * (sum(a * b) + sum(x) + det(a[1:3, 1:3]) + sum(eigvals(Symmetric(a[1:4, 1:4]))) + dot(b[:, 1], b[:, 2]))))

    @testset "BLAS: the library that backs it is the one forwarded to when compiling" begin
        @testset "libblastrampoline, loaded when needed" begin
            @test static_result(blas_work) == blas_work()
        end
        # a program that does not use BLAS does not load it
        @testset "not loaded when not used" begin
            exe_dir = mktempdir()
            main = StaticRuntime.make_main(() -> 1 + 1)
            exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), exe_dir, string(nameof(main)))
            @test !occursin("blastrampoline", String(read(exe)))
        end
    end

    # `libraries = :replace`: the functions of BLAS and LAPACK that Julia has replacements for (the reference algorithms: the sums are in another order, so the last digits differ from the library's), with no libblastrampoline
    @testset "libraries = :replace: BLAS and LAPACK in Julia" begin
        replace_cases = [
            "dot/norm"            => () -> round(Int, 100 * (dot([1.0, 2.0], [3.0, 4.0]) + norm([3.0, 4.0]))),
            "matmul 30x30"        => () -> (a = [sin(i + 2j) for i in 1:30, j in 1:30]; b = [cos(i - j) for i in 1:30, j in 1:30]; round(Int, 1000 * sum(a * b))),
            "mul! Float32"        => () -> (a = Float32[1 2; 3 4]; c = zeros(Float32, 2, 2); mul!(c, a, a); Int(sum(c))),
            "matmul ComplexF64"   => () -> (a = [1.0 + 1im 2.0; 0.0 1.0 - 1im]; Int(real(sum(a * a)))),
            "matvec"              => () -> (m = [1.0 2.0; 3.0 4.0]; Int(sum(m * [1.0, 1.0]))),
            "det/inv"             => () -> (m = [2.0 1.0; 1.0 3.0]; round(Int, 100 * (det(m) + sum(inv(m))))),
            "solve with \\"       => () -> (m = [2.0 1.0; 1.0 3.0]; round(Int, 100 * sum(m \ [1.0, 2.0]))),
            "lu"                  => () -> round(Int, 100 * det(lu([2.0 1.0; 1.0 3.0]))),
            "cholesky"            => () -> round(Int, 100 * sum(cholesky([4.0 2.0; 2.0 3.0]).L)),
            "qr"                  => () -> round(Int, 100 * abs(det(qr([1.0 2.0; 3.0 4.0]).R))),
            "eigvals Symmetric"   => () -> (a = [sin(i + 2j) for i in 1:6, j in 1:6]; round(Int, 1000 * sum(abs, eigvals(Symmetric(a))))),
            "eigen Symmetric"     => () -> (a = [sin(i + 2j) for i in 1:6, j in 1:6]; F = eigen(Symmetric(a)); round(Int, 1e6 * sum(abs, Symmetric(a) * F.vectors - F.vectors * Diagonal(F.values)) + 1000 * sum(F.values))),
            "eigen Hermitian"     => () -> (a = [cis(i * j) + (i == j ? 3.0 : 0.0) for i in 1:5, j in 1:5]; h = Hermitian(a + a'); round(Int, 1000 * sum(eigvals(h)))),
            "eigen generalized"   => () -> (a = [sin(i + 2j) for i in 1:5, j in 1:5]; b = [cos(i - j) + (i == j ? 5.0 : 0.0) for i in 1:5, j in 1:5]; round(Int, 1000 * sum(eigvals(Symmetric(a + a'), Symmetric(b + b'))))),
            "solve Tridiagonal" => () -> (A = Tridiagonal([1.0, 0.5, 0.25], [4.0, 5.0, 6.0, 7.0], [0.5, 1.0, 1.5]); b = [1.0, 2.0, 3.0, 4.0]; x = A \ b; F = lu(A); y = F \ b; round(Int, 1e6 * (sum(x) + sum(y) + norm(A * x - b)))),
            "solve SymTridiagonal" => () -> (A = SymTridiagonal([4.0, 5.0, 6.0], [1.0, 0.5]); round(Int, 1e6 * sum(A \ [1.0, 2.0, 3.0]))),
            "copy of tridiagonal" => () -> (A = Tridiagonal([1.0], [2.0, 3.0], [4.0]); B = copy(A); copyto!(B, A); copyto!(A, A); e = Tridiagonal(Float64[], [2.0], Float64[]); round(Int, sum(B) + sum(A) + sum(e \ [4.0]))),
            "eigen SymTridiagonal" => () -> round(Int, 1000 * sum(eigvals(SymTridiagonal([2.0, 3.0, 4.0, 5.0], [1.0, 0.5, 0.25])))),
            "hessenberg Symmetric" => () -> (a = [sin(i + 2j) for i in 1:5, j in 1:5]; round(Int, 1000 * sum(abs, hessenberg(Symmetric(a)).H))),
            "qr, least squares"   => () -> (a = [sin(i * j) + (i == j) for i in 1:40, j in 1:7]; b = [cos(i) for i in 1:40]; round(Int, 1e6 * sum(qr(a) \ b))),
            "qr, Q and R"         => () -> (a = [sin(i * j) + (i == j) for i in 1:50, j in 1:40]; F = qr(a); Q = Matrix(F.Q); round(Int, 1e6 * (norm(Q * F.R - a) + norm(Q' * Q - I)) + 1000 * sum(abs, diag(F.R)))),
            "svdvals"             => () -> round(Int, 1e6 * sum(svdvals([sin(i + 2j) + (i == j) for i in 1:9, j in 1:6]))),
            "svd"                 => () -> (a = [sin(i * j) for i in 1:6, j in 1:9]; F = svd(a); round(Int, 1e6 * norm(F.U * Diagonal(F.S) * F.Vt - a) + 1000 * sum(F.S))),
            "svd, full, complex"  => () -> (a = [cis(i * j) for i in 1:5, j in 1:3]; F = svd(a; full = true); round(Int, 1e6 * norm(F.U' * F.U - I) + 1000 * sum(F.S))),
            "opnorm, cond, rank"  => () -> (a = [2.0 1.0 0.0; 1.0 3.0 1.0; 0.0 1.0 4.0]; round(Int, 1000 * (opnorm(a) + cond(a))) + rank([1.0 2.0; 2.0 4.0])),
            "pinv, nullspace"     => () -> (a = [1.0 2.0 3.0; 2.0 4.0 6.0]; round(Int, 1000 * sum(abs2, pinv(a))) + size(nullspace(a), 2)),
            "eigvals, nonsymmetric" => () -> (a = [sin(i * j) + (i == j) for i in 1:7, j in 1:7]; w = eigvals(a); round(Int, 1e5 * (sum(abs, w) + sum(abs ∘ imag, w)))),
            "eigen, nonsymmetric" => () -> (a = [sin(i + 3j^2) for i in 1:6, j in 1:6]; F = eigen(a); round(Int, 1e6 * norm(a * F.vectors - F.vectors * Diagonal(F.values)) + 1000 * sum(abs, F.values))),
            "eigen, complex"      => () -> (a = [cis(i * j^2) + i for i in 1:5, j in 1:5]; F = eigen(a); round(Int, 1e6 * norm(a * F.vectors - F.vectors * Diagonal(F.values)) + 1000 * sum(abs, F.values))),
            "schur and ordschur"  => () -> (a = [sin(i * j) + (j - i) for i in 1:6, j in 1:6]; F = schur(a); G = ordschur(F, real.(F.values) .> 0); round(Int, 1e6 * norm(G.Z * G.T * G.Z' - a) + 1000 * sum(abs, G.values))),
            "hessenberg"          => () -> (a = [sin(i * j) + (j - i) for i in 1:6, j in 1:6]; F = hessenberg(a); Q = Matrix(F.Q); round(Int, 1e6 * norm(Q * F.H * Q' - a))),
            "exp, nonsymmetric"   => () -> round(Int, 1000 * sum(exp([1.0 200.0 0.0; 0.001 2.0 30.0; 0.0 0.01 3.0]))),
            "sqrt and log"        => () -> (a = [4.0 1.0 0.5; 0.2 3.0 1.0; 0.1 0.3 5.0]; round(Int, 1000 * (sum(sqrt(a)) + sum(log(a))))),
            "inv(cholesky)"       => () -> (a = [4.0 1.0 0.5; 1.0 3.0 0.2; 0.5 0.2 2.0]; round(Int, 1e6 * sum(inv(cholesky(Symmetric(a)))))),
            "cholesky, pivoted"   => () -> (a = [4.0 1.0 0.5; 1.0 3.0 0.2; 0.5 0.2 2.0]; F = cholesky(Symmetric(a), RowMaximum()); round(Int, 1e6 * norm(F.L * F.U - a[F.p, F.p]) + sum(F.p) + 1000 * F.rank)),
            "lq"                  => () -> (a = [sin(i * j) + (i == j) for i in 1:4, j in 1:6]; F = lq(a); round(Int, 1e6 * norm(F.L * F.Q - a) + 1000 * sum(abs, F.L))),
            "gecon!"              => () -> (a = [4.0 1.0 0.5; 1.0 3.0 0.2; 0.5 0.2 2.0]; F = lu(a); round(Int, 1e6 * LinearAlgebra.LAPACK.gecon!('1', F.factors, opnorm(a, 1)))),
            "sylvester, lyap"     => () -> (a = [4.0 1.0; 2.0 3.0]; b = [1.0 0.0; 1.0 2.0]; c = [1.0 2.0; 3.0 4.0]; round(Int, 1000 * (sum(sylvester(a, b, c)) + sum(lyap(a, c))))),
        ]
        check_cases(replace_cases; libraries = :replace)
        # (and the library is not in a program that does all of it: for the host, a function that has no replacement calls the library, and the results are the same, so only this says that one was missed)
        calls = Expr(:block, :(total = 0), [:(total += $(last(case))()) for case in replace_cases]..., :total)
        everything = @eval () -> $calls
        exe = compile_main(everything; libraries = :replace)
        @test !occursin("blastrampoline", String(read(exe)))
    end

    @testset "`libraries = :replace` warns of a library function that it has no replacement for" begin
        wanted = @eval () -> round(Int, 100 * real(det(bunchkaufman(Hermitian([4.0 1.0im; -1.0im 3.0])))))   # (`LAPACK.hetrf!`: Hermitian)
        found = @eval () -> round(Int, 100 * det(lu([2.0 1.0; 1.0 3.0])))                          # (all replaced)
        @test_logs (:warn, r"no replacement written in Julia for `LAPACK.hetrf!`") match_mode = :any compile_main(wanted; libraries = :replace)
        @test_logs compile_main(found; libraries = :replace)
    end

    @testset "BLAS: products and norms" begin
        check_cases([
                "dot/norm"              => () -> round(Int, 100 * (dot([1.0, 2.0], [3.0, 4.0]) + norm([3.0, 4.0]))),
                "matmul 100x100"        => () -> (a = [sin(i + 2j) for i in 1:100, j in 1:100]; b = [cos(i - j) for i in 1:100, j in 1:100]; round(Int, 1000 * sum(a * b))),
                "mul! Float32"          => () -> (a = Float32[1 2; 3 4]; c = zeros(Float32, 2, 2); mul!(c, a, a); Int(sum(c))),
                "matmul ComplexF64"     => () -> (a = [1.0 + 1im 2.0; 0.0 1.0 - 1im]; Int(real(sum(a * a)))),
                "matvec"                => () -> (m = [1.0 2.0; 3.0 4.0]; Int(sum(m * [1.0, 1.0]))),
            ])
    end

    @testset "LAPACK: solving, factorizations and eigenvalues" begin
        check_cases([
                "det/inv"               => () -> (m = [2.0 1.0; 1.0 3.0]; round(Int, 100 * (det(m) + sum(inv(m))))),
                "solve with \\"          => () -> (m = [2.0 1.0; 1.0 3.0]; round(Int, 100 * sum(m \ [1.0, 2.0]))),
                "lu"                    => () -> round(Int, 100 * det(lu([2.0 1.0; 1.0 3.0]))),
                "cholesky"              => () -> round(Int, 100 * sum(cholesky([4.0 2.0; 2.0 3.0]).L)),
                "qr"                    => () -> round(Int, 100 * abs(det(qr([1.0 2.0; 3.0 4.0]).R))),
                "svdvals"               => () -> round(Int, 100 * sum(svdvals([1.0 2.0; 3.0 4.0]))),
                "eigvals Symmetric"     => () -> round(Int, 100 * sum(eigvals(Symmetric([2.0 1.0; 1.0 2.0])))),
            ])
    end

    @testset "Schur factorizations, and the matrix functions that use them (sqrt, log, powers)" begin
        A = [4.0 1.0; 2.0 3.0]
        R = [0.0 -1.0; 1.0 0.0] # (complex eigenvalues)
        check_cases([
            "schur, real eigenvalues"    => () -> (F = schur(A); r6(sum(F.T) + sum(F.Z) + sum(real(F.values)))),
            "schur, complex eigenvalues" => () -> (F = schur(R); r6(sum(abs, F.T) + sum(abs, F.Z) + sum(abs, imag(F.values)))),
            "schur of a Float32"         => () -> r6(sum(schur(Float32[4 1; 2 3]).T)),
            "schur of a complex matrix"  => () -> r6(sum(abs, schur(ComplexF64[4 1im; 2 3]).T)),
            "ordschur"                   => () -> (F = schur([1.0 2 0; 0 3 1; 1 0 2]); r6(sum(abs, ordschur(F, [false, true, false]).T))),
            "sqrt, nonsymmetric"         => () -> r6(sum(sqrt(A))),
            "sqrt, 3 by 3"               => () -> r6(sum(sqrt([1.0 2 0; 0 3 1; 1 0 2]))),
            "sqrt, negative eigenvalue"  => () -> r6(sum(abs, sqrt([1.0 2; 3 -4]))),
            "sqrt, symmetric"            => () -> r6(sum(sqrt([2.0 1; 1 2]))),
            "log, nonsymmetric"          => () -> r6(sum(log(A))),
            "log, 3 by 3"                => () -> r6(sum(log([1.0 2 0; 0 3 1; 1 0 2]))),
            "matrix power"               => () -> r6(sum(A^0.5) + sum(A^2.5)),
            "sqrt(A)^2 == A"             => () -> r6(sum(abs, sqrt(A)^2 - A)),
            "exp(log(A)) == A"           => () -> r6(sum(abs, exp(log(A)) - A)),
        ])
    end
end