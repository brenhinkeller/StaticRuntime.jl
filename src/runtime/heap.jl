# The heap of compiled programs: where everything that Julia allocates comes from, and the garbage collector that frees
# what is not used any more.
#
# This is written in Julia, over raw pointers, and compiled with StaticCompiler like any other code (once for the
# session, and the code is cached: see `link_heap!` in `heap_link.jl`). It must not allocate, throw or dispatch
# dynamically: that is what the pipeline itself checks. Its state is in a global of its own (an LLVM global, and not a
# Julia object, which would be an address in this process: it has to be in the module as it is).
#
# Objects have a header of 16 bytes before them (the type tag, written by the code that allocates, and padding that
# makes the object 16-byte aligned), and are all zero when allocated.
#
# There are two allocators. `alloc_nogc` hands out memory from chunks and never frees it. `alloc` is a *conservative,
# non-moving, mark and sweep* garbage collector, which is safe for all code that Julia can generate:
#
# * What can refer to an object is looked for without knowing the types: every word of the stack (and the registers), of
#   the data of the program that can refer to heap objects, and of the objects that are reached, that is the address of
#   an object, or of anything inside it (or just after it, which is what a loop that has gone past the end of an array
#   holds), keeps it. A number that looks like an address keeps an object that is not used: it can't make anything
#   unsafe. Objects don't move, so the addresses that the code holds are still right.
# * What is known is the kind of allocation: whether the object can hold references (see `ATOMIC`), which is decided
#   when compiling, from the type. Objects that can't (strings, arrays of numbers, boxed numbers) are not looked inside.
# * Small objects are in blocks of one size class, each with a bitmap of the cells that are in use and one of those that
#   were reached; large objects have memory of their own.

module Heap

using StaticTools: StaticTools, calloc, malloc, free, fflush, fwrite, strlen, @symbolcall, @c_str

const NORMAL, ATOMIC = 0, 1 # the kinds of allocation: the object may have references, or it has none

## the memory of the heap

# the commands that the program can give the heap (see `command`)
const COLLECT, LIVE_BYTES, COLLECTIONS, HEAP_BYTES, DISABLE, ENABLE = -1, -2, -3, -4, -5, -6
# (a finalizer is given in two commands: the function, and then the object; a command has one argument, which is the
# `kind` of an allocation)
const FINALIZER_FUNCTION, FINALIZER_OBJECT, FINALIZER_SITE = -7, -8, -9 # (a C function, the object that it is for, or the number of a site of `finalizer(f, x)`: see `overrides/gc.jl`)
# the stacks of the tasks (see `overrides/tasks.jl`): the address of a table, `{ number of entries, (saved stack pointer, base of the stack, the task that owns it, the memory that it is in, its size, a mark)... }`, where an entry
# whose pointer is 0 is a stack that is not in use or is the one that runs; the base of the stack that runs (0 for that of the thread); and the base of the stack of the thread. A stack is looked at when its task has been reached
# (that of the thread has no task: it always is), and is freed, with the entry, when it has not been
const TASK_STACKS, CURRENT_BASE, THREAD_BASE = -10, -11, -12
# the threads (see "threads" below): a thread starts (the argument is the top of its stack) and ends, goes to where a collection can go on without it (a call that waits) and comes back, and looks whether one is waiting for it
const THREAD_ENTER, THREAD_EXIT, SAFE_ENTER, SAFE_EXIT, POLL = -13, -14, -15, -16, -17
# the finalizers of the thread are held back (a count: what a thread does that must not be interrupted by one, such as changing the list of the finalizers of a site), and let go
const FINALIZER_HOLD, FINALIZER_RELEASE = -18, -19
const FINALIZER_PRESSURE = UInt(1024)
const WORKER_STACK_SIZE = UInt(8) << 20 # the stack of a thread that is not the first (see `static_thread_spawn` in `shims.jl`)

const CHUNK_SIZE = 1 << 20 # for `alloc_nogc`
const LARGE_SIZE = CHUNK_SIZE >> 2

const BLOCK_SIZE = UInt(1 << 16) # of the blocks of the small objects, which are got in chunks of 16
const CHUNK_BLOCKS = 16
const HEADER = UInt(640) # at the start of a block (and what is in it: see `B_`), before the cells
const LARGE_HEADER = UInt(64) # of a large object, before it
const DEFER_MAX = UInt(1) << 20 # the large objects that are dead and are not larger are given back to the system by the threads that allocate, after the collection (see `free_deferred!`)
const MAX_SMALL = UInt(2048) # the largest cell: objects that don't fit are large
const NCLASSES = 23
const MIN_THRESHOLD = UInt(8) << 20 # bytes allocated between collections, at least, for each thread; and twice what is alive after one
const BITMAP_WORDS = 32 # (of 64 cells: 2048 cells are the most that a block has)

# the words of a block header, and of a large object's
const B_TYPE, B_CELL, B_NCELLS, B_KIND, B_CLASS, B_NEXT, B_CURSOR, B_CLEAN, B_ALLNEXT, B_POOLED = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
const B_ALLOC, B_MARK = 10, 10 + BITMAP_WORDS # the bitmaps: the cells in use, and the cells reached
const B_LIMIT = B_MARK + BITMAP_WORDS # the cell that ends the run of cells that are free, which the cursor is in (see `block_cell`)
@assert 8 * (B_LIMIT + 1) <= HEADER
const L_TYPE, L_SIZE, L_MARK, L_KIND, L_ALLNEXT = 0, 1, 2, 3, 4
const TYPE_BLOCK, TYPE_LARGE = UInt(1), UInt(2)

## the state: the words of a global

# The layout of the state, which is one global of the heap (see `state`): a word for each field, and a tuple of words for those that are a table. A field is read and written by its name
# (`sget(:bytes)`, `sset(:bytes, x)`, and with the index in the table, from 0, for those that are one: `sget(:cur, i)`), and where it is in the global is what the type says (`field_address`), so
# that there is no number to keep in step with another. (It is zero when the program starts.)
struct HeapState
    init::UInt       # (the heap is set up)
    # the threads: the lock of the heap (a thread that changes what is shared has it), whether a collection is waiting for the threads to stop, the number that changes when one is over (what they wait on), and the threads
    # that there are, as a table of the addresses of their `ThreadState`
    lock::UInt
    stop::UInt
    epoch::UInt
    threads::UInt
    threads_n::UInt
    threads_cap::UInt
    bytes::UInt      # got from the system, in all (the collector's)
    chunks::UInt     # of them
    # the blocks that have free cells, per kind and class (2 * NCLASSES words)
    partial::NTuple{2NCLASSES, UInt}
    # the chunks of the blocks, and the blocks and large objects
    chunk_cur::UInt
    chunk_end::UInt
    pool::UInt       # the blocks that are free, to be used for any class
    blockmap::UInt   # where the blocks are, by their address (see `block_of`): a table of the tables of the bits, for the addresses of 2^32 bytes each
    blocks::UInt     # all the blocks
    large::UInt      # all the large objects
    deferred::UInt   # the large objects that were not reached and are not freed yet (linked by `L_ALLNEXT`)
    # the extents: where there are objects, as triples, and how many of them are in order (see `sort_extents!`); the lowest and the highest address of any object
    ext::UInt
    ext_n::UInt
    ext_cap::UInt
    ext_sorted::UInt
    lo::UInt
    hi::UInt
    # the mark stack
    stack::UInt
    stack_n::UInt
    stack_cap::UInt
    # when to collect
    since::UInt      # bytes allocated since the last collection
    threshold::UInt  # the bytes that are allocated between collections
    live::UInt       # bytes that were alive after the last one
    collections::UInt
    collecting::UInt
    disabled::UInt   # (collections are off: `GC.enable(false)`)
    # what the program tells the collector, and the test of it
    xroots::UInt
    xroots_n::UInt
    stress::UInt
    stress_left::UInt
    scan_stack::UInt
    # the finalizers: (object, function or site, kind) triples, and the objects that wait for theirs to run: (object, site) pairs
    fin::UInt
    fin_n::UInt
    fin_cap::UInt
    pend::UInt
    pend_n::UInt
    pend_cap::UInt
    finalizing::UInt
end

# What each thread has of its own (the global that it is in is `thread_local` where there are threads, see `thread_local_state!`): the allocator that does not collect, which cuts the objects from
# a chunk of the thread, the blocks that it allocates from, and the stack that it runs on. The others are shared, and a thread changes them only with the lock of the heap (when there are threads).
# the words of the stack that are copied when a thread goes to where a collection can go on without it (the frames of the runtime that were called to do it, which are gone when it returns: see `enter_safe!`)
const SNAP_WORDS = 128
struct ThreadState
    nogc_cur::UInt   # where the next object is, in the chunk that is allocated from (0: none yet)
    nogc_stop::UInt  # the end of that chunk
    nogc_bytes::UInt # allocated by this allocator
    nogc_chunks::UInt # that it got from the system
    curbase::UInt    # the base of the stack that runs (0: that of the thread)
    stack_base::UInt # the base of the stack of the thread
    registered::UInt # (it is in the table of the threads)
    status::UInt     # 0: it runs (it changes the heap), 1: it is stopped, or in a call that waits: a collection goes on without it (its registers are saved, and `saved_sp` is where its stack is from)
    saved_sp::UInt
    tls_exc::UInt    # the exceptions that are thrown, and the scopes of the handlers, and the task of the thread: they are where the program keeps them for the thread (see `tls_root`)
    tls_scopes::UInt
    tls_task::UInt
    taskstacks::UInt # the stacks of the tasks of the thread that are not running (a table: see `TASK_STACKS`)
    fin_pending::UInt # the finalizer that was given, for the object that comes next (the function, and what kind it is)
    fin_kind::UInt
    fin_hold::UInt   # how many times the thread has held its finalizers back (see `FINALIZER_HOLD`)
    cur::NTuple{2NCLASSES, UInt} # per kind and class: the block that is allocated from
    snap_n::UInt     # the words of `snap` that are in use
    snap::NTuple{SNAP_WORDS, UInt} # a copy of the stack from `saved_sp` up, made when the thread was stopped (see `enter_safe!`)
    regs::NTuple{66, UInt} # where the registers are saved, while the stack is scanned (64 words, from an address that is a multiple of 16)
