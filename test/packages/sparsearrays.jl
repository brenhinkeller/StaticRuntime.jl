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

# `libraries = :bundle`: the program has the libraries that it calls in `lib` next to it, and what is told to libblastrampoline, which UMFPACK and CHOLMOD call for BLAS, has to be the one that they are linked to,
# which is the one in `lib`: when it was the one that the program was compiled with, the one that they call had been told nothing, and the program jumped to an address of 0 at the first BLAS call
@testset "SparseArrays with libraries = :bundle" begin
    check_cases([
        "lu"                       => () -> (A = sparse([4.0 1; 2 3.0]); r6(sum(lu(A) \ [1.0, 2.0]))),
        "\\ of a matrix that is not symmetric" => () -> (A = sparse([4.0 1 0; 2 3.0 1; 0 1 5.0]); r6(sum(A \ [1.0, 2.0, 3.0]))),
        "cholesky"                 => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(cholesky(Symmetric(A)) \ [1.0, 2.0]))),
        "ldlt"                     => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(ldlt(Symmetric(A)) \ [1.0, 2.0]))),
        "complex"                  => () -> (A = sparse([4.0 + 1im 1; 2 3.0]); r6(real(sum(lu(A) \ [1.0 + 0im, 2])))),
        "BLAS and sparse"          => () -> (A = sparse([4.0 1; 2 3.0]); B = [1.0 2; 3 4]; r6(sum(lu(A) \ [1.0, 2.0]) + sum(B * B))),
    ]; libraries = :bundle)
end

