# Tasks: `@async`, `Threads.@spawn`, `Task`, `schedule`, `wait`, `fetch`, `yield`, `yieldto`, `sleep`, `Condition`, `Channel`, and the locks that wait, in a program that has one thread.
#
# A `Task` is an object like any other here (made by `make_task`: its `code` is the function that it runs), and `current_task()` is the one that is running (the main one, made when it is first asked for, is a `Task` that has
# no code). A task that is scheduled (`schedule`, `@async`, `Threads.@spawn`: `enq_work`) waits in a queue.
#
# With `nthreads = 1`, where the program can switch stacks (`have_stacks()`: AArch64 and x86-64, not AArch64 on Windows), a task has a stack of its own, and `wait()` is Julia's: the task that waits gives the thread to the next one of the queue (a switch of
# stacks: `static_swap_context`, which keeps the registers of the stack that it leaves on it), and goes on when something schedules it again. A task that ends gives the thread to the next one, and its stack is freed by it. The order is
# the order of Julia's scheduler on one thread, and a task is resumed wherever it was, so a producer and a consumer that hand a value to each other many times, a lock that is waited for, and a `Channel` that makes `put!` wait are what
# they are in Julia. A task that waits while nothing is scheduled and no `sleep` is pending is a deadlock, which is an error here (in Julia it waits for ever), told to the task that waits. What a switch keeps of a task that it leaves
# is what the runtime has of the task: the handlers of the `try`s that it is in, the exceptions that it is handling, and its scope (`static_task_save`, `static_task_load`). The stacks of the tasks that wait are looked at by the collector
# (the table of `TASK_STACKS`), from where they were left to their bases.
#
# With `nthreads = 0` (the default), or where it can not (WebAssembly: where a program with threads has them, each thread waits for work and runs the tasks that are put on it, each to its end, in `threaded_nested_wait`), the tasks run to completion, on the stack of the one that waits (`nested_wait`): they run when something waits, in the order that they were scheduled, and a task that waits, `yield`s or
# `sleep`s goes on only when those that it ran have returned (so the order of the tasks that wait is the reverse of the order in which they stopped, a `Channel` holds all that is put in it, and a lock that is held by a task that waits
# can not be waited for). A program in which tasks hand values to each other many times stops with a message that says so, as does one in which every task waits for something that none gives (a deadlock).
#
# (`Task` has fields for what Julia's scheduler keeps in them: `last_started_running_at` says that it was started, here, and `sticky` that it stays on the thread that schedules it (`@async`; `Threads.@spawn` makes a task that is not); `invoked`, which is for the runtime of
# Julia, keeps the `TaskContext` of a task that has a stack.)

# whether a program for the architecture and the system can switch stacks: the registers that a function keeps are those of AArch64, of the System V ABI of x86-64, and of the ABI of Windows (x86-64)
can_switch_stacks(arch::Symbol, system::System) = arch === :x86_64 || (arch === :aarch64 && !(system isa Windows))

# whether a program for the architecture and the system can have threads: those that can switch stacks, with the threads of the library of the system (cosmopolitan has its own), and WebAssembly's
can_start_threads(arch::Symbol, system::System) = can_switch_stacks(arch, system) && !(system isa Linux{:cosmo})
# (WebAssembly has threads that are workers on a memory that they share, and no stacks to switch: a thread there runs the tasks that are put on it to their ends. See `src/runtime/wasm/`)
can_start_threads(::Symbol, ::WebAssembly) = true

# whether a task has a stack of its own: `nthreads = 1` was asked for (`program_nthreads()`), and the program can switch stacks. Without it the tasks run to completion (`nested_wait`)
have_stacks() = program_nthreads() >= 1 && can_switch_stacks(program_arch(), program_system())

# the stack of a task, its place in the table that the collector looks at, and the state that a switch kept of it
mutable struct TaskContext
    slot::Int            # its entry of the table of stacks
    base::UInt           # the highest address of its stack (of the thread's, for the main task)
    current_base::UInt   # what the collector is told when it runs (0 for the stack of the thread, which it knows)
    stack::Ptr{UInt8}    # the memory of the stack (null for the stack of the thread)
    saved::Vector{Any}   # the state of the exceptions and of the scope while it waits (words: in memory that the collector looks in, as the exceptions are not referred to by anything else)
end

# the tasks that wait to run, and the one that runs (`nothing`: the main task, which has not been asked for)
mutable struct Scheduler
    const runqueue::Vector{Task}
    current::Union{Nothing, Task}
    main::Union{Nothing, Task}
    const timers::Vector{Tuple{UInt64, Task}} # (when a task that `sleep`s goes on, in the order of the times)
    table::Ptr{UInt}     # { number of entries, (saved stack pointer or 0, base of the stack)... } (what the collector is given)
    capacity::Int
    const free::Vector{Int}
    dying::Union{Nothing, TaskContext} # (the stack of a task that has ended: freed by the one that runs next)
    const spare::Vector{Ptr{UInt8}} # (stacks of tasks that have ended, with their guards on: the next task that needs one takes it, which saves the calls to the system that map and unmap a stack)
    # with threads (`nthreads >= 2`) each thread has a scheduler of its own: the tasks that other threads schedule for it are put in its inbox
    const inbox::Vector{Task}
    const spawned::Vector{Task} # (the tasks that were put on the thread and have not started: those that another thread may take. The first is at `spawned_head`)
    spawned_head::Int
    const sync::Memory{UInt} # the lock of the inbox (a word), the count of what is put in it (a 32-bit word: what a thread that has nothing to run waits on), whether the thread is idle (1: nothing to run, no timer, inbox empty), and whether it is parked, or about to be (1: a task that is put on it has to wake it)
    idle::Union{Nothing, Task} # the task that runs when there is none that can: it waits for work (made when it is first needed)
    rr::Int                  # (where the next task that is not sticky is put)
    started::Bool            # (the thread is running: the first is, the others are started when the first task is put on them)
end
Scheduler() = Scheduler(Task[], nothing, nothing, Tuple{UInt64, Task}[], Ptr{UInt}(0), 0, Int[], nothing, Ptr{UInt8}[], Task[], Task[], 1, lock_words(4), nothing, 0, false)

# the schedulers of the threads of a program that has some: one for each (what a program that has one thread keeps in a `Scheduler` of its own, which is a constant)
struct Schedulers
    list::Vector{Scheduler}
end
new_program_object(::Type{Schedulers}, c) = Schedulers([Scheduler() for _ in 1:max(c.settings.nthreads, 1)])

# the tasks that `errormonitor` watches and that have not ended: a task ends on the thread that runs it, which is not the one that was asked to watch it
struct MonitoredTasks
    list::Vector{Task}
    lock::Memory{UInt}
end
MonitoredTasks() = MonitoredTasks(Task[], lock_words())
monitored_tasks() = per_program(MonitoredTasks)

