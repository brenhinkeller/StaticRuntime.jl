# Tasks that run to completion (`src/overrides/tasks.jl`): `@async`, `Threads.@spawn`, `Task`, `schedule`, `wait`, `fetch`, `yield`, `Condition`, `Channel`, `@sync`; what is kept for the task that runs (`current_task`,
# `task_local_storage`, `ScopedValue`s), and what the program runs when it ends (`atexit`). The tasks run when something waits, one after another, each to its end, as they would on one thread.

using Base.ScopedValues

const TSV = ScopedValue(1)
const TCOND = Condition()

function tasks_take_a_lock(l)
    r = Ref(0)
    @sync for i in 1:5
        @async lock(() -> r[] += opaque(i), l)
    end
    return r[]
end

function tasks_take_a_semaphore(s)
    r = Ref(0)
    @sync for i in 1:3
        @async Base.acquire(() -> r[] += opaque(i), s)
    end
    return r[]
end

const task_once = Base.OncePerProcess{Int}(() -> opaque(3))
once_value() = task_once()

const task_once_thread = Base.OncePerThread{Vector{Int}}(() -> [opaque(0)])
function thread_values()
    @sync for i in 1:3
        @async push!(task_once_thread(), i)
    end
    return sum(task_once_thread()) * 10 + length(task_once_thread())
end

function scheduled_error()
    ran = Ref(0)
    t = Task(() -> (ran[] = 1; 5))
    schedule(t, ErrorException("stop"); error = true)
    try
        wait(t)
    catch
    end
    return opaque(100) + 10 * ran[] + Int(istaskfailed(t))
end

logging_task() = (@warn "from a task"; 1)
function silent_while_another_logs()
    other = @async logging_task()
    Base.CoreLogging.with_logger(() -> (yield(); @warn "not shown"), Base.CoreLogging.NullLogger())
    wait(other)
    return nothing
end
@eval task_logs(argc::Int, argv::Ptr{Ptr{UInt8}}) = (silent_while_another_logs(); 0)

# (a task that is started from a `catch` has no exception of its own to rethrow)
function rethrow_of_the_task()
    try
        error("outer")
    catch
        t = @async try
            rethrow()
        catch e
            e isa ErrorException ? (println(e.msg); 2) : 3
        end
        return fetch(t)::Int + opaque(0)
    end
    return 0
end

function rethrow_only()
    try
        error("outer")
    catch
        t = @async rethrow()
        try
            wait(t)
        catch
            println(((t.result)::ErrorException).msg)
        end
    end
    return opaque(1)
end

# (a function that gives no value is called like any other: what it throws is what the task fails with)
function only_throws()
    t = @async throw(ArgumentError("thrown by the task"))
    u = @async while true
        error("from a loop")
    end
    for x in (t, u)
        try
            wait(x)
        catch
        end
    end
    println(((t.result)::ArgumentError).msg)
    println(((u.result)::ErrorException).msg)
    return opaque(1)
end

