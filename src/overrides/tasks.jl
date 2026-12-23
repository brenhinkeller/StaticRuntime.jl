# Tasks: `@async`, `Threads.@spawn`, `Task`, `schedule`, `wait`, `fetch`, `yield`, `yieldto`, `sleep`, `Condition`, `Channel`, and the locks that wait, in a program that has one thread.
#
# A `Task` is an object like any other here (made by `make_task`: its `code` is the function that it runs), and `current_task()` is the one that is running (the main one, made when it is first asked for, is a `Task` that has
# no code). A task that is scheduled (`schedule`, `@async`, `Threads.@spawn`: `enq_work`) waits in a queue.
#
# With `nthreads = 1`, where the program can switch stacks (`have_stacks()`: AArch64 and x86-64, not Windows), a task has a stack of its own, and `wait()` is Julia's: the task that waits gives the thread to the next one of the queue (a switch of
# stacks: `static_swap_context`, which keeps the registers of the stack that it leaves on it), and goes on when something schedules it again. A task that ends gives the thread to the next one, and its stack is freed by it. The order is
# the order of Julia's scheduler on one thread, and a task is resumed wherever it was, so a producer and a consumer that hand a value to each other many times, a lock that is waited for, and a `Channel` that makes `put!` wait are what
# they are in Julia. A task that waits while nothing is scheduled and no `sleep` is pending is a deadlock, which is an error here (in Julia it waits for ever), told to the task that waits. What a switch keeps of a task that it leaves
# is what the runtime has of the task: the handlers of the `try`s that it is in, the exceptions that it is handling, and its scope (`static_task_save`, `static_task_load`). The stacks of the tasks that wait are looked at by the collector
# (the table of `TASK_STACKS`), from where they were left to their bases.
#
# With `nthreads = 0` (the default), or where it can not (WebAssembly, Windows), the tasks run to completion, on the stack of the one that waits (`nested_wait`): they run when something waits, in the order that they were scheduled, and a task that waits, `yield`s or
# `sleep`s goes on only when those that it ran have returned (so the order of the tasks that wait is the reverse of the order in which they stopped, a `Channel` holds all that is put in it, and a lock that is held by a task that waits
# can not be waited for). A program in which tasks hand values to each other many times stops with a message that says so, as does one in which every task waits for something that none gives (a deadlock).
#
# (`Task` has fields for what Julia's scheduler keeps in them: `last_started_running_at` says that it was started, here, and `sticky` that it was woken by a `schedule` while it waited; `invoked`, which is for the runtime of
# Julia, keeps the `TaskContext` of a task that has a stack.)

# whether a program for the architecture and the system can switch stacks: the registers that a function keeps are those of AArch64 and of the System V ABI of x86-64 (a program for Windows has another)
can_switch_stacks(arch::Symbol, system::System) = (arch === :aarch64 || arch === :x86_64) && !(system isa Windows)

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
    const monitored::Vector{Task} # (those of `errormonitor` that have not ended)
    main::Union{Nothing, Task}
    const timers::Vector{Tuple{UInt64, Task}} # (when a task that `sleep`s goes on, in the order of the times)
    table::Ptr{UInt}     # { number of entries, (saved stack pointer or 0, base of the stack)... } (what the collector is given)
    capacity::Int
    const free::Vector{Int}
    dying::Union{Nothing, TaskContext} # (the stack of a task that has ended: freed by the one that runs next)
end
Scheduler() = Scheduler(Task[], nothing, Task[], nothing, Tuple{UInt64, Task}[], Ptr{UInt}(0), 0, Int[], nothing)
scheduler() = per_program(Scheduler)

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
    return t
end

@noinline function main_task()
    t = make_task(nothing, nothing, Base.ThreadSynchronizer())
    set_started!(t)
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
function split_rng!(child::Task, parent::Task)
    s0, s1, s2, s3 = parent.rngState0, parent.rngState1, parent.rngState2, parent.rngState3
    (s0 | s1 | s2 | s3) == 0x0000000000000000 && return child # (a parent that was not seeded yet: the child seeds itself the same way, from the system, when it first asks)
    x = parent.rngState4
    next = x * 0xd1342543de82ef95 + 0x0000000000000001
    parent.rngState4 = next
    child.rngState4 = next
    child.rngState0 = split_word(s0, x ⊻ SPLIT_ADD[1], SPLIT_MUL[1])
    child.rngState1 = split_word(s1, x ⊻ SPLIT_ADD[2], SPLIT_MUL[2])
    child.rngState2 = split_word(s2, x ⊻ SPLIT_ADD[3], SPLIT_MUL[3])
    child.rngState3 = split_word(s3, x ⊻ SPLIT_ADD[4], SPLIT_MUL[4])
    return child
end

@override function Core.Task(f, reserved_stack::Int)
    note_callback(Tuple{}, f)
    t = make_task(f, Core.current_scope(), Base.ThreadSynchronizer())
    program_nthreads() >= 1 && split_rng!(t, current_task())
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
    push!(scheduler().runqueue, t)
    return t
end

# what `errormonitor` says of a task that failed: the message of an `error`, and the name of the type of another exception (the stack is not known)
@noinline function report_task_error(t::Task)
    err = getfield(t, :result)
    # (the message of an `ErrorException` is an `AbstractString`: printing it as it is a call over the types that one can be, which a program that has more candidate types than the limit does not split, and which then needs the runtime
    # in any program that has a task. The message that an error makes is a `String`: another kind of string is not shown, and the name of the type is)
    msg = err isa ErrorException ? err.msg : nothing
    if msg isa String
        print(STDERR, "UNHANDLED TASK ERROR: ", msg, "\n")
    else
        print(STDERR, "UNHANDLED TASK ERROR: ", nameof(typeof(err)), "\n")
    end
    return nothing