@inline scheduler() = have_threads() ? per_program(Schedulers).list[Threads.threadid()] : per_program(Scheduler)
@inline scheduler(thread::Int) = per_program(Schedulers).list[thread]

# a `Task` of the function `f` that runs in the scope `scope` (`new` of `Task` is refused, as it has fields of the
# runtime of Julia: the object is made zero, by the runtime of this package, and given the fields that it has)
function make_task(f, scope, donenotify)
    t = ccall(:static_new_task, Any, (Int,), sizeof(Task))::Task
    setfield!(t, :next, nothing)
    setfield!(t, :queue, nothing)
    setfield!(t, :storage, nothing)
    setfield!(t, :donenotify, donenotify)
    setfield!(t, :result, nothing)
    setfield!(t, :scope, scope)
    setfield!(t, :code, f)
    setfield!(t, :invoked, nothing)
    setfield!(t, :sticky, true) # (a task is, as in Julia: `Threads.@spawn` says that it is not)
    return t
end

@noinline function main_task()
    t = make_task(nothing, nothing, Base.ThreadSynchronizer())
    set_started!(t)
    program_nthreads() >= 1 && save_rng!(t) # (the main task is the thread that runs: it has the state that the thread was given, see `seed_thread_rng!`)
    have_threads() && set_task_thread!(t, Threads.threadid()) # (the main task of a thread is on it)
    sch = scheduler()
    sch.current = t
    sch.main = t
    return t
end

@override Base.current_task() = (t = scheduler().current; t === nothing ? main_task() : t)

# The random numbers of a task (`Random.default_rng()` is the `TaskLocalRNG`, whose state is in the fields `rngState0` to `rngState4` of the task): a task that is made takes its state from the one that makes it, as
# in Julia (`jl_rng_split` of `src/task.c`: the parent advances `rngState4`, and each word of the child is the parent's mixed with the old `rngState4`), so seeded numbers are Julia's, task by task. With `nthreads = 0` there is
# one state for the program (ext/StaticRuntimeRandomExt.jl).
const SPLIT_ADD = (0x214c146c88e47cb7, 0xa66d8cc21285aafa, 0x68c7ef2d7b1a54d4, 0xb053a7d7aa238c61)
const SPLIT_MUL = (0xaef17502108ef2d9, 0xf34026eeb86766af, 0x38fd70ad58dd9fbb, 0x6677f9b93ab0c04d)
@inline function split_word(c::UInt64, w::UInt64, mult::UInt64)
    c += w * (c * 0x0000000000000002 + 0x0000000000000001)
    c ⊻= c >> ((c >> 59) + 5)
    c *= mult
    return c ⊻ (c >> 43)
end
# the parent has made a task: its counter goes on (the number that it had, or `nothing` for a parent that was not seeded yet)
function advance_rng!(parent::Task)
    (parent.rngState0 | parent.rngState1 | parent.rngState2 | parent.rngState3) == 0x0000000000000000 && return nothing
    x = parent.rngState4
    parent.rngState4 = x * 0xd1342543de82ef95 + 0x0000000000000001
    return x
end
function split_rng!(child::Task, parent::Task)
    s0, s1, s2, s3 = parent.rngState0, parent.rngState1, parent.rngState2, parent.rngState3
    x = advance_rng!(parent)
    x === nothing && return child # (a parent that was not seeded yet: the child seeds itself the same way, from the system, when it first asks)
    child.rngState4 = parent.rngState4
    child.rngState0 = split_word(s0, x ⊻ SPLIT_ADD[1], SPLIT_MUL[1])
    child.rngState1 = split_word(s1, x ⊻ SPLIT_ADD[2], SPLIT_MUL[2])
    child.rngState2 = split_word(s2, x ⊻ SPLIT_ADD[3], SPLIT_MUL[3])
    child.rngState3 = split_word(s3, x ⊻ SPLIT_ADD[4], SPLIT_MUL[4])
    return child
end

# The state of the generator of the task that runs is in the dummy task of the thread (the one that `julia.get_pgcstack` is of, which compiled code addresses by the pointer of the stack alone, the same for every task of the thread), and
# not in the object of the task: a `rand()` is then loads and stores at an address that does not change, which the optimizer can keep in registers over a loop, and not a read of which task runs first. The fields of a task have its state when it does
# not run: they are given to the dummy when it goes on (`load_rng!`), and taken from it when it stops (`save_rng!`).
@inline thread_task() = ccall(:jl_get_current_task, Ref{Task}, ())
@inline function save_rng!(t::Task)
    flush_wide_rng!() # (the lanes of `wide_rng` are in the four words first)
    d = thread_task()
    t.rngState0 = d.rngState0
    t.rngState1 = d.rngState1
    t.rngState2 = d.rngState2
    t.rngState3 = d.rngState3
    t.rngState4 = d.rngState4
    return nothing
end
@inline function load_rng!(t::Task)
    d = thread_task()
    d.rngState0 = t.rngState0
    d.rngState1 = t.rngState1
    d.rngState2 = t.rngState2
    d.rngState3 = t.rngState3
    d.rngState4 = t.rngState4
    invalidate_wide_rng!() # (the lanes are made from the words of this task when it asks for a number)
    return nothing
end
@override function Core.Task(f, reserved_stack::Int)
    note_callback(Tuple{}, f)
    t = make_task(f, Core.current_scope(), Base.ThreadSynchronizer())
    if program_nthreads() >= 1
        parent = current_task()
        save_rng!(parent)
        split_rng!(t, parent)
        load_rng!(parent)
    end
    return t
end

@override Core.Task(f) = Core.Task(f, 0)

# (the fields of the state of a task are atomic)
task_state(t::Task) = @atomic :acquire t._state
set_state!(t::Task, state::UInt8) = (@atomic :release t._state = state; nothing)
task_started(t::Task) = (@atomic :acquire t.last_started_running_at) != UInt64(0)
set_started!(t::Task) = (@atomic :release t.last_started_running_at = UInt64(1); nothing)

@override Base.istaskstarted(t::Task) = task_started(t)

# (the thread pool of a task made by `Threads.@spawn`)
@override Base.Threads._spawn_set_thrpool(t::Task, tp::Symbol) = nothing

# scheduling: the task waits in the queue; one that is woken is the one that waits in `wait()` below
@override function Base.enq_work(t::Task)
    (task_state(t) === 0x00) || error("schedule: Task not runnable")
    have_threads() && return enq_work_on_thread(t)
    push!(scheduler().runqueue, t)
    return t
end

## Threads: where a task runs, and how it gets there

