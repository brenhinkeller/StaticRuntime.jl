# Threads (`nthreads >= 2`, `src/overrides/threads.jl`): OS threads that a program starts, each with the state of its own (the handlers and exceptions, the dummy task, and the chunk that the
# allocator that does not collect cuts objects from). The tasks, locks and shared objects of the program are tested below; the threads here touch only what they allocate and the slot of the result that they are given.
# (The hosts where `can_start_threads`: macOS, Linux and Windows.)

const THREADS_HERE = StaticRuntime.can_start_threads(StaticRuntime.program_arch(), StaticRuntime.program_system())

# what a thread does: allocates arrays that are its own, writes what only it would write, and checks that the others did not write over them (the chunks of two threads that overlapped would
# show); throws and catches (its own handlers); and says its number and the number of its work in the slot that it is given
function thread_work(arg::Ptr{Cvoid})::Ptr{Cvoid}
    slots = Ptr{Int}(arg)
    me = Threads.threadid()
    arrays = Vector{Vector{Int}}(undef, 200)
    for i in 1:200
        a = Vector{Int}(undef, 16)
        fill!(a, me * 1000 + i)
        arrays[i] = a
    end
    good = true
    caught = 0
    for round in 1:50
        for i in 1:200
            a = arrays[i]
            for x in a
                x == me * 1000 + i || (good = false)
            end
            b = Vector{Int}(undef, 16) # (more of them, while the others do the same)
            fill!(b, -me)
        end
        try
            round % 2 == 0 ? throw(ArgumentError("thread")) : error("thread")
        catch e
            caught += 1
        end
    end
    unsafe_store!(slots, me, 2me - 1)
    unsafe_store!(slots, good && caught == 50 ? 1 : 0, 2me)
    return C_NULL
end

function threads_program()
    n = Threads.nthreads()
    slots = Ptr{Int}(ccall(:calloc, Ptr{Cvoid}, (Csize_t, Csize_t), 2n + 2, 8))
    println("first: ", Threads.threadid(), " of ", n)
    work = @cfunction(thread_work, Ptr{Cvoid}, (Ptr{Cvoid},))
    threads = [StaticRuntime.start_thread(work, Ptr{Cvoid}(slots)) for _ in 2:n]
    thread_work(Ptr{Cvoid}(slots)) # (the first thread does the same)
    foreach(StaticRuntime.join_thread, threads)
    ids = [unsafe_load(slots, 2i - 1) for i in 1:n]
    println("numbers: ", ids)
    println("good: ", [unsafe_load(slots, 2i) for i in 1:n])
    return 0
end

@testset "Threads" begin
    if THREADS_HERE
        @testset "a program that starts threads" begin
            out = compiled_stdout(threads_program; nthreads = 4, gc = false)
            @test out == "first: 1 of 4\nnumbers: [1, 2, 3, 4]\ngood: [1, 1, 1, 1]\n0\n"
        end
        @testset "the same program with one thread starts none" begin
            @test compiled_stdout(threads_program; nthreads = 1) == "first: 1 of 1\nnumbers: [1]\ngood: [1]\n0\n"
        end
    end
    @testset "what a program may ask for" begin
        # (and a collector: with the threads each is stopped for a collection, and the output is the same)
        THREADS_HERE && @test compiled_stdout(threads_program; nthreads = 4) == "first: 1 of 4\nnumbers: [1, 2, 3, 4]\ngood: [1, 1, 1, 1]\n0\n"
        # (where there are threads: AArch64 and x86-64 on macOS and Linux, x86-64 on Windows, and WebAssembly, which has workers; and not Windows on AArch64, where the stacks of tasks are not made)
        @test StaticRuntime.can_start_threads(:x86_64, StaticRuntime.Windows()) && !StaticRuntime.can_start_threads(:aarch64, StaticRuntime.Windows())
    end
end