end

# whether a field is of the thread's (the layouts are constants, and this is known when compiling)
Base.@assume_effects :foldable is_thread_field(f::Symbol) = Base.fieldindex(ThreadState, f, false) != 0

Base.@assume_effects :foldable field_word(::Type{T}, f::Symbol) where {T} = Int(fieldoffset(T, Base.fieldindex(T, f))) >> 3 # (the index of the word, from 0)

# the globals (`linkonce_odr`, so that the definitions that come with each use are one global)
@inline @generated function state()
    ir = """
        @_static_heap_state = linkonce_odr hidden global [$(sizeof(HeapState) ÷ 8) x i64] zeroinitializer, align 16
        define i64 @state() alwaysinline {
          ret i64 ptrtoint (ptr @_static_heap_state to i64)
        }"""
    return :(Base.llvmcall(($ir, "state"), UInt, Tuple{}))
end
# (the name of the global of the state of a thread: `thread_local_state!` of `heap_link.jl` makes the globals that start with it `thread_local`)
const THREAD_STATE_GLOBAL = "_static_heap_thread"
@inline @generated function thread_state()
    ir = """
        @$THREAD_STATE_GLOBAL = linkonce_odr hidden global [$(sizeof(ThreadState) ÷ 8) x i64] zeroinitializer, align 16
        define i64 @thread_state() alwaysinline {
          ret i64 ptrtoint (ptr @$THREAD_STATE_GLOBAL to i64)
        }"""
    return :(Base.llvmcall(($ir, "thread_state"), UInt, Tuple{}))
end

# The words of the state by the name of the field, and with the index in the table (from 0) for the fields that are one: `sget(:bytes)`, `sset(:bytes, x)`, `sget(:cur, i)`. (An index of the whole
# global, and not an address that is added to: the address of the global and a constant index are one constant in the code, which is what the check for pointers that are embedded in code accepts.)
@inline sget(f::Symbol, i::Int = 0) = sget(Val(is_thread_field(f)), f, i)
@inline sget(::Val{false}, f::Symbol, i::Int) = unsafe_load(Ptr{UInt}(state()), field_word(HeapState, f) + i + 1)
@inline sget(::Val{true}, f::Symbol, i::Int) = unsafe_load(Ptr{UInt}(thread_state()), field_word(ThreadState, f) + i + 1)
@inline sset(f::Symbol, v::UInt, i::Int = 0) = sset(Val(is_thread_field(f)), f, v, i)
@inline sset(::Val{false}, f::Symbol, v::UInt, i::Int) = unsafe_store!(Ptr{UInt}(state()), v, field_word(HeapState, f) + i + 1)
@inline sset(::Val{true}, f::Symbol, v::UInt, i::Int) = unsafe_store!(Ptr{UInt}(thread_state()), v, field_word(ThreadState, f) + i + 1)

# the address of a field (for what is not a word of it, the registers)
@inline field_address(f::Symbol) = thread_state() + UInt(8 * field_word(ThreadState, f))
@inline ld(p::UInt, i::Int) = unsafe_load(Ptr{UInt}(p), i + 1) # the word `i` of memory at `p` (from 0)
@inline st(p::UInt, i::Int, v::UInt) = unsafe_store!(Ptr{UInt}(p), v, i + 1)

## threads
#
# A program with threads (`nthreads >= 2`) has a heap that they share. What a thread changes in the state that is shared, it changes with the lock of the heap, which it takes in the slow paths of an allocation (a
# block that is full, an object that is large, the commands): the allocation that is a few instructions is of the blocks that the thread has of its own, and has no lock. A collection (see `collect`) stops the
# other threads first. They are stopped when they are at a *safepoint*: where they poll (the slow paths, which are at least once for each block that is used up, and the wait for the lock), or in a call that waits
# (`SAFE_ENTER`, `SAFE_EXIT`), which does not change the heap, and whose registers and stack are looked at from where they were left. A thread that neither allocates nor waits holds up a collection until it does.
# (Nothing is stopped in a program that has one thread: `threaded` is false, and these are not called.)

# whether the program has threads: `link_heap!` defines this global for one that does (a reference to a symbol that may not be defined, as `stress_interval` has)
@inline threaded() = Base.llvmcall(("""
    @_static_gc_threads = extern_weak global i64
    define i64 @threaded() alwaysinline {
      %have = icmp ne ptr @_static_gc_threads, null
      br i1 %have, label %load, label %none
    load:
      %v = load i64, ptr @_static_gc_threads, align 8
      ret i64 %v
    none:
      ret i64 0
    }""", "threaded"), UInt, Tuple{}) != 0

# waiting on a word and waking those that wait (of the threads of the program: `static_park` and `static_wake`, which are weak references, so that a program that has no threads links without them)
@inline heap_park(addr::UInt, expected::UInt32) = Base.llvmcall(("""
    declare extern_weak i32 @static_park(ptr, i32, i64)
    define void @heap_park(i64 %a, i32 %e) alwaysinline {
      %have = icmp ne ptr @static_park, null
      br i1 %have, label %call, label %done
    call:
      %p = inttoptr i64 %a to ptr
      %r = call i32 @static_park(ptr %p, i32 %e, i64 0)
      br label %done
    done:
      ret void
    }""", "heap_park"), Cvoid, Tuple{UInt, UInt32}, addr, expected)
# the state of the thread that is not in the heap and can refer to objects (the exceptions that are thrown, and the scopes of the handlers, and the task): a global of the runtime that is `thread_local`, so that its address is
# not in the table of roots. `static_tls_roots` gives it for the thread that asks (0: the exceptions, 1: the scopes, 2: the task)
@inline tls_root(which::Int) = Base.llvmcall(("""
    declare extern_weak ptr @static_tls_roots(i64)
    define i64 @tls_root(i64 %w) alwaysinline {
      %have = icmp ne ptr @static_tls_roots, null
      br i1 %have, label %call, label %none
    call:
      %p = call ptr @static_tls_roots(i64 %w)
      %a = ptrtoint ptr %p to i64
      ret i64 %a
    none:
      ret i64 0
    }""", "tls_root"), UInt, Tuple{Int}, which)
const TLS_EXC_BYTES, TLS_SCOPE_BYTES, TLS_TASK_BYTES = 2048, 2048, 1024
@inline heap_wake(addr::UInt) = Base.llvmcall(("""
    declare extern_weak void @static_wake(ptr)
    define void @heap_wake(i64 %a) alwaysinline {
      %have = icmp ne ptr @static_wake, null
      br i1 %have, label %call, label %done
    call:
      %p = inttoptr i64 %a to ptr
      call void @static_wake(ptr %p)
      br label %done
    done:
      ret void
    }""", "heap_wake"), Cvoid, Tuple{UInt}, addr)

# atomic operations on the word `w` (from 0) of memory at an address (a word of the state or of another thread's, as the state is the one global: see `sget`)
@inline aload(base::UInt, w::Int) = Base.llvmcall(("""
    define i64 @aload(i64 %b, i64 %w) alwaysinline {
      %p = inttoptr i64 %b to ptr
      %g = getelementptr i64, ptr %p, i64 %w
      %v = load atomic i64, ptr %g seq_cst, align 8
      ret i64 %v
    }""", "aload"), UInt, Tuple{UInt, Int}, base, w)
@inline astore(base::UInt, w::Int, v::UInt) = Base.llvmcall(("""
    define void @astore(i64 %b, i64 %w, i64 %v) alwaysinline {
      %p = inttoptr i64 %b to ptr
      %g = getelementptr i64, ptr %p, i64 %w
      store atomic i64 %v, ptr %g seq_cst, align 8
      ret void
    }""", "astore"), Cvoid, Tuple{UInt, Int, UInt}, base, w, v)
@inline acas(base::UInt, w::Int, old::UInt, new::UInt) = Base.llvmcall(("""
    define i1 @acas(i64 %b, i64 %w, i64 %o, i64 %n) alwaysinline {
      %p = inttoptr i64 %b to ptr
      %g = getelementptr i64, ptr %p, i64 %w
      %r = cmpxchg ptr %g, i64 %o, i64 %n seq_cst seq_cst
      %ok = extractvalue { i64, i1 } %r, 1
      ret i1 %ok
    }""", "acas"), Bool, Tuple{UInt, Int, UInt, UInt}, base, w, old, new)
@inline aadd(base::UInt, w::Int, v::UInt) = Base.llvmcall(("""
    define i64 @aadd(i64 %b, i64 %w, i64 %v) alwaysinline {
      %p = inttoptr i64 %b to ptr
      %g = getelementptr i64, ptr %p, i64 %w
      %r = atomicrmw add ptr %g, i64 %v seq_cst
      ret i64 %r
    }""", "aadd"), UInt, Tuple{UInt, Int, UInt}, base, w, v)

# a field of the shared state, atomically
@inline aget(f::Symbol) = aload(state(), field_word(HeapState, f))
@inline aset(f::Symbol, v::UInt) = astore(state(), field_word(HeapState, f), v)
# a field of the state of the thread at `ts` (the address that `thread_state()` has in that thread)
@inline tget(ts::UInt, f::Symbol) = aload(ts, field_word(ThreadState, f))
@inline tset(ts::UInt, f::Symbol, v::UInt) = astore(ts, field_word(ThreadState, f), v)

@inline yield_cpu() = @symbolcall sched_yield()::Int32