end

function finish_task!(t::Task)
    monitored = scheduler().monitored
    i = 1
    while i <= length(monitored)
        if monitored[i] === t
            deleteat!(monitored, i)
            task_state(t) === 0x02 && report_task_error(t)
        else
            i += 1
        end
    end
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
task_frame() = program_arch() === :aarch64 ? (176, 88) : (64, 48)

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
    ref = Ref{Ptr{UInt8}}(C_NULL)
    ccall(:posix_memalign, Cint, (Ptr{Ptr{UInt8}}, Csize_t, Csize_t), ref, STACK_GUARD, TASK_STACK_BYTES) == 0 || error("out of memory: the stack of a task")
    ccall(:mprotect, Cint, (Ptr{UInt8}, Csize_t, Cint), ref[], STACK_GUARD, Cint(0))
    return ref[]
end

# the memory of a stack, given back (the guard can be touched again first: it is the memory of `free`)
function unmap_stack(p::Ptr{UInt8})
    ccall(:mprotect, Cint, (Ptr{UInt8}, Csize_t, Cint), p, STACK_GUARD, Cint(3))
    ccall(:free, Cvoid, (Ptr{UInt8},), p)
    return nothing
end

function task_entry end # (where a task begins: below. The address of it is what a stack has, to be returned to)

# the context of a task: made when it is first needed (the main task has the stack of the thread; another has one that is made now, with the frame that a switch to it takes off)
function context(sch::Scheduler, t::Task)::TaskContext
    c = getfield(t, :invoked)
    c isa TaskContext && return c
    slot = new_slot!(sch)
    if getfield(t, :code) === nothing # (the main task: it runs on the stack of the thread, and its base is the thread's)
        base = UInt(heap_command(Runtime.Heap.THREAD_BASE))
        c = TaskContext(slot, base, UInt(0), Ptr{UInt8}(0), Any[])
        unsafe_store!(slot_sp(sch, slot), UInt(0))
        unsafe_store!(slot_base(sch, slot), base)
        unsafe_store!(slot_owner(sch, slot), UInt(0))
        unsafe_store!(slot_alloc(sch, slot), UInt(0))
        unsafe_store!(slot_size(sch, slot), UInt(0))
    else
        stack = map_stack()
        top = (UInt(stack) + TASK_STACK_BYTES) & ~UInt(15)
        frame, return_at = task_frame()
        sp = top - frame
        for i in 1:(frame ÷ 8)
            unsafe_store!(Ptr{UInt}(sp), UInt(0), i)
        end
        unsafe_store!(Ptr{UInt}(sp + return_at), UInt(@cfunction(task_entry, Cvoid, ())))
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
        c.stack == C_NULL || unmap_stack(c.stack)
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
    set_state!(t, 0x02)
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
        wake_sleepers!(sch)
        if isempty(sch.runqueue)
            isempty(sch.timers) && return nothing
            now = Base.time_ns()
            deadline = sch.timers[1][1]
            deadline > now && nap(Int64(deadline - now))
            continue
        end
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
    t = pick_next!(sch)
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
        set_state!(t, 0x02)
    end
    finish_task!(t)
    leave_for_good!(sch, t)
    error("a task that has ended was resumed")
end

# the task has ended: the thread goes on with another, and the stack of this one is freed by it (it is not given back: the pointer that is saved is of no use)
function leave_for_good!(sch::Scheduler, t::Task)
    next = pick_next!(sch)
    if next === nothing # (no task can go on: the main task, which waits for something, is told)
        main = sch.main::Task
        setfield!(main, :result, ErrorException(DEADLOCK_MESSAGE))
        setfield!(main, :_isexception, true)
        next = main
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
        set_state!(t, 0x02)
    end
    ccall(:static_excstack_leave, Cvoid, (Int,), outer_exceptions)
    scheduler().current = previous
    finish_task!(t)
    return nothing
end

# `wait()` where the tasks run to completion: the task that calls it is not run again until something schedules it. Here the tasks that are scheduled are
# run, in order, until it is one of them: the value that it was scheduled with is what `wait` gives (or the error, if it
# was scheduled with one)
function nested_wait()
    me = current_task()
    skipped = 0
    while true
        isempty(scheduler().runqueue) && error("deadlock: every task waits for something that no task gives (the tasks of a program run one at a time, each to its end)")
        t = popfirst!(scheduler().runqueue)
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
                set_state!(t, 0x02)
                finish_task!(t)
            else
                nested_run_task!(t)
            end
        else
            # a task that waits lower on the stack was woken: it goes on when the tasks above it have returned
            push!(scheduler().runqueue, t)
            skipped += 1
            skipped > length(scheduler().runqueue) && error("a task that waits was woken, but it is lower on the stack than the one that is running, and goes on only when this one returns: the tasks of a program run one at a time, each to its end")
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
    state = task_state(t)
    if state === 0x00
        push!(scheduler().monitored, t)
    elseif state === 0x02
        report_task_error(t)
    end
    return t
end

# (there is one thread, and a task is on it: the code of Base that sticks a task to the thread of the task that made it
# is not reached, and is not compiled)
@override Base.Threads.threadid(::Task) = 1
@override Base.GC.in_finalizer() = false

# (a spin lock may not be held across a `yield`, so it is never contended and does nothing; Base's disables the finalizers,
# with a field of the thread that the tasks here do not have)
@override Base.lock(::Base.Threads.SpinLock) = nothing
@override Base.unlock(::Base.Threads.SpinLock) = nothing
@override Base.trylock(::Base.Threads.SpinLock) = true
@override Base.islocked(::Base.Threads.SpinLock) = false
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