# What threads wait and signal with (`lock_word!`, `park` and `wake`: runtime/shims.jl, `thread_sync_ir`): a spin lock keeps a count right that three threads and this one all change, a thread that waits for a word is woken
# by another that changes it, a wait that has a time ends when it has gone by, and one for a word that is not the one that it is told returns at once.
function sync_counter_work(arg::Ptr{Cvoid})::Ptr{Cvoid}
    m = Ptr{UInt}(arg)
    for _ in 1:20000
        StaticRuntime.lock_word!(m + 8)
        unsafe_store!(m, unsafe_load(m, 3) + 1, 3)
        StaticRuntime.unlock_word!(m + 8)
    end
    return C_NULL
end

function sync_waker(arg::Ptr{Cvoid})::Ptr{Cvoid}
    m = Ptr{UInt}(arg)
    sleep(0.05)
    unsafe_store!(Ptr{UInt32}(m), UInt32(1))
    StaticRuntime.wake(Ptr{UInt32}(m))
    return C_NULL
end

function sync_program()
    m = Ptr{UInt}(ccall(:calloc, Ptr{Cvoid}, (Csize_t, Csize_t), 8, 8))
    work = @cfunction(sync_counter_work, Ptr{Cvoid}, (Ptr{Cvoid},))
    ts = [StaticRuntime.start_thread(work, Ptr{Cvoid}(m)) for _ in 2:4]
    sync_counter_work(Ptr{Cvoid}(m))
    foreach(StaticRuntime.join_thread, ts)
    println("counter ", unsafe_load(m, 3))
    flag = Ptr{UInt32}(m)
    w = StaticRuntime.start_thread(@cfunction(sync_waker, Ptr{Cvoid}, (Ptr{Cvoid},)), Ptr{Cvoid}(m))
    t0 = time_ns()
    while unsafe_load(flag) == UInt32(0)
        StaticRuntime.park(flag, UInt32(0))
    end
    waited = (time_ns() - t0) / 1e6
    StaticRuntime.join_thread(w)
    println("woken after 40 ms, and not much later: ", 40 <= waited < 2000)
    t1 = time_ns()
    StaticRuntime.park(Ptr{UInt32}(m + 32), UInt32(0), UInt64(30_000_000))
    println("timed out after 25 ms, and not much later: ", 25 <= (time_ns() - t1) / 1e6 < 1000)
    t2 = time_ns()
    StaticRuntime.park(flag, UInt32(0))
    println("no wait: ", (time_ns() - t2) / 1e6 < 20)
    return 0
end

# Tasks on the threads (`overrides/tasks.jl`, "Threads"): `Threads.@spawn` puts the tasks on the threads in turn, from the one after the one that spawns (a thread that has nothing to run may take one that has not started from another,
# so which thread runs a task is not the one that it was put on, and the program says only that it is one of the threads), and `@async` keeps them on the thread that makes them
function spawn_program()
    println("on ", Threads.threadid(), " of ", Threads.nthreads())
    ts = [Threads.@spawn (Threads.threadid() * 100 + i) for i in 1:6]
    spawned = [fetch(t)::Int for t in ts]
    println("spawned ", all(i -> 1 <= spawned[i] ÷ 100 <= 4 && spawned[i] % 100 == i, 1:6))
    println("async on ", fetch(@async Threads.threadid()))
    # a task that waits for another, on other threads (the first is woken from the inbox of its thread)
    a = Threads.@spawn (sleep(0.02); Threads.threadid())
    b = Threads.@spawn (fetch(a) * 10 + Threads.threadid())
    c = fetch(b)
    println("chain: ", 1 <= c ÷ 10 <= 4 && 1 <= c % 10 <= 4)
    return 0
end

@testset "Threads that wait and signal" begin
    if THREADS_HERE
        out = compiled_stdout(sync_program; nthreads = 5, gc = false)
        @test out == "counter 80000\nwoken after 40 ms, and not much later: true\ntimed out after 25 ms, and not much later: true\nno wait: true\n0\n"
    end
end

@testset "Tasks on threads" begin
    if THREADS_HERE
        exe = compile_main(spawn_program; nthreads = 4, gc = false)
        want = "on 1 of 4\nspawned true\nasync on 1\nchain: true\n0\n"
        for _ in 1:20 # (what is not right shows in some of the runs)
            @test read(`$exe`, String) == want
        end
    end