# where the registers of the thread are saved: in its state, from an address that is a multiple of 16 (the `_setjmp` of Windows keeps `xmm6` to `xmm15` with `movaps`, which faults on an address that is not)
@inline registers_address(ts::UInt) = (ts + UInt(8 * field_word(ThreadState, :regs)) + 15) & ~UInt(15)

# the thread has the lock of the heap, or waits for it (and stops for a collection while it waits: the thread that has the lock may be the one that collects)
@noinline function heap_lock!()
    threaded() || return
    tries = 0
    while !acas(state(), field_word(HeapState, :lock), UInt(0), UInt(1))
        aget(:stop) != 0 && park_for_collection()
        # (what is done with the lock held is short: a few tries are made before the thread gives up the processor, which is a call of the system)
        (tries += 1) <= 64 && continue
        yield_cpu()
    end
    return
end
@noinline function heap_unlock!()
    threaded() && aset(:lock, UInt(0))
    return
end

# the threads that there are
@noinline function register_thread!(base::UInt)
    sset(:stack_base, base)
    sget(:registered) != 0 && return
    sset(:registered, UInt(1))
    sset(:tls_exc, tls_root(0))
    sset(:tls_scopes, tls_root(1))
    sset(:tls_task, tls_root(2))
    n = sget(:threads_n) % Int
    if n == sget(:threads_cap) % Int
        cap = n == 0 ? 8 : 2 * n
        new = UInt(calloc(1, cap * 8))
        new == 0 && out_of_memory()
        old = sget(:threads)
        i = 0
        while i < n
            st(new, i, ld(old, i))
            i += 1
        end
        old != 0 && free(Ptr{UInt8}(old))
        sset(:threads, new)
        sset(:threads_cap, cap % UInt)
    end
    st(sget(:threads), n, thread_state())
    sset(:threads_n, (n + 1) % UInt)
    return
end

@noinline function unregister_thread!()
    sget(:registered) == 0 && return
    sset(:registered, UInt(0))
    table = sget(:threads)
    n = sget(:threads_n) % Int
    me = thread_state()
    i = 0
    while i < n
        if ld(table, i) == me
            st(table, i, ld(table, n - 1))
            st(table, n - 1, UInt(0))
            sset(:threads_n, (n - 1) % UInt)
            break
        end
        i += 1
    end
    return
end

# the thread is where a collection can go on without it: its registers are saved, and where its stack is from
#
# The registers are saved by `_setjmp`, but not as the caller of the runtime had them: the functions that were called to get here (`static_alloc`, `command`, this one) keep what they use of the registers
# that a function keeps for its caller in their frames, and use them (the address of the state of the thread, for one, on aarch64 Linux). What the caller had in those registers is in the frames, which are
# gone when this returns: the thread goes on (to the call that it waits in, or to `exit_safe!`), whose frames are where those were, and what it wrote there is what a collection that looks at the stack from
# `saved_sp` would see instead of the references. So the part of the stack where those frames are is copied, before they are gone, and the collection looks at the copy as well.
@noinline function enter_safe!()
    buffer = registers_address(thread_state())
    save_registers(buffer)
    sp = stack_pointer()
    snapshot_stack!(sp)
    sset(:saved_sp, sp)
    astore(thread_state(), field_word(ThreadState, :status), UInt(1))
    return
end

# the words from `sp` up, as many as the copy has room for and the stack has (its base is where the thread keeps it, as `scan_threads` looks for it)
@inline function snapshot_stack!(sp::UInt)
    base = sget(:curbase) != 0 ? sget(:curbase) : own_stack_base()
    n = base > sp ? min(SNAP_WORDS, Int((base - sp) >> 3)) : 0
    i = 0
    while i < n
        sset(:snap, unsafe_load(Ptr{UInt}(sp + UInt(8i))), i)
        i += 1
    end
    sset(:snap_n, n % UInt)
    return
end

# wait while a collection is waiting for the threads (or is going on)
@inline function wait_for_collection()
    while aget(:stop) != 0
        e = aget(:epoch)
        aget(:stop) != 0 || break
        heap_park(state() + UInt(8 * field_word(HeapState, :epoch)), e % UInt32)
    end
    return
end

# the thread leaves where it was: it goes on when no collection is, and is again one that the collection waits for (it is stopped again if one has started in between)
@noinline function exit_safe!()
    ts = thread_state()
    while true
        wait_for_collection()
        astore(ts, field_word(ThreadState, :status), UInt(0))
        aget(:stop) == 0 && return
        astore(ts, field_word(ThreadState, :status), UInt(1))
    end
end

@noinline function park_for_collection()
    enter_safe!()
    exit_safe!()
    return
end

# stop the other threads (the thread that has the lock does this, to collect), and let them go on
@noinline function stop_world!()
    threaded() || return
    aset(:stop, UInt(1))
    table = sget(:threads)
    n = sget(:threads_n) % Int
    me = thread_state()
    i = 0
    while i < n
        t = ld(table, i)
        while t != me && tget(t, :status) == 0
            yield_cpu()
        end
        i += 1
    end
    return
end

@noinline function start_world!()
    threaded() || return
    aset(:stop, UInt(0))
    aadd(state(), field_word(HeapState, :epoch), UInt(1))
    heap_wake(state() + UInt(8 * field_word(HeapState, :epoch)))
    return
end

# look at the stacks and registers of the threads that were stopped
@noinline function scan_threads()
    threaded() || return
    table = sget(:threads)
    n = sget(:threads_n) % Int
    me = thread_state()
    i = 0
    while i < n
        t = ld(table, i)
        # (what each thread has of its own that can refer to objects, as the table of roots has of one that has none)
        a = ld(t, field_word(ThreadState, :tls_exc))
        a != 0 && scan(a, a + TLS_EXC_BYTES % UInt)
        a = ld(t, field_word(ThreadState, :tls_scopes))
        a != 0 && scan(a, a + TLS_SCOPE_BYTES % UInt)
        a = ld(t, field_word(ThreadState, :tls_task))
        a != 0 && scan(a, a + TLS_TASK_BYTES % UInt)
        if t != me
            base = ld(t, field_word(ThreadState, :curbase))
            base == 0 && (base = ld(t, field_word(ThreadState, :stack_base)))
            sp = ld(t, field_word(ThreadState, :saved_sp))
            regs = registers_address(t)
            scan(regs, regs + 512)
            snap = t + UInt(8 * field_word(ThreadState, :snap))
            scan(snap, snap + 8 * ld(t, field_word(ThreadState, :snap_n)))
            sp != 0 && base > sp && scan(sp, base)
        end
        i += 1
    end
    return
end

# (what the sweep does for the blocks of each thread: they were all given back)
@noinline function reset_thread_blocks()
    me = thread_state()
    n = sget(:threads_n) % Int
    table = sget(:threads)
    cur = field_word(ThreadState, :cur)
    i = 0
    while i < n
        t = ld(table, i)
        j = 0
        while j < 2 * NCLASSES
            st(t, cur + j, UInt(0))
            j += 1
        end
        i += 1
    end
    return
end

# What the program tells the collector (these are weak references, so that code without them, and the host, still link):
# the data that can refer to heap objects, as { count, (address, bytes)... }, and how often to collect (and poison what
# is freed) to find the objects that the collector doesn't know to be in use
@inline roots_table() = Base.llvmcall(("""
    @_static_gc_roots = extern_weak global i64
    define i64 @roots() alwaysinline {
      ret i64 ptrtoint (ptr @_static_gc_roots to i64)
    }""", "roots"), UInt, Tuple{})
@inline stress_interval() = Base.llvmcall(("""
    @_static_gc_stress = extern_weak global i64
    define i64 @stress() alwaysinline {
      ret i64 ptrtoint (ptr @_static_gc_stress to i64)
    }""", "stress"), UInt, Tuple{})

## the stack, and the registers

# the lowest address of the stack that is in use, after the registers have been saved in it (which `_setjmp` does)
@inline stack_pointer() = Base.llvmcall(("""
    declare ptr @llvm.stacksave.p0()
    define i64 @sp() alwaysinline {
      %p = call ptr @llvm.stacksave.p0()
      %i = ptrtoint ptr %p to i64
      ret i64 %i
    }""", "sp"), UInt, Tuple{})
# (`_setjmp` of the C library of Linux keeps the frame pointer of x86-64 with a mask, where the collector does not see what it points to: `llvm.eh.unwind.init` has the function that this is
# in save every register that the caller keeps, in its own frame, which is the part of the stack that is looked at, and so a reference that is only in one is found)
@inline save_registers(buffer::UInt) = Base.llvmcall(("""
    declare i32 @_setjmp(ptr) returns_twice
    declare void @llvm.eh.unwind.init()
    define i32 @save(i64 %b) alwaysinline {
      %p = inttoptr i64 %b to ptr
      call void @llvm.eh.unwind.init()
      %r = call i32 @_setjmp(ptr %p)
      ret i32 %r
    }""", "save"), Int32, Tuple{UInt}, buffer)
# the highest address of the stack of the main thread (not inlined: for a program made for another system than the host's these two are replaced where the heap is linked, see `link_heap!`)
@static if Sys.isapple()
    @noinline stack_base() = Base.llvmcall(("""
        declare ptr @pthread_self()
        declare ptr @pthread_get_stackaddr_np(ptr)
        define i64 @base() alwaysinline {
          %t = call ptr @pthread_self()
          %b = call ptr @pthread_get_stackaddr_np(ptr %t)
          %i = ptrtoint ptr %b to i64
          ret i64 %i
        }""", "base"), UInt, Tuple{})
elseif Sys.islinux()
    @noinline stack_base() = Base.llvmcall(("""
        @__libc_stack_end = external global ptr
        define i64 @base() alwaysinline {
          %b = load ptr, ptr @__libc_stack_end
          %i = ptrtoint ptr %b to i64
          ret i64 %i
        }""", "base"), UInt, Tuple{})