# The thread that runs a task is the one that it was first scheduled on, and stays there (a task that waits has a stack, and what it kept of the thread: it does not move). `priority`, which the scheduler of
# Julia keeps for other things and this one does not, is that thread: 0 until the task is scheduled. A task that is `sticky` (`@async`) is put on the thread that schedules it, and one that is not (`Threads.@spawn`)
# on the next of the threads, in turn, starting from the one after this.
task_thread(t::Task) = Int(getfield(t, :priority)) # (the field that Julia has for the priority of a task: here the thread, as the shim `ijl_set_task_tid` has it)
set_task_thread!(t::Task, thread::Int) = (setfield!(t, :priority, UInt16(thread)); nothing)

function choose_thread!(sch::Scheduler, t::Task)
    getfield(t, :sticky) && return Threads.threadid()
    n = program_nthreads()
    sch.rr = sch.rr % n + 1
    return (Threads.threadid() - 1 + sch.rr) % n + 1
end

function enq_work_on_thread(t::Task)
    sch = scheduler()
    target = task_thread(t)
    if target == 0
        target = choose_thread!(sch, t)
        set_task_thread!(t, target)
    end
    if target == Threads.threadid() && !stealable(t)
        push!(sch.runqueue, t)
    else
        send_task!(target, t)
    end
    return t
end

# A task that has not started and is not sticky can be taken by another thread than the one that it was put on: it has no stack yet, and nothing of the thread. It waits in the inbox of the thread until that has nothing
# else to run (see `take_own_task!`), or until another thread that has nothing to run takes it (`steal_task!`): a thread that is busy with a task for long does not keep the ones that were put on it from running.
stealable(t::Task) = !getfield(t, :sticky) && !task_started(t)

# the task `t` goes in the inbox of the thread `target`, and the thread is woken (and started, if it is not running yet). If the thread is busy, and the task can be taken by another, a thread that is idle is woken too
function send_task!(target::Int, t::Task)
    other = scheduler(target)
    me = Threads.threadid()
    flags = with_lock_word(sync_lock(other)) do
        stealable(t) ? push!(other.spawned, t) : push!(other.inbox, t)
        unsafe_store!(sync_count(other), unsafe_load(sync_count(other)) + UInt32(1))
        start = target != 1 && !other.started # (the first thread is running)
        other.started = true
        busy = unsafe_load(sync_idle(other)) == UInt(0)
        unsafe_store!(sync_idle(other), UInt(0)) # (it has something to do: no deadlock is found while this is on its way)
        # (a thread that is not parked looks at its inbox before it is: the count is read before the inbox, and `park` does not wait if the count has changed. Only a thread that is parked is woken, which is a call of the system; the one that wakes it says so, so that the tasks that come after it do not)
        parked = unsafe_load(sync_parked(other))
        unsafe_store!(sync_parked(other), UInt(0))
        UInt(start) | (UInt(busy) << 1) | (UInt(parked != UInt(0)) << 2)
    end
    (flags & UInt(1)) != 0 && start_scheduler_thread(target)
    target != me && (flags & UInt(4)) != 0 && wake(sync_count(other))
    (target == me || (flags & UInt(2)) != 0) && stealable(t) && wake_thief!(me, target)
    return nothing
end

# a thread that has nothing to run, other than these two, is woken (or started) to look for a task to take
function wake_thief!(me::Int, target::Int)
    n = program_nthreads()
    for i in 1:n
        (i == me || i == target) && continue
        s = scheduler(i)
        (i == 1 || s.started) && unsafe_load(sync_idle(s)) != UInt(1) && continue # (racy: looked at again with the lock held)
        woken = claim_idle_thread!(s, i)
        woken == UInt(2) && start_scheduler_thread(i)
        woken == UInt(1) && wake(sync_count(s))
        woken != UInt(0) && return nothing
    end
    return nothing
end

# 2: the thread was not started, and is now (the caller starts it); 1: it was idle, and has something to do now (the caller wakes it); 0: it is not idle
function claim_idle_thread!(s::Scheduler, i::Int)
    lock_word!(sync_lock(s))
    woken = UInt(0)
    if i != 1 && !s.started
        s.started = true
        unsafe_store!(sync_idle(s), UInt(0))
        woken = UInt(2)
    elseif unsafe_load(sync_idle(s)) == UInt(1)
        unsafe_store!(sync_idle(s), UInt(0))
        unsafe_store!(sync_parked(s), UInt(0)) # (the caller wakes it)
        unsafe_store!(sync_count(s), unsafe_load(sync_count(s)) + UInt32(1))
        woken = UInt(1)
    end
    unlock_word!(sync_lock(s))
    return woken
end

@inline sync_lock(sch::Scheduler) = Ptr{UInt}(pointer(sch.sync))
@inline sync_count(sch::Scheduler) = Ptr{UInt32}(pointer(sch.sync) + 8)
@inline sync_idle(sch::Scheduler) = Ptr{UInt}(pointer(sch.sync) + 16)
@inline sync_parked(sch::Scheduler) = Ptr{UInt}(pointer(sch.sync) + 24)

# the tasks that other threads put in the inbox are scheduled here, in the order that they came (those that have not started, and can be taken by another thread, are in `spawned`: see `stealable`)
function drain_inbox!(sch::Scheduler)
    isempty(sch.inbox) && return nothing
    with_lock_word(sync_lock(sch)) do
        for t in sch.inbox
            push!(sch.runqueue, t)
        end
        empty!(sch.inbox)
    end
    return nothing
end

@inline has_spawned(sch::Scheduler) = sch.spawned_head <= length(sch.spawned) # (read without the lock, to see whether it is worth taking: it is looked at again with it)

# the first of the tasks that were put on `sch` and have not started, or `nothing`
function take_stealable!(sch::Scheduler)
    lock_word!(sync_lock(sch))
    found = nothing
    head = sch.spawned_head
    if head <= length(sch.spawned)
        found = sch.spawned[head]
        head += 1
        if head > length(sch.spawned)
            empty!(sch.spawned)
            head = 1
        elseif head > 4096 && 2 * head > length(sch.spawned) # (what was taken is dropped, when it is much of the queue: not at each task)
            deleteat!(sch.spawned, 1:head - 1)
            head = 1
        end
        sch.spawned_head = head
    end
    unlock_word!(sync_lock(sch))
    return found
end

# a task that was put on this thread and has not started, to run now: the thread has nothing else to run
function take_own_task!(sch::Scheduler)
    has_spawned(sch) || return nothing
    t = take_stealable!(sch)
    t === nothing && return nothing
    push!(sch.runqueue, t)
    return pick_ready!(sch)
end

# a task that was put on another thread, which has not started: the thread that has nothing to run takes it, and it is its own from now
function steal_task!(sch::Scheduler)
    n = program_nthreads()
    me = Threads.threadid()
    for k in 1:n-1
        v = (me - 1 + k) % n + 1
        other = scheduler(v)
        has_spawned(other) || continue # (racy: looked at again with the lock held)
        t = take_stealable!(other)
        t === nothing && continue
        set_task_thread!(t, me)
        push!(sch.runqueue, t)
        r = pick_ready!(sch)
        r === nothing || return r
    end
    return nothing
