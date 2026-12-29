# a program for WebAssembly (wasm64): the module and its host are made with Julia's own LLVM and its `lld`; what it does is checked with Node.js 24 or later (`STATIC_RUNTIME_NODE`, the path of `node`; else fetched) where there is one
@testset "A program for WebAssembly" begin
    node = node_command() # (`STATIC_RUNTIME_NODE`, a `node` that is 24 or later, or the one of `NodeJS_24_jll`, fetched)
    node === nothing && @info "The programs for WebAssembly are not run: no Node.js 24 or later (`STATIC_RUNTIME_NODE`)"
    entry = (Int, Ptr{Ptr{UInt8}})
    # the module and its host are files of their own (`prog.wasm` and `prog.mjs`): what the program does is checked with the others, for every target (the loop above, and `test/cross/matrix/matrix.jl`)
    main = StaticRuntime.make_main(CrossPrograms.program("hello"))
    dir = mktempdir()
    wasm = compile_executable(main, entry, dir, "prog"; target = "wasm64-unknown-unknown", gc = false)
    @test endswith(wasm, "prog.wasm") && isfile(wasm) && isfile(joinpath(dir, "prog.mjs"))
    @test read(wasm)[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d] # \0asm
    # what the host does not have is refused when the program is made, with what it is (starting a process, here)
    spawn = StaticRuntime.make_main(() -> (run(`echo hi`); 0))
    err = try; compile_executable(spawn, entry, mktempdir(), string(nameof(spawn)); target = "wasm64-unknown-unknown", gc = false); nothing; catch e; e; end
    @test err isa ArgumentError && occursin(r"`posix_spawn", err.msg) && occursin("a program for WebAssembly does not have", err.msg)
    # memory: the collector of the runtime is in a program for WebAssembly that needs it (one that allocates in a loop), and finds what is in use in the frames of the functions, where the
    # pointers that functions keep in locals are stored before a call that can collect (`spill_gc_roots!`)
    churn = StaticRuntime.make_main(CrossPrograms.program("churn"))
    collected = compile_executable(churn, entry, mktempdir(), string(nameof(churn)); target = "wasm64-unknown-unknown", gc = true)
    @test read(collected)[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d]
    if node !== nothing
        native = compile_executable(churn, entry, mktempdir(), "native"; gc = false)
        expected = run_program(`$native`)
        # (in stress mode: a collection every 3 allocations, and what is freed is overwritten, so a pointer that the collector does not find shows)
        for gc in (true, 3)
            dir = mktempdir()
            compile_executable(churn, entry, dir, "churn"; target = "wasm64-unknown-unknown", gc)
            @test run_program(`$node $(joinpath(dir, "churn.mjs"))`) == expected
        end
        # (the memory has a limit: with the collector a program that allocates 180 MB in all fits in 32 MiB, and without it the program does not)
        long = StaticRuntime.make_main(() -> (keep = Vector{Vector{Int}}(); s = 0; for i in 1:opaque(200000); x = fill(i, 100); s += x[50]; i % 1000 == 0 && push!(keep, x); end; println(s, " ", length(keep), " ", sum(sum, keep)); 0))
        long_native = compile_executable(long, entry, mktempdir(), "native"; gc = false)
        long_expected = run_program(`$long_native`)
        for (gc, ok) in ((true, true), (false, false))
            dir = mktempdir()
            compile_executable(long, entry, dir, "long"; target = cross_target("wasm64-unknown-unknown"; cflags = `--max-memory=33554432`), gc)
            out, err, code = run_program(`$node $(joinpath(dir, "long.mjs"))`)
            @test ok ? (out, err, code) == long_expected : (code == 1 && occursin("Out of memory error", err))
        end
    end
    # (the memory has a limit, which the program meets as a native one does when the system has no more: "Out of memory error", status 1)
    if node !== nothing
        big = StaticRuntime.make_main(() -> (v = [zeros(UInt8, 10_000_000) for _ in 1:opaque(100)]; println(length(v)); 0))
        dir = mktempdir()
        compile_executable(big, entry, dir, "big"; target = cross_target("wasm64-unknown-unknown"; cflags = `--max-memory=67108864`), gc = false)
        out, err = tempname(), tempname()
        p = run(ignorestatus(pipeline(`$node $(joinpath(dir, "big.mjs"))`; stdout = out, stderr = err)))
        @test p.exitcode == 1 && occursin("Out of memory error", read(err, String)) && isempty(read(out, String))
    end
end