else
    @noinline stack_base() = unknown_stack_base() # (the stack is not known here: the collector can't be used. For a program for a system that has it (Windows), the function is replaced where the heap is linked)
end

# What the host that is neither macOS nor Linux (Windows) has for the base of the stack. It must be something that the compiler can not see the value of: `UInt(0)` is a constant that inference puts in the callers, so that the
# function is not called, and what replaces it where the heap is linked is never used: the collector then takes the stack to begin at 0, finds none of the roots that are on it, and frees what is in use. (A load that is
# `volatile` from a global of the program: a value that is not known when the code is compiled.)
@inline unknown_stack_base() = Base.llvmcall(("""
    @_static_unknown_stack_base = linkonce_odr hidden global i64 0, align 8
    define i64 @base() alwaysinline {
      %v = load volatile i64, ptr @_static_unknown_stack_base, align 8
      ret i64 %v
    }""", "base"), UInt, Tuple{})

# The stack size limit of the process (`getrlimit(RLIMIT_STACK)`): how far below the base the stack of the main thread
# can reach. The stacks of other threads are not within that distance of it (the system leaves a gap of that size under
# the stack of the main thread before where it puts them), so a stack pointer that is farther than that from the base is
# not on the stack of the main thread. A limit that is not set (infinity), or that can't be read, is taken to be 1 GiB.
# (a global of its own, and not a place in the state: an address that is the sum of that of the state and a number is
# not recognized as one of the program's own, and is reported as a pointer to a Julia object)
@inline rlimit_buffer() = Base.llvmcall(("""
    @_static_rlimit = linkonce_odr hidden global [2 x i64] zeroinitializer, align 16
    define i64 @rlimit() alwaysinline {
      ret i64 ptrtoint (ptr @_static_rlimit to i64)
    }""", "rlimit"), UInt, Tuple{})

@inline function rlimit_stack_size()
    buffer = rlimit_buffer() # (`struct rlimit`: the current limit, and the maximum)
    ok = @symbolcall getrlimit(Int32(3)::Int32, Ptr{UInt}(buffer)::Ptr{UInt})::Int32 # (RLIMIT_STACK is 3 on Linux and macOS)
    cur = ld(buffer, 0)
    return (ok != 0 || cur == typemax(UInt) || cur == 0) ? UInt(1) << 30 : cur
end

# how far below the base the stack of the thread can reach, which is known on macOS, and on Linux is the limit of the
# process
@static if Sys.isapple()
    @noinline stack_size() = Base.llvmcall(("""
        declare ptr @pthread_self()
        declare i64 @pthread_get_stacksize_np(ptr)
        define i64 @size() alwaysinline {
          %t = call ptr @pthread_self()
          %n = call i64 @pthread_get_stacksize_np(ptr %t)
          ret i64 %n
        }""", "size"), UInt, Tuple{})
else
    # (the stack of a thread that the program starts is `WORKER_STACK_SIZE`, which may be more than the limit of the process, that of the main thread)
    @noinline stack_size() = max(rlimit_stack_size(), WORKER_STACK_SIZE)
end

include("out_of_memory.jl")

@inline function zero_words(p::UInt, nbytes::UInt)
    i = 0
    n = (nbytes >> 3) % Int
    while i < n
        st(p, i, UInt(0))
        i += 1
    end
    return
end

@inline function fill_words(p::UInt, nbytes::UInt, v::UInt)
    i = 0
    n = (nbytes >> 3) % Int
    while i < n
        st(p, i, v)
        i += 1
    end
    return
end

## the allocator that never frees: memory comes from `calloc` in chunks (zero, and not touched until used), from which
## objects are cut one after the other; a large object has a chunk of its own

@noinline function nogc_chunk(n::UInt)
    chunks = sget(:nogc_chunks) + 1
    bytes = sget(:nogc_bytes) + n
    if n >= LARGE_SIZE
        p = calloc(1, reinterpret(Int, n))
        p == C_NULL && out_of_memory()
        sset(:nogc_bytes, bytes)
        sset(:nogc_chunks, chunks)
        return UInt(p)
    end
    p = UInt(calloc(1, CHUNK_SIZE))
    p == 0 && out_of_memory()
    sset(:nogc_cur, p + n)
    sset(:nogc_stop, p + CHUNK_SIZE)
    sset(:nogc_bytes, bytes)
    sset(:nogc_chunks, chunks)
    return p
end

# `gpu_gc_pool_alloc` without a collector: the object of `sz` bytes (after the header), as a pointer
function alloc_nogc(sz::Int, kind::Int)
    sz < 0 && return Ptr{UInt8}(command_nogc(sz))
    n = (reinterpret(UInt, sz) + 0x1f) & ~UInt(0xf) # (the header, and a multiple of 16)
    p = sget(:nogc_cur)
    if p != 0 && n <= sget(:nogc_stop) - p
        sset(:nogc_cur, p + n)
        sset(:nogc_bytes, sget(:nogc_bytes) + n)
        return Ptr{UInt8}(p + 16)
    end
    return Ptr{UInt8}(nogc_chunk(n) + 16)
end

# the commands (see `command`) of the heap that doesn't collect: it has nothing to do for most
@noinline function command_nogc(sz::Int)
    sz == HEAP_BYTES && return sget(:nogc_bytes)
    (sz == COLLECT || sz == LIVE_BYTES || sz == COLLECTIONS) && return UInt(0)
    (sz == DISABLE || sz == ENABLE) && return UInt(1)
    (sz == FINALIZER_FUNCTION || sz == FINALIZER_OBJECT || sz == FINALIZER_SITE) && return UInt(0) # (nothing is freed, so nothing is finalized)
    (sz == TASK_STACKS || sz == CURRENT_BASE || sz == THREAD_BASE) && return UInt(0) # (the stacks of tasks are looked at by a collector: there is none)
    (sz == FINALIZER_HOLD || sz == FINALIZER_RELEASE) && return UInt(0)
    (sz == THREAD_ENTER || sz == THREAD_EXIT || sz == SAFE_ENTER || sz == SAFE_EXIT || sz == POLL) && return UInt(0) # (nor are the threads: nothing stops them)
    out_of_memory()
    return UInt(0)
end

## size classes: the cell sizes (with the header of the object) are those of a list with steps that get larger

@inline function class_size(c::Int)
    c <= 6 && return UInt(32 + 16c)
    c <= 10 && return UInt(128 + 32 * (c - 6))
    c <= 14 && return UInt(256 + 64 * (c - 10))
    c <= 18 && return UInt(512 + 128 * (c - 14))
    return UInt(1024 + 256 * (c - 18))
end

@inline function size_class(total::UInt)
    total <= 32 && return 0
    total <= 128 && return Int((total - 32 + 15) >> 4)
    total <= 256 && return 6 + Int((total - 128 + 31) >> 5)
    total <= 512 && return 10 + Int((total - 256 + 63) >> 6)
    total <= 1024 && return 14 + Int((total - 512 + 127) >> 7)
    return 18 + Int((total - 1024 + 255) >> 8)
end

## the extents: where there are objects, as (start, end, header) triples, in order when a collection looks things up (`sort_extents!`): what an address is in

@noinline function register_extent(start::UInt, stop::UInt, header::UInt)
    n = sget(:ext_n) % Int
    cap = sget(:ext_cap) % Int
    ext = sget(:ext)
    if n == cap
        newcap = cap == 0 ? 256 : 2 * cap
        new = UInt(calloc(1, newcap * 24))
        new == 0 && out_of_memory()
        i = 0
        while i < 3n
            st(new, i, ld(ext, i))
            i += 1
        end
        ext != 0 && free(Ptr{UInt8}(ext))
        sset(:ext, new)
        sset(:ext_cap, newcap % UInt)
        ext = new
    end
    # (at the end: they are put in order when a collection needs them to be, `sort_extents!`. Putting each where it
    # goes, in an array that is in order, took as long as the number of extents, for each object that was allocated: a
    # program with many large objects, as live as there were 80000 of, was 30 times slower than Julia)
    i = n
    st(ext, 3i, start)
    st(ext, 3i + 1, stop)
    st(ext, 3i + 2, header)
    sset(:ext_n, (n + 1) % UInt)
    if sget(:lo) == 0 || start < sget(:lo)
        sset(:lo, start)
    end
    if stop > sget(:hi)
        sset(:hi, stop)
    end
    return
end

# the index (from 1) of the extent that starts last, at or before `p`, or 0
@inline function find_extent(p::UInt)
    ext = sget(:ext)
    lo = 0
    hi = sget(:ext_n) % Int
    # (the number of extents that start at or before `p`)
    while lo < hi
        mid = (lo + hi) >> 1
        if ld(ext, 3 * mid) <= p
            lo = mid + 1
        else
            hi = mid
        end
    end
    return lo
end

## blocks

@inline bitmap_get(b::UInt, base::Int, i::Int) = (ld(b, base + (i >> 6)) >> (i & 63)) & 1 != 0
@inline function bitmap_set(b::UInt, base::Int, i::Int)
    w = base + (i >> 6)
    st(b, w, ld(b, w) | (UInt(1) << (i & 63)))
    return
end

## where the blocks are: a table of the tables, by the address (the bits above the 16 of the block, and then the 16 below those: addresses of up to 48 bits), with a bit for each block

const BLOCK_SHIFT = 16
@assert BLOCK_SIZE == UInt(1) << BLOCK_SHIFT
const MAP_BITS = 16 # of an index in each of the tables
const MAP_MASK = (UInt(1) << MAP_BITS) - 1