end

# the first task that this thread can run now: of its queue, of what was put on it, or taken from another thread
function pick_or_steal!(sch::Scheduler)
    t = pick_ready!(sch)
    t === nothing || return t
    t = take_own_task!(sch)
    t === nothing || return t
    return steal_task!(sch)
end

# where a thread that is not the first begins: its main task (the thread's own stack) waits for ever, and the tasks that are put on the thread run from its idle task
# what a thread that is started is given for random numbers, as the main thread is before `main`: a state of its own, from the system (the extension for `Random` makes it, where there are random numbers)
seed_thread_rng!() = nothing

function worker_entry(arg::Ptr{Cvoid})::Ptr{Cvoid}
    seed_thread_rng!()
    current_task()
    while true
        wait()
    end
    return C_NULL
end

@noinline start_scheduler_thread(id::Int) = start_thread(@cfunction(worker_entry, Ptr{Cvoid}, (Ptr{Cvoid},)), C_NULL, id)

# the task that runs when none can: it waits (for the inbox, and for the first timer) until one can, and runs it
function idle_loop()::Cvoid
    sch = scheduler()
    me = sch.idle::Task
    while true
        t = wait_for_work!(sch)
        switch_to!(sch, me, t)
    end
end

function idle_task(sch::Scheduler)
    t = sch.idle
    t === nothing || return t
    note_callback(Tuple{}, idle_loop)
    t = make_task(idle_loop, nothing, nothing)
    sch.idle = t
    return t
end

# how many times a thread that has nothing to run looks again for a task (its own, and the others') before it waits: a task that is put on a thread that is busy wakes a thread that waits, which is a call of the system, and
# threads that look for a while do not have to be woken for the tasks that come one after the other
const STEAL_SPINS = 200

function wait_for_work!(sch::Scheduler)
    while true
        seen = unsafe_load(sync_count(sch)) # (before the inbox is looked at: what comes after it is not missed)
        drain_inbox!(sch)
        t = pick_or_steal!(sch)
        t === nothing || return t
        if isempty(sch.timers) && program_nthreads() >= 2
            for _ in 1:STEAL_SPINS
                drain_inbox!(sch)
                t = pick_or_steal!(sch)
                t === nothing || return t
            end
        end
        if isempty(sch.timers)
            # nothing to run and nothing to wait for but the others: idle, and if all the threads are, nothing will ever run again
            lock_word!(sync_lock(sch))
            if isempty(sch.inbox) && !has_spawned(sch)
                unsafe_store!(sync_idle(sch), UInt(1))
                unsafe_store!(sync_parked(sch), UInt(1))
                unlock_word!(sync_lock(sch))
                all_idle() && report_deadlock!()
                park(sync_count(sch), seen)
                lock_word!(sync_lock(sch))
                unsafe_store!(sync_idle(sch), UInt(0))
                unsafe_store!(sync_parked(sch), UInt(0))
            end
            unlock_word!(sync_lock(sch))
        else
            now = Base.time_ns() # (once: a deadline that passes between two readings would make the wait wrap around)
            deadline = sch.timers[1][1]
            with_lock_word(sync_lock(sch)) do
                unsafe_store!(sync_parked(sch), UInt(1)) # (with the lock: see `send_task!`)
            end
            park(sync_count(sch), seen, deadline > now ? deadline - now : UInt64(1))
            with_lock_word(sync_lock(sch)) do
                unsafe_store!(sync_parked(sch), UInt(0))
            end
        end
    end
end

# whether every thread that runs is idle (the inboxes are looked at with their locks held, in order, so that what is on its way is seen: a thread that is sent a task is no longer idle)
function all_idle()
    n = program_nthreads()
    for i in 1:n
        lock_word!(sync_lock(scheduler(i))) # (all of them: `started` is only known with the lock, which `send_task!` has when it starts a thread)
    end
    idle = true
    for i in 1:n
        s = scheduler(i)
        (i == 1 || s.started) && unsafe_load(sync_idle(s)) == UInt(0) && (idle = false)
    end
    # (the thread that reports is the one that finds this, and only one does: the main task, which is sent the error, is no longer idle)
    idle && scheduler(1).main !== nothing && unsafe_store!(sync_idle(scheduler(1)), UInt(0))
    for i in n:-1:1
        unlock_word!(sync_lock(scheduler(i)))
    end
    return idle
end

# every task waits for something that no task gives: the main task, which waits, goes on with the error (as when there is one thread)
function report_deadlock!()
    main = scheduler(1).main
    main === nothing || send_task!(1, fail_deadlock!(main))
    return nothing
end

# the main task goes on with the error of a deadlock, when it is next run
function fail_deadlock!(main::Task)
    setfield!(main, :result, ErrorException(DEADLOCK_MESSAGE))
    setfield!(main, :_isexception, true)
    return main
end

# the task that goes on, with threads: the first that is ready, or the idle task
function pick_task!(sch::Scheduler)
    have_threads() || return pick_next!(sch)
    drain_inbox!(sch)
    t = pick_ready!(sch)
    t === nothing && (t = take_own_task!(sch))
    return t === nothing ? idle_task(sch) : t
end

# what `errormonitor` says of a task that failed: the message of an `error`, and the name of the type of another exception (the stack is not known)
@noinline function report_task_error(t::Task)
    err = getfield(t, :result)
    # (the message of an `ErrorException` is an `AbstractString`: printing it as it is a call over the types that one can be, which a program that has more candidate types than the limit does not split, and which then needs the runtime
    # in any program that has a task. The message that an error makes is a `String`: another kind of string is not shown, and the name of the type is)
    msg = err isa ErrorException ? err.msg : nothing
    # (one write: the threads that report at the same time would otherwise mix what they say, a piece each)
    text = msg isa String ? string("UNHANDLED TASK ERROR: ", msg, "\n") : string("UNHANDLED TASK ERROR: ", nameof(typeof(err)), "\n")
    print(STDERR, text)
    return nothing
end

# whether `t` was in the list of the tasks that are watched, which it is no longer
function unwatch!(list::Vector{Task}, t::Task)
    found = false
    i = 1
    while i <= length(list)
        if list[i] === t
            deleteat!(list, i)
            found = true
        else
            i += 1
        end
    end
    return found
end

# whether `t` was watched by `errormonitor`, which it no longer is
function unwatch_task!(t::Task)
    monitors = monitored_tasks()
    return with_lock_word(() -> unwatch!(monitors.list, t), monitors.lock)
end