task_cases() = [
    "rethrow in a task started from a catch" => () -> rethrow_of_the_task(),
    "a task that only rethrows, from a catch" => () -> rethrow_only(),
    "a task that only throws"     => () -> only_throws(),
    "rethrow outside a catch"     => () -> (try; rethrow(); catch e; e isa ErrorException ? opaque(1) : 2; end),
    "@async and fetch"            => () -> fetch(@async opaque(1) + 1),
    "Threads.@spawn and fetch"    => () -> fetch(Threads.@spawn opaque(1) + 2),
    "Task, schedule and wait"     => () -> (t = Task(() -> opaque(2)); schedule(t); wait(t); fetch(t)),
    "a task that fails"           => () -> (t = @async error("failed"); try; fetch(t); 0; catch e; e isa TaskFailedException ? opaque(1) : 2; end),
    "the tasks run when the program waits, in order" => () -> (log = Int[]; a = @async push!(log, opaque(1)); b = @async push!(log, 2); push!(log, 0); wait(a); wait(b); log[1] * 100 + log[2] * 10 + log[3]),
    "yield lets a task run"       => () -> (r = Ref(0); @async r[] = opaque(5); yield(); r[]),
    "a task that waits for another" => () -> (b = @async opaque(3); a = @async fetch(b) + 1; fetch(a)),
    "@sync"                       => () -> (r = Ref(0); @sync begin; @async r[] += opaque(1); @async r[] += 10; end; r[]),
    "a Condition"                 => () -> (r = Ref(0); @async (r[] = opaque(4); notify(TCOND)); wait(TCOND); r[]),
    "a Channel"                   => () -> (c = Channel{Int}(2); put!(c, opaque(1)); put!(c, 2); take!(c) + take!(c)),
    "a Channel that a task fills" => () -> (c = Channel{Int}(4) do ch; for i in 1:3; put!(ch, i + opaque(0)); end; end; sum(c)),
    "a Channel with no buffer"    => () -> (c = Channel{Int}(0) do ch; for i in 1:3; put!(ch, i + opaque(0)); end; end; s = 0; for x in c; s += x; end; s),
    "tasks that put and take"     => () -> (c = Channel{Int}(1); p = @async (for i in 1:4; put!(c, i + opaque(0)); end; close(c)); s = 0; for x in c; s += x; end; wait(p); s),
    "current_task"                => () -> (current_task() === current_task() && current_task() isa Task ? opaque(1) : 0),
    "task_local_storage"          => () -> (task_local_storage(:k, opaque(3)); a = task_local_storage(:k)::Int; b = fetch(@async (task_local_storage(:k, 5); task_local_storage(:k)::Int)); a * 10 + b),
    "the task of a task"          => () -> (t = @async current_task(); fetch(t) === t ? opaque(1) : 0),
    "a lock is held and given up" => () -> (l = ReentrantLock(); a = islocked(l); lock(l); lock(l); b = islocked(l); unlock(l); c = islocked(l); unlock(l); d = islocked(l); Int(a) * 1000 + Int(b) * 100 + Int(c) * 10 + Int(d) + opaque(0)),
    "trylock of a held lock"      => () -> (l = ReentrantLock(); lock(l); r = fetch(@async trylock(l)); s = trylock(l); unlock(l); unlock(l); Int(r) * 10 + Int(s) + opaque(0)),
    "unlock of a free lock"       => () -> (try; unlock(ReentrantLock()); 0; catch e; e isa ErrorException ? opaque(1) : 2; end),
    "a lock that tasks take in turn" => () -> tasks_take_a_lock(ReentrantLock()),
    "a Threads.Condition that is waited for" => () -> (c = Threads.Condition(); r = Ref(0); @async lock(() -> (r[] = opaque(4); notify(c)), c); lock(c); lock(c); wait(c); a = islocked(c.lock); unlock(c); unlock(c); r[] * 10 + Int(a) + 100 * Int(islocked(c.lock))),
    "an Event"                    => () -> (e = Base.Event(); r = Ref(0); @async (r[] = opaque(6); notify(e)); wait(e); r[]),
    "a Semaphore"                 => () -> tasks_take_a_semaphore(Base.Semaphore(2)),
    "OncePerProcess in two tasks" => () -> (a = fetch(@async once_value()); a * 10 + once_value()),
    "OncePerThread in tasks"      => () -> thread_values(),
    "an error scheduled on a task that has not started" => () -> scheduled_error(),
    "a task made where the logger is silent" => () -> (t = Base.CoreLogging.with_logger(() -> Task(logging_task), Base.CoreLogging.NullLogger()); schedule(t); fetch(t) + opaque(0)),
    "a ScopedValue"               => () -> TSV[] + opaque(0),
    "with ends"                   => () -> (a = @with(TSV => opaque(2), TSV[]); b = TSV[]; a * 10 + b),
    "with nested"                 => () -> (@with(TSV => opaque(2), (@with(TSV => 3, TSV[]) * 10 + TSV[])) * 10 + TSV[]),
    "with after an error"         => () -> (try; @with(TSV => opaque(9), error("x")); catch; end; TSV[]),
    "a task has the scope that made it" => () -> @with(TSV => opaque(7), fetch(@async TSV[])),
    "setprecision of BigFloat"    => () -> (setprecision(BigFloat, 100) do; Int(round(big(2)^70 / big(3)^10)) % 1000; end),
]

@testset "Tasks and scoped values" begin
    check_cases(task_cases(); batch = false)