# the block at `b` is one (the lock of the heap is held)
@noinline function block_map_set!(b::UInt)
    key = b >> BLOCK_SHIFT
    key >> MAP_BITS <= MAP_MASK || return # (an address that is not one of 48 bits is looked for in the extents: see `mark_word`)
    root = sget(:blockmap)
    if root == 0
        root = UInt(calloc(1, (MAP_MASK + 1) * 8 % Int))
        root == 0 && out_of_memory()
        sset(:blockmap, root)
    end
    i = Int(key >> MAP_BITS)
    leaf = ld(root, i)
    if leaf == 0
        leaf = UInt(calloc(1, (MAP_MASK + 1) ÷ 8 % Int))
        leaf == 0 && out_of_memory()
        st(root, i, leaf)
    end
    j = Int(key & MAP_MASK)
    st(leaf, j >> 6, ld(leaf, j >> 6) | UInt(1) << (j & 63))
    return
end

# the block that has the address `p` (not the start of one), or 0 if it is not in one
@inline function block_of(p::UInt)
    key = p >> BLOCK_SHIFT
    key >> MAP_BITS <= MAP_MASK || return UInt(0)
    root = sget(:blockmap)
    root == 0 && return UInt(0)
    leaf = ld(root, Int(key >> MAP_BITS))
    leaf == 0 && return UInt(0)
    j = Int(key & MAP_MASK)
    (ld(leaf, j >> 6) >> (j & 63)) & 1 != 0 || return UInt(0)
    return p & ~(BLOCK_SIZE - 1)
end

# a block for the cells of the class `c` and kind: one that has been freed, or the next of the chunk
@noinline function new_block(c::Int, kind::Int)
    b = sget(:pool)
    if b != 0
        sset(:pool, ld(b, B_NEXT))
        # (it has been used: the cells have to be zero when they are allocated, and the bitmaps are cleared)
        i = B_ALLOC
        while i < B_MARK + BITMAP_WORDS
            st(b, i, UInt(0))
            i += 1
        end
        st(b, B_CLEAN, UInt(0))
    else
        cur = sget(:chunk_cur)
        if cur == 0 || cur == sget(:chunk_end)
            # (the blocks are at addresses that are multiples of their size, so that the block that an address is in is found with a mask: the memory has the room to start at one)
            cur = UInt(calloc(1, (CHUNK_BLOCKS + 1) * BLOCK_SIZE % Int))
            cur == 0 && out_of_memory()
            cur = (cur + BLOCK_SIZE - 1) & ~(BLOCK_SIZE - 1)
            sset(:chunk_end, cur + CHUNK_BLOCKS * BLOCK_SIZE)
            sset(:chunks, sget(:chunks) + 1)
            sset(:bytes, sget(:bytes) + CHUNK_BLOCKS * BLOCK_SIZE)
        end
        b = cur
        sset(:chunk_cur, cur + BLOCK_SIZE)
        st(b, B_CLEAN, UInt(1))
        st(b, B_ALLNEXT, sget(:blocks))
        sset(:blocks, b)
        register_extent(b, b + BLOCK_SIZE, b)
        block_map_set!(b)
    end
    cs = class_size(c)
    st(b, B_TYPE, TYPE_BLOCK)
    st(b, B_CELL, cs)
    st(b, B_NCELLS, (BLOCK_SIZE - HEADER) ÷ cs)
    st(b, B_KIND, kind % UInt)
    st(b, B_CLASS, c % UInt)
    st(b, B_NEXT, UInt(0))
    st(b, B_CURSOR, UInt(0))
    st(b, B_LIMIT, UInt(0))
    st(b, B_POOLED, UInt(0))
    return b
end

## allocation

# the next cell of the block that is free, or 0. The cells that are in use are those of the bitmap, and those before the cursor; the free ones are in runs, which are found and
# zeroed all at once when the cursor gets to one (`next_run`), so that a cell is cut from the run with no more than the cursor moving
@inline function block_cell(b::UInt)
    i = ld(b, B_CURSOR) % Int
    i < ld(b, B_LIMIT) % Int || return next_run(b, i)
    st(b, B_CURSOR, (i + 1) % UInt)
    return b + HEADER + i % UInt * ld(b, B_CELL)
end

# the first cell of the next run of free cells, from the cell `i` (0 when there is none), with the cursor after it and the limit at the end of the run; what was in the cells is zeroed
@noinline function next_run(b::UInt, i::Int)
    n = ld(b, B_NCELLS) % Int
    while i < n && bitmap_get(b, B_ALLOC, i)
        i += 1
    end
    i < n || return UInt(0)
    j = i + 1
    while j < n && !bitmap_get(b, B_ALLOC, j)
        j += 1
    end
    cs = ld(b, B_CELL)
    cell = b + HEADER + i % UInt * cs
    ld(b, B_CLEAN) == 0 && zero_words(cell, (j - i) % UInt * cs) # (what was in them before)
    st(b, B_CURSOR, (i + 1) % UInt)
    st(b, B_LIMIT, j % UInt)
    return cell
end

# whether enough has been allocated since the last collection to do another (and the collector is not busy)
@inline collection_due() = sget(:since) >= sget(:threshold) && sget(:collecting) == 0 && sget(:disabled) == 0

@noinline function init!()
    sset(:init, UInt(1))
    sset(:threshold, MIN_THRESHOLD)
    base = stack_base()
    sset(:stack_base, base)
    sset(:scan_stack, base == 0 ? UInt(0) : UInt(1))
    s = stress_interval()
    if s != 0
        sset(:stress, unsafe_load(Ptr{UInt}(s)))
        sset(:stress_left, sget(:stress))
    end
    return
end

# the cell of a small object of the class `c`: from the block that is current, or the next with free cells, or a new one
@noinline function alloc_small_slow(c::Int, kind::Int)
    while true
        heap_lock!()
        cell = alloc_small_locked(c, kind)
        heap_unlock!()
        cell != 0 && return cell
        run_pending_finalizers() # (a collection was done, and the blocks that have free cells are not those that there were: the finalizers run with the lock not held, as they allocate)
    end
end

# (with the lock of the heap; 0 when a collection was done)
function alloc_small_locked(c::Int, kind::Int)
    sget(:init) == 0 && init!()
    ensure_registered!()
    idx = kind * NCLASSES + c
    stress = sget(:stress) != 0
    while true
        b = sget(:cur, idx)
        if b != 0
            cell = block_cell(b)
            if cell != 0
                stress && sset(:cur, UInt(0), idx) # (every allocation comes here)
                return cell
            end
        end
        if collection_due()
            collect(sget(:scan_stack) != 0)
            return UInt(0)
        end
        b = sget(:partial, idx)
        if b != 0
            sset(:partial, ld(b, B_NEXT), idx)
        else
            b = new_block(c, kind)
        end
        sset(:since, sget(:since) + BLOCK_SIZE)
        sset(:cur, b, idx)
    end
end

@noinline function alloc_large(total::UInt, kind::Int)
    # (the memory is got before the lock is taken: that is most of what an allocation of this size costs, and threads that allocate large objects at the same time would wait for
    # an object of the heap until `alloc_large_locked`: a collection that is made while it is not does not look at it, and it is not freed.
    # An object that cannot hold references is not zeroed, as in Julia: it is written before it is read, and zeroing is much of the cost of a large array)
    bytes = reinterpret(Int, LARGE_HEADER + total)
    base = UInt(kind == ATOMIC ? malloc(bytes) : calloc(1, bytes))
    base == 0 && out_of_memory()
    if kind == ATOMIC # (the header is zero as the rest of an object is: the flags in it are set when they are needed)
        for i in 0:Int(LARGE_HEADER ÷ 8) - 1
            st(base, i, UInt(0))
        end
    end
    heap_lock!()
    collected = false
    sget(:init) == 0 && init!()
    ensure_registered!()
    if collection_due()
        collect(sget(:scan_stack) != 0)
        collected = true
    end
    obj = alloc_large_locked(base, total, kind)
    d1 = take_deferred_locked()
    d2 = take_deferred_locked()
    heap_unlock!()
    d1 != 0 && free(Ptr{UInt8}(d1))
    d2 != 0 && free(Ptr{UInt8}(d2))
    collected && run_pending_finalizers()
    return obj
end

# a large object that was not reached by the last collections, and is not freed yet, taken out of the list (the lock of the heap is held), or 0: what it frees is a few for each that is allocated, which is as
# many as are dead for each that is alive, and each thread does its own, with the lock not held
@inline function take_deferred_locked()
    l = sget(:deferred)
    l == 0 && return UInt(0)
    sset(:deferred, ld(l, L_ALLNEXT))
    return l
end

function alloc_large_locked(base::UInt, total::UInt, kind::Int)
    st(base, L_TYPE, TYPE_LARGE)
    st(base, L_SIZE, total)
    st(base, L_KIND, kind % UInt)
    st(base, L_ALLNEXT, sget(:large))
    sset(:large, base)
    register_extent(base, base + LARGE_HEADER + total, base)
    # (what a large object costs is the memory of the system, and the cache that it goes through, for each byte of it, whatever the number of threads: it counts for as many as the threshold has grown
    # with, so that the bytes of large objects that are allocated between collections stay what they were)
    sset(:since, sget(:since) + total * max(UInt(1), sget(:threads_n)))
    sset(:bytes, sget(:bytes) + LARGE_HEADER + total)
    return base + LARGE_HEADER
end

# stress mode (see `stress_interval`): collect every so many allocations
@noinline function stress_step()
    heap_lock!()
    sget(:init) == 0 && init!()
    ensure_registered!()
    left = sget(:stress_left)
    collected = false
    if left <= 1
        sset(:stress_left, sget(:stress))
        if sget(:collecting) == 0 && sget(:disabled) == 0
            collect(sget(:scan_stack) != 0)
            collected = true
        end
    else
        sset(:stress_left, left - 1)
    end
    heap_unlock!()
    collected && run_pending_finalizers()
    return
end

# the base of the stack of the thread (the one that was registered, with threads: only the first has that of the system)
@inline own_stack_base() = threaded() ? sget(:stack_base) : stack_base()

