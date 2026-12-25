using Random
using SparseArrays

# `libraries = :replace`: `MersenneTwister` without libdSFMT. The seeding and the filling of the cache of numbers are written in Julia (`ext/StaticRuntimeRandomExt.jl`) from the algorithm of the library, and
# have to give what the library gives, bit for bit: the functions are compared with it, and the programs with Julia's.

@testset "MersenneTwister with libraries = :replace" begin
    ext = Base.get_extension(StaticRuntime, :StaticRuntimeRandomExt)
    D = Random.DSFMT

    @testset "The functions are the library's" begin
        for seed in (UInt32(0), UInt32(1), UInt32(123456789), typemax(UInt32))
            a, b = D.DSFMT_state(), D.DSFMT_state()
            D.dsfmt_init_gen_rand(a, seed)
            ext.ds_init_gen_rand!(b.val, seed)
            @test a == b
        end
        for key in (UInt32[1], UInt32[1, 2, 3, 4], rand(MersenneTwister(1), UInt32, 7), rand(MersenneTwister(2), UInt32, 1000))
            a, b = D.DSFMT_state(), D.DSFMT_state()
            D.dsfmt_init_by_array(a, key)
            ext.ds_init_by_array!(b.val, key)
            @test a == b
        end
        key = UInt32[5, 6, 7]
        for n in (382, 384, 400, 764, 1000, 4096)
            a, b = D.DSFMT_state(), D.DSFMT_state()
            D.dsfmt_init_by_array(a, key)
            ext.ds_init_by_array!(b.val, key)
            pa, pb = Ptr{Float64}(Libc.malloc(8n)), Ptr{Float64}(Libc.malloc(8n)) # (16-byte aligned, as the library asks)
            try
                for (library!, written!) in ((D.dsfmt_fill_array_close1_open2!, ext.ds_fill_c1o2!), (D.dsfmt_fill_array_close1_open2!, ext.ds_fill_c1o2!), (D.dsfmt_fill_array_close_open!, ext.ds_fill_c0o1!))
                    library!(a, pa, n)
                    written!(b.val, pb, n)
                    @test all(unsafe_load(pa, i) === unsafe_load(pb, i) for i in 1:n)
                    @test a == b # (the state after: the next numbers are the same too)
                end
            finally
                Libc.free(pa); Libc.free(pb)
            end
        end
        @test ext.static_min_array_size() == D.dsfmt_get_min_array_size() && ext.static_idstring() == D.dsfmt_get_idstring()
    end

    @testset "Programs" begin
        check_cases([
            "rand"           => () -> (r = MersenneTwister(1); println(round(rand(r); digits = 8)); 0),
            "rand of a vector" => () -> (r = MersenneTwister(2); println(round(sum(rand(r, 1000)); digits = 8)); 0), # (more than the cache holds: the library is asked for the numbers)
            "rand of an Int" => () -> (r = MersenneTwister(3); println(sum(rand(r, 1:100, 50))); 0),
            "randn"          => () -> (r = MersenneTwister(4); println(round(sum(randn(r, 200)); digits = 8)); 0),
            "randperm"       => () -> (println(sum(randperm(MersenneTwister(5), 20) .* (1:20))); 0),
            "shuffle"        => () -> (println(sum(shuffle(MersenneTwister(6), collect(1:30)) .* (1:30))); 0),
            "seed!"          => () -> (r = MersenneTwister(7); a = rand(r); Random.seed!(r, 7); println(a == rand(r)); 0),
            "an array seed"  => () -> (r = MersenneTwister(UInt32[1, 2, 3]); println(round(rand(r); digits = 8)); 0),
            "sprand"         => () -> (A = sprand(MersenneTwister(8), 30, 30, 0.1); println(nnz(A), " ", round(sum(A); digits = 8)); 0),
        ]; libraries = :replace)
    end

    @testset "The program is not linked with libdSFMT" begin
        f = () -> (println(round(rand(MersenneTwister(1)); digits = 8)); 0)
        mod = StaticRuntime.static_llvm_module(f, (); libraries = :replace)
        has_dsfmt = mentions(mod, "dsfmt_")
        @test !has_dsfmt
        exe = compile_main(f; libraries = :replace)
        @test !isdir(joinpath(dirname(exe), "lib")) || !any(contains("dSFMT"), readdir(joinpath(dirname(exe), "lib")))
        @test split(read(`$exe`, String)) == [string(round(rand(MersenneTwister(1)); digits = 8)), "0"] # (what it writes, and what it returns)
    end
end

# The generator of `rand()` is in the dummy task of the thread, seeded from the system before `main` by a constructor (`rng_seed_ir` in src/runtime/shims.jl). A program that does not reach it has none of that, whether or not
# `Random` is loaded: what is not used is not in the binary
rng_free_main() = (println("no random numbers"); 0)
rng_main() = (println(rand(UInt64) != rand(UInt64)); 0)
@testset "The seeding of the generator is only in the programs that use it" begin
    host = StaticRuntime.default_target().triple
    ir(f; nthreads) = read(compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, nthreads), String)
    for nthreads in (0, 1, 2)
        @test !occursin("llvm.global_ctors", ir(rng_free_main; nthreads))
        @test occursin("llvm.global_ctors", ir(rng_main; nthreads))
    end
    # (a program that has threads asks each to seed itself, which has nothing to do where the generator is not reached)
    @test !occursin("llvm.global_ctors", ir(() -> (wait(Threads.@spawn println("hi")); 0); nthreads = 2))
end