end

# what is run when the program ends: the functions of `atexit`, last registered first, by the C library, so for `exit` as well as for the end of `main`, and before the streams are flushed
@eval at_exit_order(argc::Int, argv::Ptr{Ptr{UInt8}}) = (atexit(() -> println("first")); atexit(() -> println("second")); println("main"); 0)
@eval at_exit_state(argc::Int, argv::Ptr{Ptr{UInt8}}) = (x = argc + 6; atexit(() -> println("x = ", x)); println("end"); 0)
@eval at_exit_exit(argc::Int, argv::Ptr{Ptr{UInt8}}) = (atexit(() -> println("hook")); argc < 100 && exit(0); println("not reached"); 0)
@eval at_exit_error(argc::Int, argv::Ptr{Ptr{UInt8}}) = (atexit(() -> println("after the one that fails")); atexit(() -> error("a hook that fails")); println("main"); 0)
@eval at_exit_task(argc::Int, argv::Ptr{Ptr{UInt8}}) = (atexit(() -> println("task: ", fetch(@async 42))); println("main"); 0)

@testset "`atexit`" begin
    @test run_main(at_exit_order) == "main\nsecond\nfirst"
    @test run_main(at_exit_state) == "end\nx = 7"
    @test run_main(at_exit_exit) == "hook"
    @test run_main(at_exit_error) == "main\nafter the one that fails"
    @test run_main(at_exit_task) == "main\ntask: 42"
end

# a program in which nothing can go on stops with a message that says so (in Julia it would wait for ever)
@eval task_deadlock(argc::Int, argv::Ptr{Ptr{UInt8}}) = (c = Channel{Int}(1); println(take!(c)); 0)
@testset "A deadlock is an error" begin
    code, err = run_main_failing(task_deadlock)
    @test code != 0
    @test occursin("deadlock: every task waits for something that no task gives", err)
end

# a task that yields while it holds a lock: the ones that take it wait for it, where the tasks have stacks, as in Julia (where they run to completion they can't, and fail without going into it)
function yield_with_a_lock(step)
    l = ReentrantLock()
    r = Ref(0)
    tasks = [@async(lock(() -> (v = r[]; yield(); r[] = v + step), l)) for i in 1:3]
    for t in tasks
        try
            wait(t)
        catch
            println(((t.result)::ErrorException).msg)
        end
    end
    println(r[], " ", islocked(l))
end
@eval task_contended_lock(argc::Int, argv::Ptr{Ptr{UInt8}}) = (yield_with_a_lock(argc); 0)
# whether the host's programs can have tasks that have a stack of their own (`nthreads = 1`)
const STACKS_HERE = StaticRuntime.can_switch_stacks(StaticRuntime.program_arch(), StaticRuntime.program_system())
# whether the tasks that these tests compile have stacks of their own, by default: `STATIC_RUNTIME_NTHREADS=1` or more (the Core jobs of CI on Linux set it, and so can you) runs all of the tests with `nthreads = 1`; the tests of tasks
# that have stacks are those of that run, and the ones of tasks that run to their end say `nthreads = 0`
const ENV_NTHREADS = something(tryparse(Int, get(ENV, "STATIC_RUNTIME_NTHREADS", "")), 0)
const STACK_TASKS = STACKS_HERE && ENV_NTHREADS >= 1
# the threads that a program has by default (`STATIC_RUNTIME_NTHREADS` of 2 or more is that many, where programs can start threads)
const DEFAULT_NTHREADS = ENV_NTHREADS >= 2 && StaticRuntime.can_start_threads(StaticRuntime.program_arch(), StaticRuntime.program_system()) ? ENV_NTHREADS : STACK_TASKS ? 1 : 0
# (what compares a program with Julia, which has one thread here: the programs that have more are not the same, and these are made with tasks that have stacks and no threads)
const ONE_THREAD = DEFAULT_NTHREADS >= 2 ? (; nthreads = STACKS_HERE ? 1 : 0) : (;)