# A task fails: the error is in `result` already. What `errormonitor` says of it is said before the state is that of a failed task, because `wait` of the task returns as soon as it is, and a program that ends then (the one that
# waited) would have been cut off before the thread that ran the task said it. (A task that is watched after this has the state, and says it in `errormonitor`; one that is watched between, and not said here, is said by `finish_task!`.)
function fail_task!(t::Task)
    unwatch_task!(t) && report_task_error(t)
    set_state!(t, 0x02)
    return nothing
end

function finish_task!(t::Task)
    watched = unwatch_task!(t)
    watched && task_state(t) === 0x02 && report_task_error(t)
    donenotify = t.donenotify
    if donenotify isa Base.ThreadSynchronizer
        lock(donenotify)
        try
            notify(donenotify)
        finally
            unlock(donenotify)
        end
    end
    return nothing
end

## Tasks that have a stack

# the value that a task was scheduled with, which is what its `wait` gives (the error, if it was scheduled with one)
function task_result!(me::Task)
    result = getfield(me, :result)
    setfield!(me, :result, nothing)
    if getfield(me, :_isexception)
        setfield!(me, :_isexception, false)
        throw(result)
    end
    return result
end

const TASK_STACK_BYTES = 4 << 20 # (memory that the system gives as it is used)

# how a task begins on its stack: the bytes that `static_swap_context` takes off a stack, and where in them is the address that it returns to (see `TASK_SWITCH_IR`)
task_frame() = program_arch() === :aarch64 ? (176, 88) : program_system() isa Windows ? (312, 248) : (64, 48)

# what else a new stack has in its frame: that of Windows has the words of the thread's block that say where the stack is (the base, the limit of what is committed of it, and where it was allocated: the
# switch puts them there), and has room above the address that it returns to for what the function that begins calls with (32 bytes that the callee may write, which is what the 56 bytes of the frame past it are for)
@inline function task_frame_init!(sp::UInt, stack::Ptr{UInt8}, top::UInt)
    program_system() isa Windows || return nothing
    unsafe_store!(Ptr{UInt}(sp), UInt(stack), 21)             # (`%gs:0x1478`: where the stack was allocated)
    unsafe_store!(Ptr{UInt}(sp), UInt(stack) + STACK_GUARD, 22) # (`%gs:0x10`: the limit)
    unsafe_store!(Ptr{UInt}(sp), top, 23)                      # (`%gs:0x08`: the base)
    return nothing
end

# where the frame has the register that holds the state of the thread (`x28` of AArch64, which the C library of cosmopolitan reads for `errno` and the like): it is the running thread's, which every task has, and not zero, as the rest of the frame is. There is none for x86-64
task_thread_register_at() = program_arch() === :aarch64 ? 72 : -1

# an entry of the table is six words: the stack pointer of the stack while it waits (0 while it runs), its base, the task that owns it (0: the thread's), the memory that it is in, how large that is, and a mark of the collector
const TASK_ENTRY_WORDS = 6
@inline slot_word(sch::Scheduler, slot::Int, k::Int) = sch.table + (1 + TASK_ENTRY_WORDS * slot + k) * 8
@inline slot_sp(sch::Scheduler, slot::Int) = slot_word(sch, slot, 0)
@inline slot_base(sch::Scheduler, slot::Int) = slot_word(sch, slot, 1)
@inline slot_owner(sch::Scheduler, slot::Int) = slot_word(sch, slot, 2)
@inline slot_alloc(sch::Scheduler, slot::Int) = slot_word(sch, slot, 3)
@inline slot_size(sch::Scheduler, slot::Int) = slot_word(sch, slot, 4)

# a place in the table of stacks that the collector looks at: one that was freed, by a task that ended or by the collector (a stack that is not used has a base of 0), or else a new one (the table is made larger by a new one, and the
# collector is given its address again)
function new_slot!(sch::Scheduler)
    isempty(sch.free) || return pop!(sch.free)
    n = sch.table == C_NULL ? 0 : Int(unsafe_load(sch.table))
    for slot in 0:n-1
        unsafe_load(slot_base(sch, slot)) == 0 && return slot
    end
    if n >= sch.capacity
        capacity = max(16, 2 * sch.capacity)
        table = ccall(:realloc, Ptr{UInt}, (Ptr{UInt}, Csize_t), sch.table, (1 + TASK_ENTRY_WORDS * capacity) * 8)
        table == C_NULL && error("out of memory: the stacks of the tasks")
        for i in (2 + TASK_ENTRY_WORDS * sch.capacity):(1 + TASK_ENTRY_WORDS * capacity)
            unsafe_store!(table, UInt(0), i)
        end
        sch.table = table
        sch.capacity = capacity
        heap_command(Runtime.Heap.TASK_STACKS, Int(UInt(table)))
    end
    unsafe_store!(sch.table, UInt(n + 1))
    return n
end

# the lowest 16 KiB of a stack (a multiple of the page of any system that has stacks) can not be touched: a task that goes past the end of its stack stops there, and does not write what is before it
const STACK_GUARD = 16384

function map_stack()
    if program_system() isa Windows
        # (reserved and committed, as the system does not give memory as it is used to what is not its own stack; the lowest pages can not be touched)
        p = @symbolcall VirtualAlloc(Ptr{UInt8}(0)::Ptr{UInt8}, UInt(TASK_STACK_BYTES)::UInt, UInt32(0x3000)::UInt32, UInt32(4)::UInt32)::Ptr{UInt8}
        p == C_NULL && error("out of memory: the stack of a task")
        old = UInt32[0]
        GC.@preserve old @symbolcall VirtualProtect(p::Ptr{UInt8}, UInt(STACK_GUARD)::UInt, UInt32(1)::UInt32, pointer(old)::Ptr{UInt32})::Int32
        return p
    end
    ref = Ref{Ptr{UInt8}}(C_NULL)
    ccall(:posix_memalign, Cint, (Ptr{Ptr{UInt8}}, Csize_t, Csize_t), ref, STACK_GUARD, TASK_STACK_BYTES) == 0 || error("out of memory: the stack of a task")
    ccall(:mprotect, Cint, (Ptr{UInt8}, Csize_t, Cint), ref[], STACK_GUARD, Cint(0))
    return ref[]
end

# the memory of a stack, given back (the guard can be touched again first: it is the memory of `free`)
function unmap_stack(p::Ptr{UInt8})
    if program_system() isa Windows
        @symbolcall VirtualFree(p::Ptr{UInt8}, UInt(0)::UInt, UInt32(0x8000)::UInt32)::Int32
        return nothing
    end
    ccall(:mprotect, Cint, (Ptr{UInt8}, Csize_t, Cint), p, STACK_GUARD, Cint(3))
    ccall(:free, Cvoid, (Ptr{UInt8},), p)
    return nothing
end

const SPARE_STACKS = 64 # (memory that the system gives as it is used: a stack that is spare holds the pages that its task touched)

function task_entry end # (where a task begins: below. The address of it is what a stack has, to be returned to)