end

# Locks, channels, `@threads` and deadlocks across the threads: a `ReentrantLock` keeps a count right that tasks on all the threads change, a `Channel` hands values from a task on one thread to the main task, `@threads` runs
# the shares of the loop on the threads (`:static` keeps share `i` on thread `i`), and when every task on every thread waits for something that none gives, the main task is told
function lock_program()
    l = ReentrantLock()
    n = Ref(0)
    ts = [Threads.@spawn (for _ in 1:2000; lock(l); try; n[] += 1; finally; unlock(l); end; end) for _ in 1:8]
    foreach(wait, ts)
    println("locked count ", n[])
    return 0
end

function channel_program()
    c = Channel{Int}(2)
    t = Threads.@spawn (for i in 1:100; put!(c, i); end; close(c))
    s = 0
    for x in c
        s += x
    end
    println("channel sum ", s)
    return 0
end

function deadlock_program()
    c = Channel{Int}(0)
    println("before")
    take!(c)
    println("after")
    return 0
end

function for_program()
    n = 1000
    a = zeros(Int, n)
    ids = zeros(Int, n)
    Threads.@threads for i in 1:n
        a[i] = i * i
        ids[i] = Threads.threadid()
        t0 = time_ns() # (some work for each: threads that have nothing to run take the tasks of the others, and a loop that is done at once is done by few)
        while time_ns() - t0 < 100_000
        end
    end
    # (more than one thread did some of it: how many of the four is up to the machine, as a thread that has not started yet when the others have taken the tasks does none, which a CI runner with few cores does)
    println("sum ", sum(a), " threads used ", length(unique(ids)) >= 2 ? "many" : "one")
    b = zeros(Int, 40)
    tid = zeros(Int, 40)
    Threads.@threads :static for i in 1:40
        b[i] = i
        tid[i] = Threads.threadid()
    end
    println("static: ", sum(b), " ", tid[1], " ", tid[11], " ", tid[21], " ", tid[31], " ", tid[40])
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

@testset "Locks, channels and loops on threads" begin
    if THREADS_HERE
        for (program, want) in ((lock_program, "locked count 16000\n0\n"), (channel_program, "channel sum 5050\n0\n"),
                                (for_program, "sum 333833500 threads used many\nstatic: 820 1 2 3 4 4\ncomposite\n0\n"))
            exe = compile_main(program; nthreads = 4, gc = false)
            for _ in 1:10
                @test read(`$exe`, String) == want
            end
        end
        exe = compile_main(deadlock_program; nthreads = 4, gc = false)
        out, err = tempname(), tempname()
        p = run(ignorestatus(pipeline(`$exe`; stdout = out, stderr = err)))
        @test p.exitcode == 1
        @test read(out, String) == "before\n"
        @test occursin("deadlock", read(err, String))
    end
end

# The objects that the program shares between threads: the symbols that threads make (one for a name), the context of a match for each thread, and the functions of `atexit`
function shared_program()
    ts = [Threads.@spawn begin
        ok = 0
        for i in 1:300
            ok += Symbol("name", i % 50) === Symbol("name", i % 50)
            m = match(r"(\d+)-(\w+)", "id $(i)-x$(i)")
            ok += m !== nothing && m[1] == string(i)
        end
        ok
    end for _ in 1:8]::Vector{Task}
    total = 0
    for t in ts
        total += fetch(t)::Int
    end
    println("ok ", total, " of ", 8 * 600)
    a = [Symbol("shared", i) for i in 1:50]
    b = fetch(Threads.@spawn [Symbol("shared", i) for i in 1:50])::Vector{Symbol}
    println("same symbols ", all(a .=== b))
    atexit(() -> println("bye"))
    return 0
end