@testset "A lock that is held by a task that waits" begin
    # (`nthreads = 0`: the tasks run to their end, so the holder is lower on the stack than the one that takes the lock, and is not resumed before it returns)
    lines = split(run_main(task_contended_lock; nthreads = 0), '\n')
    @test count(startswith("deadlock: a lock is held"), lines) == 2
    @test lines[end] == "1 false"
    # (`nthreads = 1`: each task has a stack, and the ones that take the lock wait for the holder, as in Julia)
    if STACK_TASKS
        lines = split(run_main(task_contended_lock), '\n')
        @test count(startswith("deadlock: a lock is held"), lines) == 0
        @test lines[end] == "3 false" # (each took it in turn)
    end
end

# `nthreads`: 0 or 1; the program is told which (a constant), and a program without stacks has no code of them
@testset "The state of a thread is thread-local only with threads" begin
    # (the IR that the runtime links is the same as it was with no threads, unless there are two or more)
    shim = StaticRuntime.Runtime.shim_ir
    @test shim() == shim(0) == shim(1)
    @test !occursin("thread_local", shim(1)) && !occursin("{{", shim(1))
    @test count("thread_local", shim(2)) == 9 # (the exceptions and the dummy task: 8, and the number of the thread)
    # (what else it has: the thread state is set by the first use in a thread, and the function that gives the state to the collector)
    multi = shim(2)
    @test occursin("define hidden ptr @static_tls_roots", multi) && occursin("%ptls.slot", multi)
    multi = replace(multi, "thread_local " => "")
    multi = replace(multi, r"define hidden ptr @static_tls_roots.*?\n}\n"s => "")
    multi = replace(multi, r"  %ptls.slot = [^\n]*\n  store i64 ptrtoint \(ptr @_static_ptls to i64\), ptr %ptls.slot, align 8\n" => "")
    multi = replace(multi, "i64 0, [61 x i64]" => "i64 ptrtoint (ptr @_static_ptls to i64), [61 x i64]")
    @test multi == shim(0)
    LLVM = StaticRuntime.Runtime.LLVM
    LLVM.Context() do _
        for n in (0, 2)
            mod = parse(LLVM.Module, shim(n))
            @test LLVM.verify(mod) === nothing
        end
    end
end

@testset "nthreads" begin
    @test StaticRuntime.program_nthreads() == 0 # (outside of a compilation)
    count_threads() = (println(StaticRuntime.program_nthreads()); 0)
    @test compiled_stdout(count_threads; nthreads = 0) == "0\n0\n"
    STACKS_HERE && @test compiled_stdout(count_threads; nthreads = 1) == "1\n0\n"
    @test compiled_stdout(count_threads) == "$DEFAULT_NTHREADS\n0\n" # (the default)
    # (the tasks of a program with no collector: the table of stacks is not looked at by one, and its entries still have to tell the one that is in use from one that is free)
    STACKS_HERE && @test compiled_stdout(() -> (t1 = @async 1; t2 = @async 2; println(fetch(t1) + fetch(t2)); 0); nthreads = 1, gc = false) == "3\n0\n"
    StaticRuntime.can_start_threads(StaticRuntime.program_arch(), StaticRuntime.program_system()) && @test compile_main(count_threads; nthreads = 2) isa String # (a collector as well: the threads are stopped for it)
    @test_throws ArgumentError compile_main(count_threads; nthreads = -1)
    @test_throws ArgumentError compile_main(count_threads; nthreads = 1, target = "wasm64-unknown-unknown")
end

