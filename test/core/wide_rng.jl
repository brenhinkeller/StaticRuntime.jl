# `wide_rng`: `rand()` made of eight lanes of xoshiro256++ side by side (src/overrides/wide_rng.jl), on by default with `optimize`. The numbers are not Julia's, so what is tested is what they have to be: reproducible
# (a seed, a task, and no other), a state that the other ways of drawing (`rand!` of an array, `getstate`) share with the scalar ones, and the right distribution.

# a seeded draw of each kind that goes through the lanes, and one that does not (the array is made from the four words that the lanes were folded into)
function wide_seeded()
    Random.seed!(11)
    a = rand()
    b = rand(UInt64)
    v = rand(3)
    c = rand(1:100)
    d = randn()
    println(a, " ", b, " ", v[1], " ", c, " ", d)
    return 0
end

# the numbers that the main task draws before and after a task is made, and the sums of the tasks (each of them a hundred thousand draws): they do not depend on the threads that run the tasks
function wide_tasks_sum(n::Int)
    s = 0.0
    for _ in 1:n
        s += rand()
    end
    return s
end
function wide_tasks()
    Random.seed!(7)
    a = rand()
    tasks = [Threads.@spawn(wide_tasks_sum(100_003)) for _ in 1:5]
    b = rand()
    for t in tasks
        println(fetch(t)::Float64)
    end
    println(a, " ", b)
    return 0
end

# the distribution: the mean and the variance of a million numbers, the lags 1 to 4, and an estimate of π (two numbers a point)
function wide_distribution()
    Random.seed!(5)
    n = 1_000_000
    sum1 = 0.0; sum2 = 0.0
    prev1 = 0.0; prev2 = 0.0; prev3 = 0.0; prev4 = 0.0
    c1 = 0.0; c2 = 0.0; c3 = 0.0; c4 = 0.0
    for _ in 1:n
        x = rand()
        sum1 += x; sum2 += x * x
        c1 += x * prev1; c2 += x * prev2; c3 += x * prev3; c4 += x * prev4
        prev4 = prev3; prev3 = prev2; prev2 = prev1; prev1 = x
    end
    mean = sum1 / n
    var = sum2 / n - mean^2
    inside = 0
    for _ in 1:n
        x = rand(); y = rand()
        inside += x * x + y * y <= 1.0
    end
    println(mean, " ", var, " ", (c1 / n - mean^2) / var, " ", (c2 / n - mean^2) / var, " ", (c3 / n - mean^2) / var, " ", (c4 / n - mean^2) / var, " ", 4 * inside / n)
    return 0
end

@testset "wide_rng: eight lanes of random numbers" begin
    host = StaticRuntime.default_target().triple
    exe(f; optimize = true, kwargs...) = compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; optimize, kwargs...)
    ir(f; optimize = true, kwargs...) = read(compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, optimize, kwargs...), String)
    run_text(path) = read(`$path`, String)
    # (a program is compiled once for each way that it is asked for, and run as many times as a test wants: what is compared is its numbers from run to run)
    built = Dict{Any, String}()
    exe_of(f; optimize = true, kwargs...) = get!(() -> exe(f; optimize, kwargs...), built, (f, optimize, NamedTuple(kwargs)))

    @testset "the option" begin
        stages(optimize) = StaticRuntime.optimize_stages(optimize)
        wasm = StaticRuntime.cross_target("wasm32-unknown-unknown")
        target = StaticRuntime.cross_target("aarch64-apple-darwin")
        @test StaticRuntime.resolve_wide_rng(:auto, stages(true), target) && !StaticRuntime.resolve_wide_rng(:auto, stages(false), target)
        @test StaticRuntime.resolve_wide_rng(true, stages(false), target) && !StaticRuntime.resolve_wide_rng(false, stages(true), target)
        @test !StaticRuntime.resolve_wide_rng(:auto, stages(true), wasm) && !StaticRuntime.resolve_wide_rng(false, stages(true), wasm) && StaticRuntime.resolve_wide_rng(true, stages(true), wasm)
        @test_throws ArgumentError StaticRuntime.resolve_wide_rng(:sometimes, stages(true), target)
        # the vector instructions that make eight numbers, in the program that has the lanes and in none of the others
        has_lanes(text) = occursin("fshl.v4i64", text)
        @test has_lanes(ir(wide_seeded)) && !has_lanes(ir(wide_seeded; wide_rng = false)) && !has_lanes(ir(wide_seeded; optimize = false))
        @test has_lanes(ir(wide_seeded; optimize = false, wide_rng = true))
    end

    @testset "reproducible" begin
        wide = run_text(exe_of(wide_seeded))
        @test wide == run_text(exe_of(wide_seeded)) == run_text(exe_of(wide_seeded; wide_rng = true))
        # (not Julia's numbers: the generator that Julia has, which `wide_rng = false` has, gives others)
        @test wide != run_text(exe_of(wide_seeded; wide_rng = false))
        @test run_text(exe_of(wide_seeded; wide_rng = false)) == run_text(exe_of(wide_seeded; optimize = false))
    end

    @testset "the numbers of a task are its own" begin
        if StaticRuntime.can_switch_stacks(StaticRuntime.program_arch(), StaticRuntime.program_system())
            one_thread = run_text(exe_of(wide_tasks; nthreads = 1))
            @test one_thread == run_text(exe_of(wide_tasks; nthreads = 1))
            sums = parse.(Float64, split(one_thread)[1:5])
            @test all(s -> abs(s - 50_001.5) < 5 * sqrt(100_003 / 12), sums) # (the sum of 100003 numbers: the mean, and 5 deviations)
            @test length(unique(sums)) == 5
            if StaticRuntime.can_start_threads(StaticRuntime.program_arch(), StaticRuntime.program_system())
                @test run_text(exe_of(wide_tasks; nthreads = 2)) == one_thread # (the same numbers, whichever thread runs the task)
            end
        end
    end

    @testset "tasks that share the stream (`nthreads = 0`)" begin
        # (the tasks run to their end on the stack of the parent, in the one stream of the program: the same numbers each time)
        zero_threads = run_text(exe_of(wide_tasks; nthreads = 0))
        @test zero_threads == run_text(exe_of(wide_tasks; nthreads = 0))
        sums = parse.(Float64, split(zero_threads)[1:5])
        @test all(s -> abs(s - 50_001.5) < 5 * sqrt(100_003 / 12), sums)
        @test length(unique(sums)) == 5 # (the tasks do not repeat each other)
    end

    @testset "the distribution" begin
        mean, var, c1, c2, c3, c4, pi_estimate = parse.(Float64, split(run_text(exe_of(wide_distribution))))
        n = 1_000_000
        @test abs(mean - 0.5) < 5 * sqrt(1 / 12 / n)
        @test abs(var - 1 / 12) < 5 * 0.0003
        @test all(c -> abs(c) < 5 / sqrt(n), (c1, c2, c3, c4))
        @test abs(pi_estimate - pi) < 5 * 1.65 / sqrt(n)
    end
end