# the context of a task: made when it is first needed (the main task has the stack of the thread; another has one that is made now, with the frame that a switch to it takes off)
function context(sch::Scheduler, t::Task)::TaskContext
    c = getfield(t, :invoked)
    c isa TaskContext && return c
    slot = new_slot!(sch)
    if getfield(t, :code) === nothing # (the main task: it runs on the stack of the thread, and its base is the thread's)
        # (a heap that does not collect says 0: the entry of the table is free when its base is 0, and the thread's stack is not, so it is 1 then. Nothing looks at it)
        base = max(UInt(heap_command(Runtime.Heap.THREAD_BASE)), UInt(1))
        c = TaskContext(slot, base, UInt(0), Ptr{UInt8}(0), Any[])
        unsafe_store!(slot_sp(sch, slot), UInt(0))
        unsafe_store!(slot_base(sch, slot), base)
        unsafe_store!(slot_owner(sch, slot), UInt(0))
        unsafe_store!(slot_alloc(sch, slot), UInt(0))
        unsafe_store!(slot_size(sch, slot), UInt(0))
    else
        stack = isempty(sch.spare) ? map_stack() : pop!(sch.spare)
        top = (UInt(stack) + TASK_STACK_BYTES) & ~UInt(15)
        frame, return_at = task_frame()
        sp = top - frame
        for i in 1:(frame ÷ 8)
            unsafe_store!(Ptr{UInt}(sp), UInt(0), i)
        end
        unsafe_store!(Ptr{UInt}(sp + return_at), UInt(@cfunction(task_entry, Cvoid, ())))
        task_frame_init!(sp, stack, top)
        thread_at = task_thread_register_at()
        thread_at >= 0 && unsafe_store!(Ptr{UInt}(sp + thread_at), ccall(:static_thread_register, UInt, ()))
        c = TaskContext(slot, top, top, stack, Any[])
        unsafe_store!(slot_sp(sch, slot), sp)
        unsafe_store!(slot_base(sch, slot), top)
        unsafe_store!(slot_owner(sch, slot), UInt(ccall(:jl_value_ptr, Ptr{Cvoid}, (Any,), t)))
        unsafe_store!(slot_alloc(sch, slot), UInt(stack))
        unsafe_store!(slot_size(sch, slot), UInt(TASK_STACK_BYTES))
    end
    setfield!(t, :invoked, c)
    return c
end

# the stack of a task that has ended, freed (by the task that runs next: it was running on it)
function free_dying!(sch::Scheduler)
    c = sch.dying
    c === nothing && return nothing
    sch.dying = nothing
    if unsafe_load(slot_base(sch, c.slot)) != 0
        for k in 0:TASK_ENTRY_WORDS-1
            unsafe_store!(slot_word(sch, c.slot, k), UInt(0))
        end
        push!(sch.free, c.slot)
        if c.stack != C_NULL
            length(sch.spare) < SPARE_STACKS ? push!(sch.spare, c.stack) : unmap_stack(c.stack)
        end
    end
    return nothing
end

# how many stacks are in use (for the tests: a task that waits for what nothing refers to is not one of them, once the collector has run)
function task_stack_count()
    sch = scheduler()
    sch.table == C_NULL && return 0
    count = 0
    for slot in 0:Int(unsafe_load(sch.table))-1
        count += unsafe_load(slot_base(sch, slot)) != 0
    end
    return count
end

# the scope of a task, as the address of the object (`nothing` is one)
scope_pointer(t::Task) = ccall(:jl_value_ptr, Ptr{Cvoid}, (Any,), getfield(t, :scope))

# the thread goes on with the task `to`, from the stack whose entry in the table is `save_slot` (where the pointer of it is kept, when the switch is made: the registers that the function keeps are on the stack that is left, which is
# what the collector finds them on). The place in the table is looked for when the context of `to` is made, which can make the table larger, and move it
function transfer!(sch::Scheduler, to::Task, save_slot::Int)
    tc = context(sch, to)
    started = task_started(to)
    started || set_started!(to)
    sp = unsafe_load(slot_sp(sch, tc.slot))
    unsafe_store!(slot_sp(sch, tc.slot), UInt(0)) # (it runs: the collector looks at the stack that it is on)
    program_nthreads() >= 1 && (save_rng!(current_task()); load_rng!(to))
    sch.current = to
    heap_command(Runtime.Heap.CURRENT_BASE, Int(tc.current_base))
    started || ccall(:static_task_clear, Cvoid, (Ptr{Cvoid},), scope_pointer(to))
    ccall(:static_swap_context, Cvoid, (Ptr{UInt}, UInt), slot_sp(sch, save_slot), sp)
    return nothing
end

# the task `from`, which runs, stops, and `to` runs; when `from` runs again it goes on from here
function switch_to!(sch::Scheduler, from::Task, to::Task)
    fc = context(sch, from)
    words = ccall(:static_task_words, Int, ())
    length(fc.saved) < words && (fc.saved = Vector{Any}(undef, words))
    ccall(:static_task_save, Cvoid, (Ptr{Cvoid},), pointer(fc.saved))
    transfer!(sch, to, fc.slot)
    ccall(:static_task_load, Cvoid, (Ptr{Cvoid},), pointer(fc.saved))
    free_dying!(sch)
    return nothing
end

# a task that was scheduled with an error before it started fails with it, and its code is not run
function fail_unstarted!(t::Task)
    set_started!(t)
    fail_task!(t)
    finish_task!(t)
    return nothing
end

# the task `t` goes on at `deadline` (`time_ns`): it is in the list of the timers, which is in the order of the times
function sleep_until!(sch::Scheduler, t::Task, deadline::UInt64)
    i = 1
    while i <= length(sch.timers) && sch.timers[i][1] <= deadline
        i += 1
    end
    insert!(sch.timers, i, (deadline, t))
    return nothing
end

# the timers that have run out: the tasks that `sleep`ed are scheduled
function wake_sleepers!(sch::Scheduler)
    isempty(sch.timers) && return nothing
    now = Base.time_ns()
    while !isempty(sch.timers) && sch.timers[1][1] <= now
        _, t = popfirst!(sch.timers)
        task_state(t) === 0x00 && push!(sch.runqueue, t)
    end
    return nothing
end

# the task that goes on: the first of the queue (the thread waits for the first timer, if there is nothing to run and a task sleeps); `nothing` if no task can go on
function pick_next!(sch::Scheduler)
    while true
        t = pick_ready!(sch)
        t === nothing || return t
        isempty(sch.timers) && return nothing
        now = Base.time_ns()
        deadline = sch.timers[1][1]
        deadline > now && nap(Int64(deadline - now))
    end
end