# (the thread that is the first to use the heap is the one that runs `main`: the others register when they start, `THREAD_ENTER`)
@inline function ensure_registered!()
    threaded() && sget(:registered) == 0 && register_thread!(stack_base())
    return
end

# What the program can ask of the heap, as a negative size (which is never that of an allocation), so that the way to
# the allocator is the same: -1 collects, -2 is the number of bytes that were alive after the last collection, -3 the
# number of collections, -4 the bytes that the heap has from the system, -5 and -6 turn collections off and on (the
# answer is whether they were on). The numbers that are the answers are returned as an address.
@noinline function command(sz::Int, arg::Int)
    if sz == COLLECT
        heap_lock!()
        sget(:init) == 0 && init!()
        ensure_registered!()
        collect(sget(:scan_stack) != 0)
        heap_unlock!()
        run_pending_finalizers()
        return UInt(0)
    end
    if sz == POLL
        aget(:stop) != 0 && park_for_collection()
        return UInt(0)
    elseif sz == SAFE_ENTER
        enter_safe!()
        return UInt(0)
    elseif sz == SAFE_EXIT
        exit_safe!()
        return UInt(0)
    elseif sz == FINALIZER_HOLD
        sset(:fin_hold, sget(:fin_hold) + 1)
        return UInt(0)
    elseif sz == FINALIZER_RELEASE
        sset(:fin_hold, sget(:fin_hold) - 1)
        sget(:fin_hold) == 0 && run_pending_finalizers() # (what was queued meanwhile)
        return UInt(0)
    elseif sz == THREAD_ENTER
        heap_lock!()
        sget(:init) == 0 && init!()
        register_thread!(arg % UInt)
        heap_unlock!()
        return UInt(0)
    elseif sz == THREAD_EXIT
        heap_lock!()
        unregister_thread!()
        heap_unlock!()
        return UInt(0)
    end
    sz == LIVE_BYTES && return sget(:live)
    sz == COLLECTIONS && return sget(:collections)
    sz == HEAP_BYTES && return sget(:bytes)
    if sz == DISABLE || sz == ENABLE
        was = sget(:disabled) == 0 ? UInt(1) : UInt(0)
        sset(:disabled, sz == DISABLE ? UInt(1) : UInt(0))
        return was
    end
    if sz == TASK_STACKS
        sset(:taskstacks, arg % UInt)
        return UInt(0)
    elseif sz == CURRENT_BASE
        sset(:curbase, arg % UInt)
        return UInt(0)
    elseif sz == THREAD_BASE
        heap_lock!()
        sget(:init) == 0 && init!()
        heap_unlock!()
        base = sget(:stack_base)
        base == 0 && (base = stack_base(); sset(:stack_base, base))
        return base
    end
    if sz == FINALIZER_FUNCTION || sz == FINALIZER_SITE
        sset(:fin_pending, arg % UInt)
        sset(:fin_kind, sz == FINALIZER_SITE ? UInt(1) : UInt(0))
        return UInt(0)
    elseif sz == FINALIZER_OBJECT
        heap_lock!()
        add_finalizer(arg % UInt, sget(:fin_pending), sget(:fin_kind))
        heap_unlock!()
        return UInt(0)
    end
    out_of_memory() # (an allocation that is too large)
    return UInt(0)
end

## finalizers
#
# There are two kinds. A C function that takes the object (Julia's `ijl_gc_add_ptr_finalizer`: what `BigInt` has to free
# the memory that GMP allocated) is called, when a collection finds the object unreachable, before the object is freed
# (the memory is still as it was, and the function does not give the object another reference).
#
# A Julia function (`finalizer(f, x)`: what the wrappers of SuiteSparse, PCRE and MPI have) can't be called from here:
# the collector is compiled apart, and the code of `f` is the program's. The object is kept (it is marked, with what it
# refers to, as the finalizer may use it) and put in a queue of objects that wait; when the collection is over, each is
# handed to the program, which has a function that runs the finalizers of the site that registered it
# (`static_run_finalizer(site, object)`, written when linking: see `overrides/gc.jl`). The object is freed by the next
# collection that finds it unreachable, as it is not in the table any more.

@inline call_finalizer(f::UInt, obj::UInt) = Base.llvmcall(("""
    define void @callfin(i64 %f, i64 %o) alwaysinline {
      %fp = inttoptr i64 %f to ptr
      %op = inttoptr i64 %o to ptr
      call void %fp(ptr %op)
      ret void
    }""", "callfin"), Cvoid, Tuple{UInt, UInt}, f, obj)

# (the function of the program that runs a finalizer of the site: a reference to a symbol that may not be defined, so
# that this links without)
@inline call_site_finalizer(site::UInt, obj::UInt) = Base.llvmcall(("""
    declare extern_weak void @static_run_finalizer(i64, i64)
    define void @callsite(i64 %site, i64 %o) alwaysinline {
      %have = icmp ne ptr @static_run_finalizer, null
      br i1 %have, label %call, label %done
    call:
      call void @static_run_finalizer(i64 %site, i64 %o)
      br label %done
    done:
      ret void
    }""", "callsite"), Cvoid, Tuple{UInt, UInt}, site, obj)

@noinline function add_finalizer(obj::UInt, f::UInt, kind::UInt)
    (obj == 0 || f == 0) && return
    sget(:init) == 0 && init!()
    n = sget(:fin_n) % Int
    if n == sget(:fin_cap) % Int
        cap = n == 0 ? 64 : 2 * n
        new = UInt(calloc(1, cap * 24))
        new == 0 && out_of_memory()
        old = sget(:fin)
        i = 0
        while i < 3n
            st(new, i, ld(old, i))
            i += 1
        end
        old != 0 && free(Ptr{UInt8}(old))
        sset(:fin, new)
        sset(:fin_cap, cap % UInt)
    end
    table = sget(:fin)
    st(table, 3n, obj)
    st(table, 3n + 1, f)
    st(table, 3n + 2, kind)
    sset(:fin_n, (n + 1) % UInt)
    # (what the finalizer frees is memory that the collector doesn't count: each object counts as some, to collect in
    # time)
    sset(:since, sget(:since) + FINALIZER_PRESSURE)
    return
end

# whether the object at `p` was reached by the collection (what is not in the heap is not freed by it)
@inline function reached(p::UInt)
    (p < sget(:lo) || p > sget(:hi)) && return true
    e = find_extent(p)
    e > 0 || return true
    p <= ld(sget(:ext), 3 * (e - 1) + 1) || return true
    h = ld(sget(:ext), 3 * (e - 1) + 2)
    if ld(h, B_TYPE) == TYPE_BLOCK
        ld(h, B_POOLED) != 0 && return false
        data = h + HEADER
        p >= data || return true
        return bitmap_get(h, B_MARK, ((p - data) ÷ ld(h, B_CELL)) % Int)
    end
    return ld(h, L_MARK) != 0
end

# put (object, site) in the queue of those that wait for their finalizer
@noinline function queue_finalizer(obj::UInt, site::UInt)
    n = sget(:pend_n) % Int
    if n == sget(:pend_cap) % Int
        cap = n == 0 ? 64 : 2 * n
        new = UInt(calloc(1, cap * 16))
        new == 0 && out_of_memory()
        old = sget(:pend)
        i = 0
        while i < 2n
            st(new, i, ld(old, i))
            i += 1
        end
        old != 0 && free(Ptr{UInt8}(old))
        sset(:pend, new)
        sset(:pend_cap, cap % UInt)
    end
    queue = sget(:pend)
    st(queue, 2n, obj)
    st(queue, 2n + 1, site)
    sset(:pend_n, (n + 1) % UInt)
    return
end

# After marking, and before the sweep frees what was not reached: the objects of Julia finalizers that were not reached
# are kept and queued (what they refer to is kept as well, and so what the C finalizers of the others are for may be
# kept by them: so those are looked at after), and the C finalizers of the rest are run.
@noinline function run_finalizers()
    n = sget(:fin_n) % Int
    table = sget(:fin)
    queued = false
    i = 0
    while i < n
        obj = ld(table, 3i)
        if ld(table, 3i + 2) == 1 && !reached(obj)
            queue_finalizer(obj, ld(table, 3i + 1))
            mark_word(obj)
            st(table, 3i + 2, UInt(2)) # (queued: it leaves the table)
            queued = true
        end
        i += 1
    end
    queued && drain()
    keep = 0
    i = 0
    while i < n
        obj = ld(table, 3i)
        f = ld(table, 3i + 1)
        kind = ld(table, 3i + 2)
        if kind == 2
            # (queued above)
        elseif kind == 1 || reached(obj)
            st(table, 3keep, obj)
            st(table, 3keep + 1, f)
            st(table, 3keep + 2, kind)
            keep += 1
        else
            call_finalizer(f, obj)
        end
        i += 1
    end
    sset(:fin_n, keep % UInt)
    return
end

# Hand the objects that wait to the program, one at a time (not inside a collection: the finalizers allocate). One that
# is being run is not in the queue, and is on the stack of the finalizer, which is what keeps it; a collection that
# happens in a finalizer does not start another round.
@noinline function run_pending_finalizers()
    (sget(:pend_n) == 0 || sget(:fin_hold) != 0) && return # (nothing waits, as it does for most calls: a read that is wrong is of a queue that another thread runs, which put it there. Or the thread is changing a list that a finalizer changes: they are run when it lets go, or by another thread)
    heap_lock!() # (the flag and the queue are shared by the threads: one runs the finalizers, and the lock is not held while one runs)
    if sget(:finalizing) != 0
        heap_unlock!()
        return
    end
    sset(:finalizing, UInt(1))
    while sget(:pend_n) != 0
        n = (sget(:pend_n) - 1) % Int
        queue = sget(:pend)
        obj = ld(queue, 2n)
        site = ld(queue, 2n + 1)
        sset(:pend_n, n % UInt)
        heap_unlock!()
        call_site_finalizer(site, obj)
        heap_lock!()
    end
    sset(:finalizing, UInt(0))
    heap_unlock!()
    return