# Threads of a program for WebAssembly (`nthreads >= 2`): workers of the host that run the module on one memory that they share, with the collector stopping them, and the allocator of the host that they share. What a thread does
# is what it does on the other targets (`test/core/threads.jl`)
function wasm_thread_work(arg::Ptr{Cvoid})::Ptr{Cvoid}
    slots = Ptr{Int}(arg)
    me = Threads.threadid()
    arrays = Vector{Vector{Int}}(undef, 100)
    for i in 1:100
        a = Vector{Int}(undef, 16)
        fill!(a, me * 1000 + i)
        arrays[i] = a
    end
    good, caught = true, 0
    for round in 1:20
        for i in 1:100
            all(==(me * 1000 + i), arrays[i]) || (good = false)
            fill!(Vector{Int}(undef, 16), -me) # (more of them, while the others do the same)
        end
        try
            round % 2 == 0 ? throw(ArgumentError("thread")) : error("thread")
        catch
            caught += 1
        end
    end
    unsafe_store!(slots, me, 2me - 1)
    unsafe_store!(slots, good && caught == 20 ? 1 : 0, 2me)
    return C_NULL
end
function wasm_threads_program()
    n = Threads.nthreads()
    slots = Ptr{Int}(ccall(:calloc, Ptr{Cvoid}, (Csize_t, Csize_t), 2n + 2, 8))
    println("first: ", Threads.threadid(), " of ", n)
    work = @cfunction(wasm_thread_work, Ptr{Cvoid}, (Ptr{Cvoid},))
    threads = [StaticRuntime.start_thread(work, Ptr{Cvoid}(slots)) for _ in 2:n]
    wasm_thread_work(Ptr{Cvoid}(slots))
    foreach(StaticRuntime.join_thread, threads)
    println("numbers: ", [unsafe_load(slots, 2i - 1) for i in 1:n])
    println("good: ", [unsafe_load(slots, 2i) for i in 1:n])
    return 0
end
function wasm_failing_thread(arg::Ptr{Cvoid})::Ptr{Cvoid}
    println("thread says hi")
    error("boom")
    return C_NULL
end
function wasm_spinning_thread(arg::Ptr{Cvoid})::Ptr{Cvoid}
    x = 0
    while true
        x += 1
        x == typemax(Int) && break
    end
    return C_NULL
end

# Tasks on the threads of a program for WebAssembly: a thread there runs the tasks that are put on it each to its end (`threaded_nested_wait`), and waits for work when it has none
function wasm_spawn_program()
    println("on ", Threads.threadid(), " of ", Threads.nthreads())
    ts = [Threads.@spawn (Threads.threadid() * 100 + i) for i in 1:6]
    spawned = [fetch(t)::Int for t in ts]
    println("spawned ", all(i -> 1 <= spawned[i] ÷ 100 <= 4 && spawned[i] % 100 == i, 1:6))
    a = Threads.@spawn (sleep(0.02); Threads.threadid())
    b = Threads.@spawn (fetch(a) * 10 + Threads.threadid())
    chain = fetch(b)
    println("chain: ", 1 <= chain ÷ 10 <= 4 && 1 <= chain % 10 <= 4)
    l = ReentrantLock()
    n = Ref(0)
    ls = [Threads.@spawn (for _ in 1:500; lock(l); try; n[] += 1; finally; unlock(l); end; end) for _ in 1:8]
    foreach(wait, ls)
    println("locked count ", n[])
    c = Channel{Int}(2)
    t = Threads.@spawn (for i in 1:100; put!(c, i); end; close(c))
    s = 0
    for x in c
        s += x
    end
    println("channel sum ", s)
    m = 400
    v = zeros(Int, m)
    ids = zeros(Int, m)
    Threads.@threads for i in 1:m
        v[i] = i * i
        ids[i] = Threads.threadid()
        t0 = time_ns() # (some work for each: a thread that has nothing to run takes the tasks of the others, and workers take a while to start)
        while time_ns() - t0 < 500_000
        end
    end
    println("sum ", sum(v), " threads used ", length(unique(ids)))
    r = try
        Threads.@threads for i in 1:8
            i == 5 && error("boom")
        end
        "no error"
    catch e
        e isa CompositeException ? "composite" : "other"
    end
    println(r)
    return 0
end
function wasm_print_program()
    println("main")
    t = Threads.@spawn (println("task on ", Threads.threadid()); Threads.threadid())
    # (the first thread waits for the worker to take the task, for as long as it needs to start: a thread that fetches a task that has not been taken runs it itself, which is what is done when the program
    # is fast, and not what is looked at here)
    start = time_ns()
    while time_ns() - start < 1_000_000_000
    end
    println("fetched ", fetch(t))
    return 0
end
function wasm_deadlock_program()
    c = Channel{Int}(0)
    println("before")
    take!(c)
    println("after")
    return 0
end

