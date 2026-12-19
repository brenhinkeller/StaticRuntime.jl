# SparseArrays: the sparse types, and the factorizations (`\`, `lu`, `cholesky`, `ldlt`, `qr`, `det`, ...: SuiteSparse's libraries UMFPACK, CHOLMOD and SPQR, called as any library is, with the setup that the extension for `SparseArrays` does), compared with Julia's.

@testset "SparseArrays" begin
    @testset "General" begin
        csc() = SparseMatrixCSC(2, 2, [1, 2, 3], [1, 2], [1.0, 2.0])
        check_cases([
            "constructors"            => () -> nnz(sparse([1, 2], [1, 2], [1.0, 2.0])) + nnz(spzeros(3, 3)) + nnz(csc()),
            "getindex and setindex"   => () -> (A = spzeros(3, 3); A[2, 2] = 5.0; Int(A[2, 2]) + nnz(A) + Int(csc()[2, 2])),
            "matrix-vector product"   => () -> Int(sum(csc() * [1.0, 1.0])),
            "sums, nonzeros, findnz"  => () -> (A = sparse([1, 3], [1, 2], [1.0, 2.0]); (r, c, v) = findnz(A); Int(sum(A)) + Int(sum(nonzeros(A))) + sum(r) + sum(c)),
            "products and transpose"  => () -> (A = sparse([1.0 2; 0 1]); Int(sum(A * A)) + Int(sum(A' * A)) + nnz(kron(A, A))),
            "identity and diagonals"  => () -> (A = sparse(I, 3, 3); nnz(A) + Int(tr(A)) + nnz(spdiagm(0 => [1.0, 2, 3]))),
            "sparse vectors"          => () -> (v = sparsevec([1, 4], [1.0, 2.0], 5); Int(sum(v)) + nnz(v)),
            "show"                    => () -> (println(sparse([1, 2], [1, 2], [1.0, 2.0])); 0),
            # (a matrix of numbers written out, which with SparseArrays loaded is a call through `invoke` with a splat of all the numbers: more than 32 of them is not unrolled)
            "a large dense literal"   => () -> (A = [opaque(1.0) 2.0 3.0; 4.0 5.0 6.0; 7.0 8.0 9.0; 1.0 2.0 3.0; 4.0 5.0 6.0; 7.0 8.0 9.0; 1.0 2.0 3.0; 4.0 5.0 6.0; 7.0 8.0 9.0; 1.0 2.0 3.0; 4.0 5.0 6.0; 7.0 8.0 9.0]; Int(sum(A)) * 100 + size(A, 1)),
            "a mixed dense literal"   => () -> (A = [opaque(1) 2.5 3; 4 5 6.5; 7 8 9; 1 2 3; 4 5 6; 7 8 9; 1 2 3; 4 5 6; 7 8 9; 1 2 3; 4 5 6; 7 8 9]; Int(sum(A)) * 100 + size(A, 2)),
        ])
    end

    @testset "Factorizations" begin
        poisson(n) = (T = spdiagm(-1 => fill(-1.0, n - 1), 0 => fill(2.0, n), 1 => fill(-1.0, n - 1)); kron(sparse(I, n, n), T) + kron(T, sparse(I, n, n)))
        check_cases([
            "\\ of a tridiagonal"      => () -> (A = spdiagm(-1 => [1.0, 1], 0 => [4.0, 4, 4], 1 => [1.0, 1]); r6(sum(A \ [1.0, 2, 3]))),
            "lu and its solve"        => () -> (A = sparse([4.0 1; 1 3.0]); F = lu(A); r6(sum(F \ [1.0, 2.0]))),
            "determinant of the lu"   => () -> (A = sparse([4.0 1 0; 1 3.0 1; 0 1 5.0]); r6(det(lu(A)))),
            "cholesky"                => () -> (A = sparse([4.0 1; 1 3.0]); F = cholesky(Symmetric(A)); r6(sum(F \ [1.0, 2.0])) + r6(logdet(F))),
            "ldlt"                    => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(ldlt(Symmetric(A)) \ [1.0, 2.0]))),
            "a 400-unknown system"    => () -> r6(sum(poisson(20) \ ones(400))),
            "cholesky of 900"         => () -> r6(sum(cholesky(Symmetric(poisson(30))) \ ones(900))),
            "a matrix of right sides" => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(A \ [1.0 0; 0 1.0]))),
            "a random system"         => () -> (A = sprand(MersenneTwister(1), 200, 200, 0.05) + 10I; r6(sum(A \ ones(200)))),
            "least squares (qr)"      => () -> (A = sparse([1.0 0; 0 1; 1 1]); r6(sum(A \ [1.0, 2, 3]))),
            "not positive definite"   => () -> (A = sparse([1.0 2; 2 1.0]); try; cholesky(Symmetric(A)); 0; catch e; e isa PosDefException ? 1 : 2; end),
            "singular"                => () -> (A = sparse([1.0 2; 2 4.0]); try; lu(A) \ [1.0, 2]; 0; catch e; e isa SingularException ? 1 : 2; end),
            "factorize"               => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(factorize(A) \ [1.0, 2.0]))),
            "many factorizations"     => () -> (s = 0.0; for i in 1:300; A = sparse([4.0 + i 1; 1 3.0]); s += sum(lu(A) \ [1.0, 2.0]); end; r6(s)), # (the finalizers free them)
            "complex"                 => () -> (A = sparse([4.0 + 1im 1; 1 3.0]); r6(real(sum(A \ [1.0 + 0im, 2])))),
        ])
    end

    # The start of SuiteSparse does not check the version of the library (what Base does, with a warning that is made with the logging code and the path of the library): a program is linked with the
    # one that it was made with, and the comparison of the versions (`ident_cmp`) was most of the calls that are made over the types of a program that has a `cholesky` (`STATIC_RUNTIME_CENSUS`)
    @testset "No check of the version of the library" begin
        main = StaticRuntime.make_main(() -> (F = cholesky(Symmetric(sparse([4.0 1; 1 3.0]))); Int(round(1000 * sum(F \ [1.0, 2.0])))))
        census = tempname()
        withenv("STATIC_RUNTIME_CENSUS" => census) do
            @test isfile(compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main))))
        end
        @test !occursin("ident_cmp", isfile(census) ? read(census, String) : "")
    end
end