end

# `gpu_gc_pool_alloc`, with the collector: the object of `sz` bytes (after the header), of the `kind`, as a pointer
function alloc(sz::Int, kind::Int)
    usz = reinterpret(UInt, sz) # (the size of a command is negative, so that it is not small, and `+ 16` doesn't wrap around)
    if usz <= MAX_SMALL - 16
        total = usz + 16
        c = size_class(total)
        b = sget(:cur, kind * NCLASSES + c)
        if b != 0
            cell = block_cell(b)
            cell != 0 && return Ptr{UInt8}(cell + 16)
        end
        sget(:stress) != 0 && stress_step()
        return Ptr{UInt8}(alloc_small_slow(c, kind) + 16)
    end
    sz < 0 && return Ptr{UInt8}(command(sz, kind))
    sget(:stress) != 0 && stress_step()
    return Ptr{UInt8}(alloc_large(usz + 16, kind) + 16)
end

## marking

@inline function mark_push(start::UInt, nbytes::UInt)
    n = sget(:stack_n) % Int
    if n == sget(:stack_cap) % Int
        cap = n == 0 ? 1024 : 2 * n
        new = UInt(calloc(1, cap * 16))
        new == 0 && out_of_memory()
        old = sget(:stack)
        i = 0
        while i < 2n
            st(new, i, ld(old, i))
            i += 1
        end
        old != 0 && free(Ptr{UInt8}(old))
        sset(:stack, new)
        sset(:stack_cap, cap % UInt)
    end
    stack = sget(:stack)
    st(stack, 2n, start)
    st(stack, 2n + 1, nbytes)
    sset(:stack_n, (n + 1) % UInt)
    return
end

# reach the cell `i` of the block, if it is in use
@inline function mark_cell(b::UInt, i::Int)
    i < ld(b, B_NCELLS) % Int || return
    (bitmap_get(b, B_ALLOC, i) || i < ld(b, B_CURSOR) % Int) || return # (not in use)
    bitmap_get(b, B_MARK, i) && return
    bitmap_set(b, B_MARK, i)
    if ld(b, B_KIND) == NORMAL
        cs = ld(b, B_CELL)
        mark_push(b + HEADER + i % UInt * cs + 16, cs - 16)
    end
    return
end

@inline function mark_large(l::UInt)
    ld(l, L_MARK) != 0 && return
    st(l, L_MARK, UInt(1))
    ld(l, L_KIND) == NORMAL && mark_push(l + LARGE_HEADER + 16, ld(l, L_SIZE) - 16)
    return
end

# an address in the block `h`: the cell that it is in, and the one before if it is just after it. (Not `@inline`: that adds 5 kB of code to each of the mark loops, which takes a program that allocates over
# a page of 16 kB, and its file 16 kB larger; the call costs 5% of the time of a program that marks a lot)
@noinline function mark_in_block(h::UInt, p::UInt)
    ld(h, B_POOLED) != 0 && return
    data = h + HEADER
    p >= data || return
    cs = ld(h, B_CELL)
    i = ((p - data) ÷ cs) % Int
    mark_cell(h, i)
    # at the start of a cell it may be just after the cell before
    i > 0 && (p - data) == i % UInt * cs && mark_cell(h, i - 1)
    return
end

# an address in the extent (index from 1) `e`, as one that a word may hold
@inline function mark_in(e::Int, p::UInt)
    ext = sget(:ext)
    p <= ld(ext, 3 * (e - 1) + 1) || return # (just after the end is allowed)
    h = ld(ext, 3 * (e - 1) + 2)
    if ld(h, B_TYPE) == TYPE_BLOCK
        mark_in_block(h, p)
    else
        p >= h + LARGE_HEADER && mark_large(h)
    end
    return
end

# `p`, a word that may be a reference: reach what it is in
@inline function mark_word(p::UInt)
    (p < sget(:lo) || p > sget(:hi)) && return
    # (an address in a block, and not at the start of one, where it can be just after the block before: the block is found by the address, and the extents are looked at for the others)
    if p & (BLOCK_SIZE - 1) != 0
        h = block_of(p)
        h != 0 && return mark_in_block(h, p)
    end
    e = find_extent(p)
    e > 0 && mark_in(e, p)
    # (an address that is the start of an extent may be just after the one before)
    if e > 1 && p == ld(sget(:ext), 3 * (e - 1))
        mark_in(e - 1, p)
    end
    return
end

# the words of memory from `lo` to `hi`
@inline function scan(lo::UInt, hi::UInt)
    p = (lo + 7) & ~UInt(7)
    while p + 8 <= hi
        mark_word(unsafe_load(Ptr{UInt}(p)))
        p += 8
    end
    return
end

# reach everything that what is on the mark stack refers to
@noinline function drain()
    while sget(:stack_n) != 0
        n = sget(:stack_n) - 1
        sset(:stack_n, n)
        stack = sget(:stack)
        start = ld(stack, 2 * (n % Int))
        nbytes = ld(stack, 2 * (n % Int) + 1)
        scan(start, start + nbytes)
    end
    return
end

## sweeping

# keep what was reached: the cells in use are now those, and nothing is reached; the blocks without any are freed
@noinline function sweep()
    poison = sget(:stress) != 0
    for idx in 0:2*NCLASSES-1
        sset(:cur, UInt(0), idx)
        sset(:partial, UInt(0), idx)
    end
    threaded() && reset_thread_blocks()
    live = UInt(0)
    b = sget(:blocks)
    while b != 0
        if ld(b, B_POOLED) == 0
            cs = ld(b, B_CELL)
            n = ld(b, B_NCELLS) % Int
            nwords = (n + 63) >> 6
            count = 0
            w = 0
            while w < nwords
                m = ld(b, B_MARK + w)
                count += count_ones(m)
                if poison # the cells that are freed have what is in them destroyed (so that a use of one is seen)
                    old = ld(b, B_ALLOC + w)
                    cursor_cells = ld(b, B_CURSOR) % Int
                    j = 0
                    while j < 64 && 64w + j < n
                        i = 64w + j
                        inuse = ((old >> j) & 1) != 0 || i < cursor_cells
                        if inuse && ((m >> j) & 1) == 0
                            fill_words(b + HEADER + i % UInt * cs, cs, 0xdddddddddddddddd)
                        end
                        j += 1
                    end
                end
                st(b, B_ALLOC + w, m)
                st(b, B_MARK + w, UInt(0))
                w += 1
            end
            st(b, B_CURSOR, UInt(0))
            st(b, B_LIMIT, UInt(0))
            st(b, B_CLEAN, UInt(0))
            live += count % UInt * cs
            if count == 0
                st(b, B_POOLED, UInt(1))
                st(b, B_NEXT, sget(:pool))
                sset(:pool, b)
            elseif count < n
                idx = ld(b, B_KIND) % Int * NCLASSES + ld(b, B_CLASS) % Int
                st(b, B_NEXT, sget(:partial, idx))
                sset(:partial, b, idx)
            end
        end
        b = ld(b, B_ALLNEXT)
    end
    # the large objects that were not reached are freed
    prev = UInt(0)
    l = sget(:large)
    while l != 0
        nxt = ld(l, L_ALLNEXT)
        if ld(l, L_MARK) == 0
            prev == 0 ? sset(:large, nxt) : st(prev, L_ALLNEXT, nxt)
            drop_extent(l)
            size = ld(l, L_SIZE)
            sset(:bytes, sget(:bytes) - (LARGE_HEADER + size))
            if size <= DEFER_MAX # (the call that gives the memory back is much of what the world waits for, and is made by the threads that go on: see `take_deferred_locked`)
                st(l, L_ALLNEXT, sget(:deferred))
                sset(:deferred, l)
            else
                free(Ptr{UInt8}(l))
            end
        else
            st(l, L_MARK, UInt(0))
            live += ld(l, L_SIZE)
            prev = l
        end
        l = nxt
    end
    compact_extents!()
    return live
end

# The large object that starts at `l` is not in the heap any more: its extent is marked as dropped (the header is 0),
# and `compact_extents!` takes the dropped ones out when the sweep has gone through all of them (which is once, and not
# once for each: the array has as many as there are objects). The extents are in order when this is called, as a
# collection puts them (`sort_extents!`), and none is added during it.
@inline function drop_extent(l::UInt)
    e = find_extent(l)
    e > 0 || return
    ext = sget(:ext)
    ld(ext, 3 * (e - 1)) == l && st(ext, 3 * (e - 1) + 2, UInt(0))
    return
end

@noinline function compact_extents!()
    ext = sget(:ext)
    n = sget(:ext_n) % Int
    keep = 0
    i = 0
    while i < n
        if ld(ext, 3i + 2) != 0
            if keep != i
                st(ext, 3keep, ld(ext, 3i))
                st(ext, 3keep + 1, ld(ext, 3i + 1))
                st(ext, 3keep + 2, ld(ext, 3i + 2))
            end
            keep += 1
        end
        i += 1
    end
    sset(:ext_n, keep % UInt)
    sset(:ext_sorted, keep % UInt)
    return
end