# Tasks that have a stack of their own (where the program can switch stacks): what they do is what they do in Julia, the order included. They are made to wait, resumed where they were, to hand values to each other and to wait
# for locks and timers, with handlers (`try`) and scopes that are theirs while others run, and with the collector running while they wait (`gc = 3` collects at every third allocation and poisons what it frees, so that a stack that is not looked at
# shows). Where the tasks run to completion (WebAssembly, Windows) these are not the same, and are not tried.
const TASK_SCOPE = Base.ScopedValues.ScopedValue(0)
task_stack_cases() = [
    "yield order"           => () -> (log = Int[]; ts = [@async (push!(log, i); yield(); push!(log, 10i)) for i in 1:3]; foreach(wait, ts); println(log); 0),
    "an unbuffered channel" => () -> (c = Channel{Int}(0); t = @async (for i in 1:4; put!(c, i); println("put ", i); end; close(c)); for x in c; println("took ", x); end; 0),
    "a channel of one"      => () -> (c = Channel{Int}(1); t = @async (for i in 1:3; put!(c, i); println("put ", i); end; close(c)); for x in c; println("took ", x); end; 0),
    "try across a switch"   => () -> (t = @async (try; yield(); error("boom"); catch e; println("caught ", e.msg); end; 7); r = try; yield(); fetch(t); catch e; println("outer ", e); -1; end; println(r); 0),
    "nested try, two tasks" => () -> (a = @async (try; try; yield(); throw(ArgumentError("a")); catch e; println("a inner ", typeof(e)); yield(); rethrow(); end; catch e; println("a outer ", typeof(e)); end); b = @async (try; yield(); error("b"); catch e; println("b ", e.msg); end); wait(a); wait(b); 0),
    "scoped values"         => () -> (t = Base.ScopedValues.@with TASK_SCOPE => 5 @async (println("in task ", TASK_SCOPE[]); yield(); println("after yield ", TASK_SCOPE[]); TASK_SCOPE[]); println("main ", TASK_SCOPE[]); r = Base.ScopedValues.@with TASK_SCOPE => 9 (yield(); TASK_SCOPE[]); println(fetch(t)::Int, " ", r); 0),
    "500 tasks"             => () -> (s = Ref(0); ts = [@async (yield(); s[] += i) for i in 1:500]; foreach(wait, ts); println(s[]); 0),
    "sleep order"           => () -> (log = Int[]; a = @async (sleep(0.03); push!(log, 1)); b = @async (sleep(0.01); push!(log, 2)); c = @async (sleep(0.02); push!(log, 3)); wait(a); wait(b); wait(c); println(log); 0),
    "a lock that waits"     => () -> (l = ReentrantLock(); log = Int[]; lock(l); t = @async (lock(l); push!(log, 2); unlock(l)); yield(); push!(log, 1); unlock(l); wait(t); println(log); 0),
    "fetch of a failure"    => () -> (t = @async error("oops"); r = try; fetch(t); catch e; e isa TaskFailedException ? "failed: " * e.task.result.msg : "other"; end; println(r); 0),
    "a condition"           => () -> (c = Condition(); log = Int[]; t = @async (wait(c); push!(log, 2)); yield(); push!(log, 1); notify(c); wait(t); println(log); 0),
    "1000 hand-offs"        => () -> (c = Channel{Int}(1); p = @async (for i in 1:1000; put!(c, i); end; close(c)); s = 0; for x in c; s += x; end; println(s); 0),
    "the collector, with tasks that wait" => () -> (ts = [@async (v = [string(i, "-", j) for j in 1:50]; yield(); GC.gc(); yield(); sum(length, v)) for i in 1:40]; println(sum(t -> fetch(t)::Int, ts)); GC.gc(); 0),
    "allocating across switches" => () -> (c = Channel{String}(2); p = @async (for i in 1:300; put!(c, repeat("x", i % 17 + 1)); end; close(c)); n = 0; for s in c; n += length(s); end; println(n); 0),
    "@sync"                 => () -> (log = Int[]; @sync begin; for i in 1:3; @async (yield(); push!(log, i)); end; end; println(sort(log)); 0),
    "a Semaphore"           => () -> (s = Base.Semaphore(2); log = Int[]; ts = [@async (Base.acquire(s); push!(log, i); yield(); Base.release(s)) for i in 1:5]; foreach(wait, ts); println(sort(log)); 0),
    "an Event"              => () -> (e = Base.Event(); log = Int[]; t = @async (wait(e); push!(log, 2)); yield(); push!(log, 1); notify(e); wait(t); println(log); 0),
    "Threads.@spawn"        => () -> (t = Threads.@spawn sum(1:100); println(fetch(t)); 0),
    "timedwait"             => () -> (x = Ref(false); @async (sleep(0.01); x[] = true); println(timedwait(() -> x[], 1.0; pollint = 0.005), " ", timedwait(() -> false, 0.02; pollint = 0.005)); 0),
    "a Timer that is waited for" => () -> (t = Timer(0.02); a = isopen(t); wait(t); wait(t); println(a, " ", isopen(t)); 0),
    "a Timer that has an interval" => () -> (t = Timer(0.01; interval = 0.01); for _ in 1:3; wait(t); end; println(isopen(t)); close(t); println(isopen(t)); 0),
    "a Timer that is closed while it is waited for" => () -> (t = Timer(30); @async (sleep(0.01); close(t)); r = try; wait(t); "set"; catch e; e isa EOFError ? "closed" : "other"; end; println(r); 0),
    "a Timer with a function" => () -> (n = Ref(0); t = Timer(_ -> n[] += 1, 0.01; interval = 0.01); sleep(0.3); close(t); println(n[] >= 3, " ", isopen(t)); 0),
]
# (what Julia says on the standard error of a timer function that fails has the stack of the error, which a program does not have: the message, and that the function is not called again, are what is the same)
timer_function_that_fails() = (n = Ref(0); t = Timer(_ -> (n[] += 1; error("stop")), 0.01; interval = 0.01); sleep(0.1); close(t); println(n[]); 0)
@testset "A function of a Timer that fails" begin
    if STACK_TASKS
        out, err = IOBuffer(), IOBuffer()
        run(pipeline(`$(compile_main(timer_function_that_fails))`; stdout = out, stderr = err))
        @test String(take!(out)) == "1\n0\n"
        @test startswith(String(take!(err)), "Error in Timer: stop\n")
    else
        @test true
    end