# the first task of the queue that can go on, or `nothing` (without waiting for a timer)
function pick_ready!(sch::Scheduler)
    while true
        wake_sleepers!(sch)
        isempty(sch.runqueue) && return nothing
        t = popfirst!(sch.runqueue)
        task_state(t) !== 0x00 && continue # (it has ended: it was scheduled twice)
        if !task_started(t) && getfield(t, :_isexception)
            fail_unstarted!(t)
            continue
        end
        return t
    end
end

const DEADLOCK_MESSAGE = "deadlock: every task waits for something that no task gives (and no task sleeps)"

# `wait()`: the thread goes on with the next task of the queue; the task that waits goes on when it is scheduled, and what it was scheduled with is what `wait` gives
function switching_wait()
    sch = scheduler()
    me = current_task()
    t = pick_task!(sch)
    t === nothing && error(DEADLOCK_MESSAGE)
    t === me || switch_to!(sch, me, t)
    return task_result!(me)
end

# where a task begins (its stack has the frame that has this function's address for the switch to return to)
function task_entry()::Cvoid
    sch = scheduler()
    free_dying!(sch)
    t = sch.current::Task
    try
        result = call_callback(Tuple{}, getfield(t, :code))
        setfield!(t, :result, result)
        set_state!(t, 0x01)
    catch err
        setfield!(t, :result, err)
        setfield!(t, :_isexception, true)
        fail_task!(t)
    end
    finish_task!(t)
    leave_for_good!(sch, t)
    error("a task that has ended was resumed")
end

# the task has ended: the thread goes on with another, and the stack of this one is freed by it (it is not given back: the pointer that is saved is of no use)
function leave_for_good!(sch::Scheduler, t::Task)
    next = pick_task!(sch)
    if next === nothing # (no task can go on: the main task, which waits for something, is told)
        next = fail_deadlock!(sch.main::Task)
    end
    c = context(sch, t)
    sch.dying = c
    unsafe_store!(slot_owner(sch, c.slot), UInt(0)) # (its stack is looked at, and not freed, until the task that runs next has: the task itself may be garbage)
    transfer!(sch, next, c.slot)
    return nothing
end

# the code of a task, run now (to its end) as the current task, in the scope that it was made in
function nested_run_task!(t::Task)
    previous = current_task()
    # (a task that runs on the stack of another also takes the state of the generator that the thread has while it runs)
    program_nthreads() >= 1 && (save_rng!(previous); load_rng!(t))
    scheduler().current = t
    set_started!(t)
    outer_exceptions = ccall(:static_excstack_enter, Int, ())
    try
        result = Base.ScopedValues.@enter_scope getfield(t, :scope) call_callback(Tuple{}, getfield(t, :code))
        setfield!(t, :result, result)
        set_state!(t, 0x01)
    catch err
        setfield!(t, :result, err)
        setfield!(t, :_isexception, true)
        fail_task!(t)
    end
    ccall(:static_excstack_leave, Cvoid, (Int,), outer_exceptions)
    program_nthreads() >= 1 && (save_rng!(t); load_rng!(previous))
    scheduler().current = previous
    finish_task!(t)
    return nothing
end

# `wait()` where the tasks run to completion: the task that calls it is not run again until something schedules it. Here the tasks that are scheduled are
# run, in order, until it is one of them: the value that it was scheduled with is what `wait` gives (or the error, if it
# was scheduled with one)
function nested_wait()
    have_threads() && return threaded_nested_wait()
    sch = scheduler()
    me = current_task()
    skipped = 0
    while true
        isempty(sch.runqueue) && error("deadlock: every task waits for something that no task gives (the tasks of a program run one at a time, each to its end)")
        t = popfirst!(sch.runqueue)
        if t === me
            result = getfield(me, :result)
            setfield!(me, :result, nothing)
            if getfield(me, :_isexception)
                setfield!(me, :_isexception, false)
                throw(result)
            end
            return result
        elseif task_state(t) !== 0x00
            continue # (it has finished: it was scheduled twice)
        elseif !task_started(t)
            skipped = 0
            if getfield(t, :_isexception) # (`schedule(t, err; error = true)` before it started: it fails with that, and its code is not run)
                set_started!(t)
                fail_task!(t)
                finish_task!(t)
            else
                nested_run_task!(t)
            end
        else
            # a task that waits lower on the stack was woken: it goes on when the tasks above it have returned
            push!(sch.runqueue, t)
            skipped += 1
            skipped > length(sch.runqueue) && error("a task that waits was woken, but it is lower on the stack than the one that is running, and goes on only when this one returns: the tasks of a program run one at a time, each to its end")
        end
    end
end

# `wait()` where the tasks run to completion and the program has threads (WebAssembly's): the thread runs what is scheduled for it, to its end, as `nested_wait` does, and when there is none it waits (`wait_for_work!`) for a task that
# another thread puts in its inbox, or for a timer. The task that waits goes on when it is the one that comes. A task that waits lower on the stack and is woken is held until this one returns (what it is waiting for may be in
# what is run above it, so that is a deadlock, which is said to the task that waits here when that is the main task's)
function threaded_nested_wait()
    sch = scheduler()
    me = current_task()
    held = nothing
    while true
        t = wait_for_work!(sch)
        if t === me
            held === nothing || for h in Iterators.reverse(held)
                pushfirst!(sch.runqueue, h)
            end
            return task_result!(me)
        elseif !task_started(t)
            nested_run_task!(t)
        else
            if t === sch.main && getfield(t, :_isexception)
                setfield!(t, :_isexception, false)
                setfield!(t, :result, nothing)
                error(DEADLOCK_MESSAGE)
            end
            held === nothing && (held = Task[])
            push!(held, t)
        end
    end
end

@override function Base.wait()
    have_stacks() || return nested_wait()
    return switching_wait()
end

@override function Base.yield()
    Base.enq_work(current_task())
    wait()
    return nothing
end

# `yield(t)`: `t` runs first, and the task that yields is scheduled
@override function Base.yield(t::Task, @nospecialize(x = nothing))
    (task_state(t) === 0x00) || error("yield: Task not runnable")
    if have_stacks()
        me = current_task()
        Base.enq_work(me)
        setfield!(t, :result, x)
        switch_to!(scheduler(), me, t)
        task_result!(me)
        return nothing
    end
    pushfirst!(scheduler().runqueue, t)
    setfield!(t, :result, x)
    yield()
    return nothing
end

# `yieldto(t)`: the task that calls it is not scheduled: it goes on when something schedules it (or switches to it)
@override function Base.yieldto(t::Task, @nospecialize(x = nothing))
    have_stacks() || (yield(t, x); return nothing)
    (task_state(t) === 0x00) || error("yieldto: Task not runnable")
    me = current_task()
    setfield!(t, :result, x)
    t === me || switch_to!(scheduler(), me, t)
    return task_result!(me)
end