# Put the extents in order of where they start, as the lookups need them to be: the ones that were added since the last
# time (the end of the array) are sorted (a heap sort, in place), and merged with the ones that were in order
@noinline function sort_extents!()
    n = sget(:ext_n) % Int
    m = sget(:ext_sorted) % Int
    m < n || return
    ext = sget(:ext)
    k = n - m
    base = m # (the first extent of the part that is not in order)
    # heap sort of `k` triples from `base`
    start = (k - 2) >> 1
    while start >= 0
        sift_down!(ext, base, start, k)
        start -= 1
    end
    last = k - 1
    while last > 0
        swap_extents!(ext, base, base + last)
        sift_down!(ext, base, 0, last)
        last -= 1
    end
    # merge with the part that is in order, from the end (the part that is not is copied: it is the one that the part in
    # order is moved over)
    if m > 0 && ld(ext, 3 * (m - 1)) > ld(ext, 3 * m)
        tmp = UInt(calloc(1, k * 24))
        tmp == 0 && out_of_memory()
        i = 0
        while i < 3k
            st(tmp, i, ld(ext, 3m + i))
            i += 1
        end
        a = m - 1
        b = k - 1
        dst = n - 1
        while b >= 0
            if a >= 0 && ld(ext, 3a) > ld(tmp, 3b)
                st(ext, 3dst, ld(ext, 3a)); st(ext, 3dst + 1, ld(ext, 3a + 1)); st(ext, 3dst + 2, ld(ext, 3a + 2))
                a -= 1
            else
                st(ext, 3dst, ld(tmp, 3b)); st(ext, 3dst + 1, ld(tmp, 3b + 1)); st(ext, 3dst + 2, ld(tmp, 3b + 2))
                b -= 1
            end
            dst -= 1
        end
        free(Ptr{UInt8}(tmp))
    end
    sset(:ext_sorted, n % UInt)
    return
end

@inline function swap_extents!(ext::UInt, i::Int, j::Int)
    for w in 0:2
        x = ld(ext, 3i + w)
        st(ext, 3i + w, ld(ext, 3j + w))
        st(ext, 3j + w, x)
    end
    return
end

# (the heap of the sort: the extent `root` of the `count` that start at `base`, moved down until the one that starts
# last of its children is not after it)
@inline function sift_down!(ext::UInt, base::Int, root::Int, count::Int)
    while true
        child = 2root + 1
        child < count || return
        if child + 1 < count && ld(ext, 3 * (base + child)) < ld(ext, 3 * (base + child + 1))
            child += 1
        end
        ld(ext, 3 * (base + root)) < ld(ext, 3 * (base + child)) || return
        swap_extents!(ext, base + root, base + child)
        root = child
    end
end

## collecting

# Zero the part of the stack below the caller (a function that has returned leaves what it kept there, and the frames of
# what is called next have slots that they do not write, which then hold what that was: an address of an object that is
# not used any more, which the collector, that looks at every word, would take for a reference).
@inline scrub_stack() = Base.llvmcall(("""
    declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
    define void @scrub() #0 {
      %buf = alloca [16384 x i8], align 16
      call void @llvm.memset.p0.i64(ptr %buf, i8 0, i64 16384, i1 true)
      ret void
    }
    attributes #0 = { noinline }""", "scrub"), Cvoid, Tuple{})

# scan the data that the program has told us about
@inline function scan_roots()
    table = roots_table()
    if table != 0
        n = ld(table, 0) % Int
        i = 0
        while i < n
            addr = ld(table, 1 + 2i)
            scan(addr, addr + ld(table, 2 + 2i))
            i += 1
        end
    end
    xr = sget(:xroots)
    xr != 0 && scan(xr, xr + sget(:xroots_n) * 8)
    pend = sget(:pend)
    pend != 0 && scan(pend, pend + sget(:pend_n) * 16) # (the objects that wait for their finalizer)
    return
end

# whether the object that the address `p` is in has been reached (a cell of a block, or a large object)
@inline function is_reached(p::UInt)
    (p < sget(:lo) || p > sget(:hi)) && return false
    e = find_extent(p)
    e > 0 || return false
    ext = sget(:ext)
    p <= ld(ext, 3 * (e - 1) + 1) || return false
    h = ld(ext, 3 * (e - 1) + 2)
    if ld(h, B_TYPE) == TYPE_BLOCK
        data = h + HEADER
        p >= data || return false
        return bitmap_get(h, B_MARK, ((p - data) ÷ ld(h, B_CELL)) % Int)
    end
    return ld(h, L_MARK) != 0
end

const TASK_ENTRY = 6 # (words of an entry of the table of the stacks of the tasks)

# The stacks of the tasks that are not running, each from where it was left (the registers of the task are on it: the switch pushed them there) to its base: those of the tasks that have been reached, and what they refer to,
# which can be other tasks (so it goes on until no stack is new). The stack of the thread has no task (0), and is always looked at.
@noinline function scan_task_stacks()
    progress = true
    while progress
        progress = false
        k = 0
        while k < stack_tables()
            table = stack_table(k)
            n = table == 0 ? 0 : ld(table, 0) % Int
            i = 0
            while i < n
                w = 1 + TASK_ENTRY * i
                sp = ld(table, w)
                base = ld(table, w + 1)
                owner = ld(table, w + 2)
                if sp != 0 && base > sp && ld(table, w + 5) == 0 && (owner == 0 || is_reached(owner))
                    st(table, w + 5, UInt(1))
                    scan(sp, base)
                    drain()
                    progress = true
                end
                i += 1
            end
            k += 1
        end
    end
    k = 0
    while k < stack_tables()
        table = stack_table(k)
        n = table == 0 ? 0 : ld(table, 0) % Int
        i = 0
        while i < n
            st(table, 6 + TASK_ENTRY * i, UInt(0)) # (the marks are taken away)
            i += 1
        end
        k += 1
    end
    return
end

# the tables of the stacks of the tasks: one for each thread (the scheduler of a thread has its own)
@inline stack_tables() = threaded() ? sget(:threads_n) % Int : 1
@inline function stack_table(k::Int)
    threaded() || return sget(:taskstacks)
    return ld(ld(sget(:threads), k), field_word(ThreadState, :taskstacks))
end

# The memory of the stack of a task, given back: the guard can be touched again first (it is the memory of `free`). A program for Windows has this function replaced by the one of that system (`stack_functions_ir`)
@noinline function free_stack(alloc::UInt)
    @symbolcall mprotect(Ptr{UInt8}(alloc)::Ptr{UInt8}, UInt(16384)::UInt, Int32(3)::Int32)::Int32
    @symbolcall free(Ptr{UInt8}(alloc)::Ptr{UInt8})::Nothing
    return
end

# The stacks of the tasks that were not reached are freed (the task that owns one is garbage, and what is on the stack, with it), and their entries are free for another
@noinline function free_dead_stacks()
    k = 0
    while k < stack_tables()
        table = stack_table(k)
        n = table == 0 ? 0 : ld(table, 0) % Int
        i = 0
        while i < n
            w = 1 + TASK_ENTRY * i
            owner = ld(table, w + 2)
            if owner != 0 && ld(table, w) != 0 && !is_reached(owner)
                alloc = ld(table, w + 3)
                alloc != 0 && free_stack(alloc)
                j = 0
                while j < TASK_ENTRY
                    st(table, w + j, UInt(0))
                    j += 1
                end
            end
            i += 1
        end
        k += 1
    end
    return
end

# Free what nothing refers to. `scan_stack`: whether the stack and the registers are looked at, which the program needs
# (and a test of the collector, which has the roots it chooses, does not).
@noinline function collect(scan_stack::Bool)
    sget(:init) == 0 && init!()
    scan_stack && scrub_stack()
    if scan_stack
        # The stack is what is looked at, from where it is now to the base of that of this thread. Code that runs on
        # another stack (a library called from a task of Julia, which has a stack of its own, or from a coroutine) has
        # references there that can't be found, so nothing is freed: it is not known which of the objects are in use.
        sp = stack_pointer()
        # (the stack of a task that runs is its own: its base is what the switch to it said, and the thread's `stack_size` is not its size)
        base = sget(:curbase) != 0 ? sget(:curbase) : own_stack_base()
        if !(sp < base && (sget(:curbase) != 0 || base - sp <= stack_size()))
            sset(:since, UInt(0))
            return
        end
    end
    sset(:collecting, UInt(1))
    stop_world!() # (the other threads are where they can be looked at: their registers are saved, and their stacks are from there)
    sort_extents!() # (the lookups of the marking need them in order)
    scan_roots()
    scan_threads()
    if scan_stack
        # the registers are saved in the state (a buffer in memory that is not the stack), and the stack is from here to
        # the base
        # (16-byte aligned: the `_setjmp` of Windows keeps `xmm6` to `xmm15` with `movaps`, which faults on an address that is not. It is the last 512 bytes of the state, which is 2048 bytes)
        buffer = (field_address(:regs) + 15) & ~UInt(15)
        save_registers(buffer)
        scan(buffer, buffer + 512)
        scan(stack_pointer(), sget(:curbase) != 0 ? sget(:curbase) : own_stack_base()) # (the base of the stack of the thread that is collecting, where that is known: a library may be called from other threads than that of the first allocation)
    end
    drain()
    sget(:fin_n) != 0 && run_finalizers()
    if scan_stack
        scan_task_stacks() # (after what the finalizers keep: it can refer to tasks)
        free_dead_stacks()
    end
    live = sweep()
    sset(:live, live)
    sset(:collections, sget(:collections) + 1)
    sset(:since, UInt(0))
    # (a collection stops all the threads, and starts them again: what that costs grows with their number, and the threads allocate at that many times the rate, so the least that is
    # allocated between collections is that of a thread for each one)
    sset(:threshold, max(MIN_THRESHOLD * max(UInt(1), sget(:threads_n)), 2 * live))
    sset(:collecting, UInt(0))
    start_world!()
    return
end

# for tests of the collector: when it collects by itself (the bytes allocated between collections: more than is ever
# allocated means never), and whether it looks at the stack
function configure(threshold::UInt, scan_stack::Int)
    sget(:init) == 0 && init!()
    sset(:threshold, threshold)
    sset(:scan_stack, scan_stack % UInt)
    return
end

# a collection when called by the program or a test: of what is not used, the stack and registers included or not
function collect_now(scan_stack::Int)
    collect(scan_stack != 0)
    run_pending_finalizers()
    return
end

end # module Heap