end
@testset "Tasks that have a stack" begin
    if STACK_TASKS
        check_cases(task_stack_cases())
        @testset "the collector at every third allocation" begin
            check_cases(task_stack_cases(); gc = 3)
        end
    else
        @test true
    end
end

# The random numbers of a task are Julia's (with `nthreads = 1`): a task takes its state from the one that makes it, and seeded numbers are the same task by task
function threaded_rng()
    Random.seed!(5)
    r = zeros(2)
    Threads.@threads for i in 1:2
        r[i] = rand()
    end
    println(r)
    println(rand())
    return 0
end
task_rng_cases() = [
    "a task, and its parent after it"   => () -> (Random.seed!(1); t = @async rand(3); println(fetch(t)); println(rand(3)); 0),
    "tasks of tasks, with a yield"      => () -> (Random.seed!(7); ts = [@async (u = @async rand(2); yield(); (rand(2), fetch(u)::Vector{Float64})) for _ in 1:3]; for t in ts; println(fetch(t)); end; println(rand()); 0),
    "many numbers"                      => () -> (Random.seed!(3); t = @async rand(1000); println(sum(fetch(t))); println(sum(rand(1000))); 0),
    "integers and a shuffle"            => () -> (Random.seed!(11); t = @async (rand(1:100, 5), Random.shuffle(1:6)); println(fetch(t)); println(rand(UInt8, 4)); 0),
    "Threads.@threads"                  => threaded_rng,
    "tasks that are not seeded differ"  => () -> (a = fetch(@async rand(UInt64)); b = fetch(@async rand(UInt64)); println(a != b); 0),
    "a task is seeded by itself"        => () -> (t = @async (Random.seed!(2); rand(2)); println(fetch(t)); Random.seed!(2); println(rand(2)); 0),
    "errormonitor makes a task"          => () -> (Random.seed!(4); t = @async 1; errormonitor(t); wait(t); println(rand(2)); 0),
]
@testset "The random numbers of tasks" begin
    if STACK_TASKS
        # (the numbers are Julia's: `wide_rng`, which is on with `optimize`, makes others, which are reproducible but not Julia's, see test/core/wide_rng.jl)
        check_cases(task_rng_cases(); wide_rng = false, ONE_THREAD...)
    else
        @test true
    end
end

