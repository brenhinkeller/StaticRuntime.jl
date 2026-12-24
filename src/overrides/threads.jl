# Threads (`nthreads >= 2`): the OS threads of a program, which `start_thread` makes. What they run is the code of the program, with its own handlers, exceptions, and heap state (the
# allocator has a chunk for each thread). Each thread has a scheduler of its own, and a task that another thread schedules is put in its inbox (see `overrides/tasks.jl`), so `@spawn` and
# `@threads` run on all of them. What the threads share, which is an object of the program (the symbols that are made, the functions that run at exit, the finalizers of a site, the tasks that
# `errormonitor` watches), is under a lock word (`with_lock_word`), and the heap and the loader of libraries have locks of their own.

"""
    StaticRuntime.start_thread(f, arg = C_NULL) -> Thread

Start a thread of the program that runs the C function `f` (a `@cfunction` of `Ptr{Cvoid}` that takes a `Ptr{Cvoid}`) on `arg`. Only in a program that has threads (`nthreads >= 2`), and as many
can be started as it has other than the first.
"""
function start_thread(f::Ptr{Cvoid}, arg::Ptr{Cvoid} = C_NULL, id::Int = Int(ccall(:static_thread_next, Int, ())))
    have_threads() || error("a thread is started in a program that was made with `nthreads >= 2`")
    2 <= id <= program_nthreads() || error("there is no thread ", id, " to start (the program has ", program_nthreads(), ")")
    # (the new thread says that it has started, and it is one that a collection waits for: this one is not, while it waits for that)
    safe_enter()
    handle = ccall(:static_thread_spawn, UInt, (Ptr{Cvoid}, Ptr{Cvoid}, Int), f, arg, id)
    safe_exit()
    handle == 0 && error("the system could not start a thread")
    return Thread(handle)
end

"A thread that `start_thread` made."
struct Thread
    handle::UInt
end

"Wait for the thread to end (what its function returned is not kept)."
function join_thread(t::Thread)
    safe_enter()
    ccall(:static_thread_join, Cvoid, (UInt,), t.handle)
    safe_exit()
    return nothing
end

# the number of the thread that runs, from 1
@override Base.Threads.threadid() = have_threads() ? Int(ccall(:static_thread_id, Int, ())) : 1

# What the threads wait and signal with (see `thread_sync_ir` in runtime/shims.jl): a spin lock on a word of memory that is 0 when it is free, and waiting for a 32-bit word to change
# (a thread that waits for the lock looks whether a collection waits for it: the thread that has the lock may be stopped by one)
@inline function spin_until(acquire::F) where {F}
    tries = 0
    while !acquire()
        # (what is waited for is held for a few instructions: a few tries are made before the thread gives up the processor, which is a call of the system)
        (tries += 1) <= 64 && continue
        poll_collection()
        Runtime.Heap.yield_cpu()
    end
    return nothing
end
@inline lock_word!(p::Ptr{UInt}) = spin_until(() -> last(Core.Intrinsics.atomic_pointerreplace(p, UInt(0), UInt(1), :acquire_release, :monotonic)))
# the words of locks (0: free)
lock_words(n::Int = 1) = fill!(Memory{UInt}(undef, n), UInt(0))
# whether the program has threads (see `have_stacks` for tasks that have stacks)
have_threads() = program_nthreads() >= 2
@inline unlock_word!(p::Ptr{UInt}) = (Core.Intrinsics.atomic_pointerset(p, UInt(0), :release); nothing)
# `f()` with the lock word held (with threads: with one, nothing else could hold it)
@inline function with_lock_word(f::F, lock::Ptr{UInt}) where {F}
    have_threads() || return f()
    lock_word!(lock)
    try
        return f()
    finally
        unlock_word!(lock)
    end
end
@inline with_lock_word(f::F, word::Memory{UInt}) where {F} = with_lock_word(f, pointer(word))
# waits while the word is `expected` (for `ns` nanoseconds at most, if that is not 0), and may return before: look at the word again. A collection does not wait for a thread that waits.
@inline function park(addr::Ptr{UInt32}, expected::UInt32, ns::UInt64 = UInt64(0))
    safe_enter()
    r = ccall(:static_park, Int32, (Ptr{UInt32}, UInt32, UInt64), addr, expected, ns)
    safe_exit()
    return r
end

# The collector (see "threads" in runtime/heap.jl): a thread that waits is where a collection can go on without it (`safe_enter` until `safe_exit`: what is between must not change the heap), and one that waits
# for another looks whether a collection waits for it (`poll_collection`). The commands do nothing in a program that does not collect.
@inline safe_enter() = (heap_command(Runtime.Heap.SAFE_ENTER); nothing)
@inline safe_exit() = (heap_command(Runtime.Heap.SAFE_EXIT); nothing)
@inline poll_collection() = (heap_command(Runtime.Heap.POLL); nothing)
@inline wake(addr::Ptr{UInt32}) = ccall(:static_wake, Cvoid, (Ptr{UInt32},), addr)

# `GC.safepoint()`: where a loop that does not allocate lets a collection that waits for the thread go on (the other places are the allocations, the locks and the waits)
@override Base.GC.safepoint() = poll_collection()