@testset "State that threads share" begin
    if THREADS_HERE
        exe = compile_main(shared_program; nthreads = 4, gc = false, regexes = ["(\\d+)-(\\w+)"])
        for _ in 1:20
            @test read(`$exe`, String) == "ok 4800 of 4800\nsame symbols true\n0\nbye\n"
        end
    end
end

# The collector with threads (runtime/heap.jl, "threads"): a collection stops the other threads where they allocate, wait for a lock or for work (or are in a call that waits), looks at their stacks and registers, and
# lets them go on. A collection every few hundred allocations (`gc = 400`) finds what a thread that was not stopped, or stacks and registers that were not looked at, would have freed: all the objects of every program here are still
# right at the end. (A hang is a thread that a collection waits for that does not stop, or a thread that waits for the lock of one that is stopped.)
function churn_work(arg::Ptr{Cvoid})::Ptr{Cvoid}
    keep = Vector{Vector{Int}}()
    for i in 1:6000
        v = fill(i, 20)
        i % 10 == 0 && push!(keep, v)
    end
    all(j -> keep[j] == fill(j * 10, 20), eachindex(keep)) || println("corrupt")
    return C_NULL
end

function churn_program()
    work = @cfunction(churn_work, Ptr{Cvoid}, (Ptr{Cvoid},))
    ts = [StaticRuntime.start_thread(work) for _ in 2:4]
    churn_work(C_NULL)
    foreach(StaticRuntime.join_thread, ts)
    println("done")
    return 0
end

function alloc_tasks_program()
    ts = [Threads.@spawn begin
        keep = Vector{Vector{Int}}()
        for i in 1:3000
            v = fill(i, 30)
            i % 10 == 0 && push!(keep, v)
            i % 500 == 0 && yield()
        end
        all(j -> keep[j] == fill(j * 10, 30), eachindex(keep)) ? 1 : 0
    end for _ in 1:8]::Vector{Task}
    total = 0
    for t in ts
        total += fetch(t)::Int
    end
    println("tasks ok ", total, " of 8")
    return 0
end

# A timer is made on one thread, and waited for and closed from tasks on others: the waiter is woken by the close, with an error, and the timer with an interval is set by its ticks until it is closed
function timer_program()
    c = Timer(30)
    w = Threads.@spawn (try; wait(c); 0; catch e; e isa EOFError ? 1 : 2; end)::Int
    t = Timer(0.01; interval = 0.01)
    for _ in 1:3
        wait(t)
    end
    Threads.@spawn close(c)
    r = fetch(w)::Int
    close(t)
    println("timers: ", r, " ", isopen(t), " ", isopen(c))
    return 0
end

# the command that runs `exe` and is stopped after a minute (where there is `perl`: on Windows its `exec` goes through a shell, which takes the backslashes of the path for escapes, and the job of CI has a limit of its own)
alarmed(exe) = Sys.iswindows() ? `$exe` : `perl -e "alarm 60; exec @ARGV" $exe`

@testset "The collector with threads" begin
    if THREADS_HERE
        cases = ((churn_program, "done\n0\n", ()), (alloc_tasks_program, "tasks ok 8 of 8\n0\n", ()), (lock_program, "locked count 16000\n0\n", ()),
                 (channel_program, "channel sum 5050\n0\n", ()), (timer_program, "timers: 1 false false\n0\n", ()), (spawn_program, "on 1 of 4\nspawned true\nasync on 1\nchain: true\n0\n", ()),
                 (for_program, "sum 333833500 threads used many\nstatic: 820 1 2 3 4 4\ncomposite\n0\n", ()),
                 (shared_program, "ok 4800 of 4800\nsame symbols true\n0\nbye\n", (regexes = ["(\\d+)-(\\w+)"],)))
        for (program, want, options) in cases, gc in (true, 400)
            exe = compile_main(program; nthreads = 4, gc, options...)
            for _ in 1:5
                # (what the program said on stderr and how it ended is kept, for the run that fails: a crash is a signal, and a hang is the alarm)
                out, err, proc = Pipe(), IOBuffer(), nothing
                proc = run(pipeline(ignorestatus(alarmed(exe)); stdout = out, stderr = err); wait = false)
                close(out.in)
                text = read(out, String)
                wait(proc)
                @test text == want
                text == want || @info "The program did not finish" program gc exit = proc.exitcode signal = proc.termsignal stdout = text stderr = String(take!(err))
                # (a crash that is rare: run again under the debugger until it happens, and the log has where)
                text != want && proc.termsignal != 0 && Sys.islinux() && StaticRuntime.crash_backtrace_repeated(exe)
            end
        end
    end