using PureKLU # (the extension of StaticRuntime for it makes the sparse factorizations of `libraries = :replace`)
# `libraries = :replace`: the LU factorization of a sparse matrix is PureKLU's (`ext/StaticRuntimePureKLUExt.jl`), where UMFPACK is a library that a program for WebAssembly cannot load. The answers are those of Julia's to the last digits
# that `r6` keeps, and the factors of a matrix by the LU, which are KLU's, are not compared. (A matrix that is symmetric is factored by CHOLMOD's Cholesky and LDLᵀ, which are written in Julia too, with the order of PureKLU's AMD.)
@testset "SparseArrays with libraries = :replace" begin
    poisson(n) = (T = spdiagm(-1 => fill(-1.0, n - 1), 0 => fill(2.0, n), 1 => fill(-1.0, n - 1)); kron(sparse(I, n, n), T) + kron(T, sparse(I, n, n)))
    unsym(n) = (T = spdiagm(-1 => fill(-1.5, n - 1), 0 => fill(4.0, n), 1 => fill(-0.5, n - 1)); kron(sparse(I, n, n), T) + kron(T, sparse(I, n, n)))
    check_cases([
        "lu and its solve"        => () -> (A = sparse([4.0 1; 2 3.0]); F = lu(A); r6(sum(F \ [1.0, 2.0]))),
        "\\ of a matrix that is not symmetric" => () -> r6(sum(unsym(20) \ ones(400))),
        "a matrix of right sides"  => () -> (A = sparse([4.0 1; 2 3.0]); r6(sum(lu(A) \ [1.0 0; 0 1.0]))),
        "determinant"              => () -> (A = sparse([4.0 1 0; 2 3.0 1; 0 1 5.0]); r6(det(lu(A)))),
        "logabsdet"                => () -> (A = sparse([4.0 1 0; 2 -3.0 1; 0 1 5.0]); (l, s) = logabsdet(lu(A)); r6(l) + Int(s)),
        "the transpose and the adjoint" => () -> (A = sparse([4.0 1; 2 3.0]); F = lu(A); r6(sum(F' \ [1.0, 2.0]) + sum(transpose(F) \ [3.0, 1.0]))),
        "complex"                  => () -> (A = sparse([4.0 + 1im 1; 2 3.0]); r6(real(sum(lu(A) \ [1.0 + 0im, 2])))),
        "a complex right side"     => () -> (A = sparse([4.0 1; 2 3.0]); r6(imag(sum(lu(A) \ [1.0 + 1im, 2])))),
        "a random system"          => () -> (A = sprand(MersenneTwister(1), 200, 200, 0.05) + 10I; r6(sum(lu(A) \ ones(200)))),
        "lu!"                      => () -> (A = sparse([4.0 1; 2 3.0]); F = lu(A); lu!(F, sparse([5.0 1; 2 3.0])); r6(sum(F \ [1.0, 2.0]))),
        "factorize"                => () -> (A = sparse([4.0 1; 2 3.0]); r6(sum(factorize(A) \ [1.0, 2.0]))),
        "ldiv! of a factorization" => () -> (A = sparse([4.0 1; 2 3.0]); x = zeros(2); ldiv!(x, lu(A), [1.0, 2.0]); r6(sum(x))),
        "singular"                 => () -> (A = sparse([1.0 2; 2 4.0]); try; lu(A) \ [1.0, 2]; 0; catch e; e isa SingularException ? 1 : 2; end),
        "singular, check = false"  => () -> (A = sparse([1.0 2; 2 4.0]); F = lu(A; check = false); Int(issuccess(F)) + 2 * Int(det(F) == 0)),
        "many factorizations"      => () -> (s = 0.0; for i in 1:300; A = sparse([4.0 + i 1; 2 3.0]); s += sum(lu(A) \ [1.0, 2.0]); end; r6(s)),
        # (symmetric matrices: `cholesky`, `ldlt`, and what `\` and `factorize` do with them)
        "\\ of a symmetric matrix"   => () -> r6(sum(poisson(20) \ ones(400))),
        "cholesky"                 => () -> (A = sparse([4.0 1; 1 3.0]); F = cholesky(Symmetric(A)); r6(sum(F \ [1.0, 2.0])) + r6(logdet(F))),
        "cholesky of 900"          => () -> r6(sum(cholesky(Symmetric(poisson(30))) \ ones(900))),
        "cholesky, the lower triangle" => () -> r6(sum(cholesky(Symmetric(poisson(10), :L)) \ ones(100))),
        "ldlt"                     => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(ldlt(Symmetric(A)) \ [1.0, 2.0]))),
        "ldlt of an indefinite matrix" => () -> (A = sparse([1.0 2; 2 1.0]); r6(sum(ldlt(Symmetric(A)) \ [1.0, 2.0]))),
        "determinants of cholesky" => () -> (A = sparse([4.0 1 0; 1 3.0 1; 0 1 5.0]); F = cholesky(Symmetric(A)); r6(det(F)) + r6(logdet(F))),
        "shift"                    => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(cholesky(Symmetric(A); shift = 0.5) \ [1.0, 2.0]))),
        "cholesky!"                => () -> (A = sparse([4.0 1; 1 3.0]); F = cholesky(Symmetric(A)); cholesky!(F, Symmetric(sparse([5.0 1; 1 3.0]))); r6(sum(F \ [1.0, 2.0]))),
        "complex Hermitian"        => () -> (A = sparse([4.0 1im; -1im 3.0]); r6(real(sum(cholesky(Hermitian(A)) \ [1.0 + 0im, 2])))),
        "not positive definite"    => () -> (A = sparse([1.0 2; 2 1.0]); try; cholesky(Symmetric(A)); 0; catch e; e isa PosDefException ? 1 : 2; end),
        "not positive definite, check = false" => () -> (A = sparse([1.0 2; 2 1.0]); Int(issuccess(cholesky(Symmetric(A); check = false)))),
        "factorize of a symmetric matrix" => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(factorize(A) \ [1.0, 2.0]))),
        "factorize of an indefinite one" => () -> (A = sparse([1.0 2; 2 1.0]); r6(sum(factorize(Symmetric(A)) \ [1.0, 2.0]))),
        "a matrix of right sides, symmetric" => () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(A \ [1.0 0; 0 1.0]))),
        "isposdef"                 => () -> (A = sparse([4.0 1; 1 3.0]); Int(isposdef(A))),
    ]; libraries = :replace)

    @testset "The program is not linked with UMFPACK" begin
        f = () -> (A = sparse([4.0 1; 2 3.0]); r6(sum(lu(A) \ [1.0, 2.0])))
        mod = StaticRuntime.static_llvm_module(f, (); libraries = :replace)
        has_umfpack = mentions(mod, "umfpack")
        @test !has_umfpack
        g = () -> (A = sparse([4.0 1; 1 3.0]); r6(sum(cholesky(Symmetric(A)) \ [1.0, 2.0])))
        has_cholmod = mentions(StaticRuntime.static_llvm_module(g, (); libraries = :replace), "cholmod")
        @test !has_cholmod
    end
end