# `timedwait(f, timeout)`: `f` is asked every `pollint` seconds (a `Timer` is libuv's), by a `sleep`, so that the tasks that are scheduled run in between: `:ok` when it is true, `:timed_out` when the time has run out
@override function Base.timedwait(testcb, timeout::Real; pollint::Real = 0.1)
    pollint > 0 || throw(ArgumentError("cannot set pollint to $pollint seconds"))
    timeout >= 0 || throw(ArgumentError("timeout cannot be negative"))
    start = Base.time_ns()
    limit = Float64(timeout) * 1.0e9
    while true
        testcb() && return :ok
        left = limit - Float64(Base.time_ns() - start)
        left <= 0 && return :timed_out
        sleep(min(Float64(pollint), left / 1.0e9))
    end
end

# `errormonitor`: the error of a task that fails is said when it ends (or now, if it has)
@override function Base.errormonitor(t::Task)
    # (Julia's makes a task to watch for the end of `t`, which takes its random state from the task that is running, and so moves the counter of that on: the numbers that follow are the same only if this does too, and there is no task to make for it)
    program_nthreads() >= 1 && advance_rng!(current_task())
    monitors = monitored_tasks()
    # (the state is looked at with the lock: a task that ends meanwhile is either seen to have ended here, or finds itself in the list there)
    state = with_lock_word(monitors.lock) do
        state = task_state(t)
        state === 0x00 && push!(monitors.list, t)
        state
    end
    state === 0x02 && report_task_error(t)
    return t
end

# (there is one thread, and a task is on it: the code of Base that sticks a task to the thread of the task that made it
# is not reached, and is not compiled)
@override Base.Threads.threadid(t::Task) = have_threads() ? task_thread(t) : 1
@override Base.GC.in_finalizer() = false

# (a spin lock may not be held across a `yield`, so it is never contended and does nothing; Base's disables the finalizers,
# with a field of the thread that the tasks here do not have)
# (a spin lock is a lock of threads: with one it has nothing to do. With more it is what it is in Julia, a word that is 1 while it is held)
@override function Base.lock(l::Base.Threads.SpinLock)
    have_threads() || return nothing
    spin_until(() -> (@atomicreplace :acquire :monotonic l.owned 0 => 1).success) # (the thread that holds it may be stopped by a collection, which waits for this one: `spin_until` looks)
    return nothing
end
@override function Base.unlock(l::Base.Threads.SpinLock)
    have_threads() && (@atomic :release l.owned = 0)
    return nothing
end
@override Base.trylock(l::Base.Threads.SpinLock) = !have_threads() || (@atomicreplace :acquire :monotonic l.owned 0 => 1).success
@override Base.islocked(l::Base.Threads.SpinLock) = have_threads() && (@atomic :monotonic l.owned) != 0
@override Base.assert_havelock(::Base.Threads.SpinLock) = nothing
@override Base.GC.disable_finalizers() = nothing
@override Base.GC.enable_finalizers() = nothing

# the end of a `@sync`: the tasks that were made in it are waited for (a `Channel{Any}` of what was scheduled; only
# tasks are here), and those that failed are the exceptions of a `CompositeException`
@override function Base.sync_end(c::Channel{Any})
    exceptions = Any[]
    while isready(c)
        r = take!(c)
        if r isa Task
            Base._wait(r)
            istaskfailed(r) && push!(exceptions, TaskFailedException(r))
        else
            error("`@sync` waits for tasks: what else it can wait for is not supported in compiled programs")
        end
    end
    close(c)
    isempty(exceptions) || throw(CompositeException(exceptions))
    return nothing
end

# `Channel`. Where the tasks have stacks it is Julia's (a task that puts waits for room, or for one that takes; one that takes waits for what is put). Where they run to completion, a task that puts into a channel runs to its end
# before the one that takes from it goes on (the one that takes is lower on the stack, and can't be resumed before), so `put!` does not wait for room or for a task that takes: the channel holds what is put in it, however much, and
# `take!` waits (for a task that puts, and runs). What is put is taken in the same order, and what a program prints is as it is if the tasks print only where they take or where they put, and not both.
@override function Base.put_buffered(c::Channel, v)
    lock(c)
    if have_stacks()
        did_buffer = false
        try
            Base._increment_n_avail(c, 1)
            while length(c.data) == c.sz_max
                Base.check_channel_state(c)
                wait(c.cond_put)
            end
            Base.check_channel_state(c)
            push!(c.data, v)
            did_buffer = true
            notify(c.cond_take, nothing, true, false)
        finally
            did_buffer || Base._increment_n_avail(c, -1)
            unlock(c)
        end
        return v
    end
    try
        Base.check_channel_state(c)
        Base._increment_n_avail(c, 1) # (the number that `isready` looks at)
        push!(c.data, v)
        notify(c.cond_take, nothing, true, false)
        c.cond_wait === c.cond_take || notify(c.cond_wait, nothing, true, false) # (a channel with no buffer has a condition of its own for `wait(c)`)
    finally
        unlock(c)
    end
    return v
end

@override function Base.put_unbuffered(c::Channel, v)
    have_stacks() || return Base.put_buffered(c, v)
    lock(c)
    taker = try
        Base._increment_n_avail(c, 1)
        while isempty(c.cond_take.waitq)
            Base.check_channel_state(c)
            notify(c.cond_wait)
            wait(c.cond_put)
        end
        Base.check_channel_state(c)
        popfirst!(c.cond_take.waitq)
    finally
        Base._increment_n_avail(c, -1)
        unlock(c)
    end
    schedule(taker, v)
    yield() # (the taker is given a chance to run at once, and the task that puts does not wait)
    return v
end

@override function Base.take_unbuffered(c::Channel{T}) where {T}
    lock(c)
    if have_stacks()
        try
            Base.check_channel_state(c)
            notify(c.cond_put, nothing, false, false)
            return wait(c.cond_take)::T
        finally
            unlock(c)
        end
    end
    try
        while isempty(c.data)
            Base.check_channel_state(c)
            wait(c.cond_take)
        end
        v = popfirst!(c.data)
        Base._increment_n_avail(c, -1)
        return v::T
    finally
        unlock(c)
    end
end

# The scope of a task is a `PersistentDict` of the `ScopedValue`s (of different types: the key is an
# `AbstractScopedValue`) that are set in it, which hashes the key by `objectid`; a value of the type that is not known
# is not looked up in the methods of `objectid` (it is a call of the runtime): the scoped values are mutable, and the
# number of an object that is mutable is its address
static_objectid(x::Base.ScopedValues.AbstractScopedValue) = int64hash(UInt64(UInt(ccall(:jl_value_ptr, Ptr{Cvoid}, (Any,), x))))

# Bumper.jl looks up the current task to find its default buffer: it is one buffer for all, which the tasks use as a stack, as they are run (each within the one that waits)
@static if isdefined(StaticTools, :Bumper)
    @override StaticTools.Bumper.Internals.get_task() = 0
end