@testset "Threads of a program for WebAssembly" begin
    node = node_command()
    entry = (Int, Ptr{Ptr{UInt8}})
    triple = "wasm64-unknown-unknown"
    # the module has a memory that it shares (it imports it: the host makes it), and the instructions of atomics; a program that has no threads has neither
    main = StaticRuntime.make_main(wasm_threads_program)
    dir = mktempdir()
    wasm = compile_executable(main, entry, dir, "threads"; target = triple, nthreads = 4, gc = true)
    # (a program that starts threads that is made without them has none to start: the code of the wait for them has no instructions of atomics, which the code generator has not without the feature)
    @test isfile(compile_executable(main, entry, mktempdir(), "plain"; target = triple, nthreads = 0, gc = true))
    @test length(read(wasm)) > 0 && read(wasm)[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d]
    @test StaticRuntime.can_start_threads(:wasm64, StaticRuntime.WebAssembly()) && !StaticRuntime.can_switch_stacks(:wasm64, StaticRuntime.WebAssembly())
    # (the number of threads is asked for: the environment variable that gives the tests of the host threads does not make a program for a browser one that needs a page that is isolated from other origins)
    @test withenv(() -> StaticRuntime.resolve_nthreads(nothing, StaticRuntime.cross_target(triple)), "STATIC_RUNTIME_NTHREADS" => "4") == 0
    if node !== nothing
        want = "first: 1 of 4\nnumbers: [1, 2, 3, 4]\ngood: [1, 1, 1, 1]\n0\n"
        for gc in (true, 400, 3)
            dir = mktempdir()
            compile_executable(main, entry, dir, "threads"; target = triple, nthreads = 4, gc)
            for _ in 1:3
                @test run_program(`$node $(joinpath(dir, "threads.mjs"))`) == (want, "", 0)
            end
        end
        # tasks on the threads (`Threads.@spawn`, locks, channels, `@threads`): the threads wait for work, and the tasks run on them each to its end
        dir = mktempdir()
        compile_executable(StaticRuntime.make_main(wasm_spawn_program), entry, dir, "spawn"; target = triple, nthreads = 4, gc = true)
        want = "on 1 of 4\nspawned true\nchain: true\nlocked count 4000\nchannel sum 5050\nsum 21413400 threads used 4\ncomposite\n0\n"
        for _ in 1:5
            @test run_program(`$node $(joinpath(dir, "spawn.mjs"))`) == (want, "", 0)
        end
        # the host for a browser, over the threads of Node standing for Web Workers: the workers are started before the program, and what a task says on one is said on the page
        dir = mktempdir()
        compile_executable(StaticRuntime.make_main(wasm_print_program), entry, dir, "printing"; target = triple, nthreads = 2, gc = true)
        @test occursin("const NTHREADS = 2;", read(joinpath(dir, "printing.browser.mjs"), String))
        check = joinpath(@__DIR__, "js", "check_threads.mjs")
        # (what a task says on a worker is said on the page when the program has returned: the first thread is busy until then)
        @test run_program(`$node $check $(joinpath(dir, "printing.browser.mjs")) $(joinpath(dir, "printing.wasm"))`) == ("main\nfetched 2\n0\ntask on 2\n", "", 0)
        # (and in a browser, where there is one: `STATIC_RUNTIME_BROWSER` is the path of Firefox or Chrome, which runs the page headless)
        browser = get(ENV, "STATIC_RUNTIME_BROWSER", "")
        isempty(browser) || @test withenv(() -> run_program(`$node $check $(joinpath(dir, "printing.browser.mjs")) $(joinpath(dir, "printing.wasm"))`), "BROWSER" => browser) == ("main\nfetched 2\n0\ntask on 2\n", "", 0)
        # (every task waits for something that none gives: the main task is told, as it is on the other targets)
        dir = mktempdir()
        compile_executable(StaticRuntime.make_main(wasm_deadlock_program), entry, dir, "deadlock"; target = triple, nthreads = 4, gc = true)
        out, err, code = run_program(`$node $(joinpath(dir, "deadlock.mjs"))`)
        @test out == "before\n" && code == 1 && occursin("deadlock", err)
        # a thread that ends the program ends the thread that waits for it, with its status; and the program ends when its first thread does, with the threads that are still running
        dir = mktempdir()
        compile_executable(StaticRuntime.make_main(() -> (SR = StaticRuntime; t = SR.start_thread(@cfunction(wasm_failing_thread, Ptr{Cvoid}, (Ptr{Cvoid},))); SR.join_thread(t); println("not reached"); 0)), entry, dir, "failing"; target = triple, nthreads = 2, gc = true)
        out, err, code = run_program(`$node $(joinpath(dir, "failing.mjs"))`)
        @test code == 1 && out == "thread says hi\n" && occursin("boom", err)
        dir = mktempdir()
        compile_executable(StaticRuntime.make_main(() -> (t = StaticRuntime.start_thread(@cfunction(wasm_spinning_thread, Ptr{Cvoid}, (Ptr{Cvoid},))); println("main returns"); 0)), entry, dir, "spinning"; target = triple, nthreads = 2, gc = true)
        @test run_program(`$node $(joinpath(dir, "spinning.mjs"))`) == ("main returns\n0\n", "", 0)
    else
        @info "The threads of programs for WebAssembly are not run: no Node.js 24 or later (`STATIC_RUNTIME_NODE`)"
    end
end