end

# A thread that waits in a call of libc (here a read of the standard input, which stays open for a few seconds) is where a
# collection goes on without it: the collections of another thread do not wait for the read.
function blocked_reader_program()
    c = Ref(0)
    t = Threads.@spawn (c[] = Int(read(StaticRuntime.STDIN, UInt8)); nothing)
    t0 = time_ns()
    acc = 0
    for _ in 1:200
        v = [string(i) for i in 1:1000]
        acc += length(v)
        GC.gc()
        GC.safepoint()
    end
    println(acc, " ", (time_ns() - t0) < 2_000_000_000 ? "fast" : "slow")
    return 0
end

@testset "A collection does not wait for a thread in a blocking call" begin
    if THREADS_HERE
        exe = compile_main(blocked_reader_program; nthreads = 2, gc = true)
        io = open(pipeline(`sh -c "sleep 6"`, ignorestatus(alarmed(exe))), "r")
        out = read(io, String)
        wait(io)
        @test out == "200000 fast\n0\n"
    end
end

# Finalizers that threads register at the same time (one list of finalizers per site is shared by them, and a collection that a registration starts must not run
# the finalizers on that thread before it is done: they wait). Each finalizer counts its object; none is lost (the collector is conservative: a few of the last
# may live) and none runs twice.
mutable struct ThrFin; id::Int; end
const THR_FIN_SEEN = [Threads.Atomic{Int}(0) for _ in 1:4000]
@noinline function register_finalizers(me::Int)
    for i in 1:1000
        r = ThrFin((me - 1) * 1000 + i)
        finalizer(x -> (Threads.atomic_add!(THR_FIN_SEEN[x.id], 1); nothing), r)
    end
end
function finalizer_work(arg::Ptr{Cvoid})::Ptr{Cvoid}
    register_finalizers(Threads.threadid())
    return C_NULL
end
function finalizer_threads_program()
    work = @cfunction(finalizer_work, Ptr{Cvoid}, (Ptr{Cvoid},))
    ts = [StaticRuntime.start_thread(work) for _ in 2:4]
    finalizer_work(C_NULL)
    foreach(StaticRuntime.join_thread, ts)
    for _ in 1:3
        GC.gc()
    end
    ran = count(a -> a[] >= 1, THR_FIN_SEEN)
    twice = count(a -> a[] > 1, THR_FIN_SEEN)
    println("twice ", twice, " most ran ", ran >= 3900)
    return 0
end

@testset "Finalizers that are registered by threads" begin
    if THREADS_HERE
        for gc in (true, 400)
            exe = compile_main(finalizer_threads_program; nthreads = 4, gc)
            for _ in 1:5
                out = read(pipeline(ignorestatus(alarmed(exe)); stderr = devnull), String)
                @test out == "twice 0 most ran true\n0\n"
            end
        end
    end
end

# `errormonitor` of tasks that fail on other threads than the one that asked: each is said when it ends
function monitor_threads_program()
    ts = Task[]
    for i in 1:8
        t = Threads.@spawn error("boom")
        errormonitor(t)
        push!(ts, t)
    end
    for t in ts
        try
            wait(t)
        catch
        end
    end
    println("waited")
    return 0
end

@testset "errormonitor of a task on another thread" begin
    if THREADS_HERE
        exe = compile_main(monitor_threads_program; nthreads = 4)
        err = Pipe()
        out = read(pipeline(`$exe`; stderr = err), String)
        close(err.in)
        @test out == "waited\n0\n"
        @test count("UNHANDLED TASK ERROR: boom", read(err, String)) == 8
    end
end