# The stack of a task is freed when the task has ended, and when nothing refers to the task (a task that waits for what nothing else can give: it is garbage, as it is in Julia), and the stack of one that is referred to is kept, and looked at
# by the collector. (The number of stacks is what the program says: the table of them is the program's.)
task_abandoned() = (for round in 1:20; for i in 1:50; c = Condition(); @async wait(c); end; yield(); GC.gc(); end; println(StaticRuntime.task_stack_count() < 200); 0)
task_kept() = (c = Condition(); log = Int[]; ts = [@async (wait(c); push!(log, i)) for i in 1:30]; yield(); GC.gc(); GC.gc(); notify(c); foreach(wait, ts); println(sort(log) == collect(1:30)); println(StaticRuntime.task_stack_count() < 5); 0)
# (what is done with the number that the call gives is a call that is not inlined: with `1 + task_deep(n - 1)` the optimizer of LLVM makes the recursion a loop, which does not go past the end of a stack)
@noinline task_deeper(n::Int) = n + 1
task_deep(n::Int) = n == 0 ? 0 : task_deeper(task_deep(n - 1))
@testset "The stacks of tasks are freed, and guarded" begin
    if STACK_TASKS
        @test split(compiled_stdout(task_abandoned)) == ["true", "0"]
        @test split(compiled_stdout(task_kept)) == ["true", "true", "0"]
        @test split(compiled_stdout(task_kept; gc = 3)) == ["true", "true", "0"]
        # (a task that goes past the end of its stack stops on the page that is not there, and does not write below it. The program is run as it is, and not by `static_status`: the crash is what is expected here, and `static_status` shows
        # where a program crashed, with the whole of its backtrace, which for a recursion that does not end is hundreds of thousands of frames)
        exe = compile_main(() -> (t = @async task_deep(Base.inferencebarrier(300_000_000)); println(fetch(t)); 0))
        p = run(pipeline(ignorestatus(`$exe`); stdout = devnull, stderr = devnull))
        @test !success(p) && p.termsignal != 0
    else
        @test true
    end
end

# what the tasks of a program write to the standard error: `errormonitor`, and the log
function monitored_tasks()
    a = errormonitor(@async error("seen"))
    b = @async error("seen later")
    try
        wait(b)
    catch
    end
    errormonitor(b)
    errormonitor(@async 1)
    try
        wait(a)
    catch
    end
    return nothing
end
@eval task_monitor(argc::Int, argv::Ptr{Ptr{UInt8}}) = (monitored_tasks(); 0)
@testset "The errors of a task" begin
    code, err = run_main_failing(task_monitor)
    @test code == 0
    @test sort(split(strip(err), '\n')) == ["UNHANDLED TASK ERROR: seen", "UNHANDLED TASK ERROR: seen later"]
    code, err = run_main_failing(task_logs) # (a `NullLogger` silences what is in it, and not what another task logs meanwhile)
    @test code == 0
    @test occursin("from a task", err) && !occursin("not shown", err)
end

# the initializer of a value that is made once yields, and another task asks for the value: it can't wait, and the initializer is not run again
const yielding_once = Base.OncePerProcess{Int}(() -> (println("initializer"); yield(); 1))
const yielding_once_thread = Base.OncePerThread{Int}(() -> (println("initializer"); yield(); 1))
function ask_twice(once)
    tasks = [@async(once()) for i in 1:3]
    for t in tasks
        try
            println(fetch(t))
        catch
            println("refused")
        end
    end
end
@eval task_once_process(argc::Int, argv::Ptr{Ptr{UInt8}}) = (ask_twice(yielding_once); 0)
@eval task_once_per_thread(argc::Int, argv::Ptr{Ptr{UInt8}}) = (ask_twice(yielding_once_thread); 0)
@testset "A value that is made once, asked for while it is made" begin
    for main in (task_once_process, task_once_per_thread)
        @test split(run_main(main), '\n') == ["initializer", "1", "refused", "refused"]
    end
end

# a package's per-thread scratch (PureBLAS's, for one), and a value that is made once
const once_thread = Base.OncePerThread{Vector{Int}}(() -> fill(7, 3))
const once_process = Base.OncePerProcess{Vector{Int}}(() -> fill(5, 2))

function threads_sum(s)
    Threads.@threads for i in 1:10
        Threads.atomic_add!(s, i)
    end
    return s[]
end

@testset "Threads" begin
    check_cases([
        "nthreads"              => () -> Threads.nthreads(),
        "@threads"              => () -> (s = Threads.Atomic{Int}(0); threads_sum(s)),
        "OncePerThread"         => @opaque(() -> sum(once_thread()) + length(once_thread())),
        "OncePerProcess"        => @opaque(() -> sum(once_process()) + length(once_process())),
    ]; folded_ok = ("nthreads",), ONE_THREAD...) # (the number of threads is the same for the whole run: a constant)
end