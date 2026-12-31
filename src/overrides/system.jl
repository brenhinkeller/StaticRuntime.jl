# Overrides for the system: time, `sleep`, locks, exit and `atexit`, the paths of libraries, `OncePerProcess`, signals,
# and deprecation warnings.

# `sleep` is a timer of libuv, which needs the event loop. Here a task that sleeps is put in the list of timers of the scheduler, and goes on when its time has come, when the others that are scheduled have run or are waiting
# (the thread sleeps, `nap`, when no task can run and one sleeps); where the tasks run to completion it is the tasks that are scheduled, run, and then `nap`

# the thread sleeps for `ns` nanoseconds (started again with the time that is left if a signal interrupts it)
function nap(ns::Int64)
    whole_s = ns ÷ 1_000_000_000
    nanos = ns % 1_000_000_000
    if program_system() isa Windows # (`Sleep` takes milliseconds, 32 bits of them: a longer time is some of them; what is left over a millisecond is slept)
        milliseconds = whole_s * 1000 + (nanos + 999_999) ÷ 1_000_000
        have_threads() && safe_enter() # (asleep: a collection does not wait for this thread)
        while milliseconds > 0
            step = min(milliseconds, Int64(0x7fffffff))
            usleep(step * 1000) # (`Sleep` of Windows, in StaticTools: milliseconds, rounded up, and so what `step` is)
            milliseconds -= step
        end
        have_threads() && safe_exit()
        return nothing
    end
    request = Ref((whole_s, nanos))
    left = Ref((Int64(0), Int64(0)))
    have_threads() && safe_enter() # (asleep: a collection does not wait for this thread)
    while ccall(:nanosleep, Cint, (Ref{NTuple{2, Int64}}, Ref{NTuple{2, Int64}}), request, left) != 0
        request[] = left[]
    end
    have_threads() && safe_exit()
    return nothing
end

@override function Base.sleep(sec::Real)
    sec >= 0 || throw(ArgumentError("sleep time must be nonnegative, got $sec"))
    isnan(sec) && throw(ArgumentError("sleep time must not be NaN"))
    ns = round(Int64, min(Float64(sec), 9.0e9) * 1e9) # (more than 285 years is as long)
    if have_stacks()
        sleep_until!(scheduler(), current_task(), Base.time_ns() + UInt64(ns))
        wait()
        return nothing
    end
    yield() # (the tasks that are scheduled run while the program sleeps: see `tasks.jl`)
    nap(ns)
    return nothing
end

# Locks. There is one thread, but there are tasks (see `tasks.jl`), and a task that holds a lock can `yield` to one that takes it. A lock keeps which task holds it, and how many times. A task that takes a lock that another holds waits
# for it (a `Condition` of the lock, as Julia's has) where the tasks have stacks; where they run to completion it can't (unless there are threads, and the holder may be on one): the holder is lower on the stack than the task that runs, and is not resumed before that one returns, and it is an error.
# (Base's `lock` is not used: it is made of the atomics and the scheduling of many threads.)
@override function Base.trylock(l::ReentrantLock)
    task = current_task()
    # (taken by one of the threads: the swap says which. Only the task that holds it changes the count)
    holder = (@atomicreplace :acquire :monotonic l.locked_by nothing => task).old
    if holder === nothing
        l.reentrancy_cnt = 0x00000001
    elseif holder === task
        l.reentrancy_cnt += 0x00000001
    else
        return false
    end
    return true
end

# With threads, a lock that is held is first tried again a number of times (what it is held for is a few instructions), and a task that waits for it says so in `havelock` (the bit that Julia has for it, `PARKED_BIT`), so that the one
# that unlocks wakes a task only when there is one: the task that waits says it, and then looks at the lock, and the one that unlocks frees it, and then looks at the bit (both in the order of the program, so one of them sees the other).
const LOCK_SPINS = 200
const PARKED_BIT = 0x02

@override function Base.lock(l::ReentrantLock)
    trylock(l) && return nothing
    have_stacks() || have_threads() || error("deadlock: a lock is held by a task that can't go on before the one that takes it returns (the tasks of a program run one at a time, each to its end)")
    if have_threads()
        for _ in 1:LOCK_SPINS
            (@atomic :monotonic l.locked_by) === nothing && trylock(l) && return nothing
        end
    end
    # (a task that waits for the lock is woken by the one that unlocks it, and tries again: another may have taken it first)
    c = l.cond_wait
    while true
        lock(c)
        try
            have_threads() && (@atomic :sequentially_consistent l.havelock = PARKED_BIT)
            # (looked at again with the lock of the condition held: the task that unlocks takes it to wake the ones that wait, so it is either seen to be free here, or the wake comes after this task is in the queue)
            trylock(l) && return nothing
            wait(c)
        finally
            unlock(c)
        end
    end
end

@override function Base.unlock(l::ReentrantLock)
    (@atomic :monotonic l.locked_by) === current_task() ||
        error(l.reentrancy_cnt == 0x00000000 ? "unlock count must match lock count" : "unlock from wrong thread")
    l.reentrancy_cnt -= 0x00000001
    if l.reentrancy_cnt == 0x00000000
        c = l.cond_wait
        if have_threads()
            @atomic :sequentially_consistent l.locked_by = nothing
            if ((@atomic :sequentially_consistent l.havelock) & PARKED_BIT) != 0x00
                # (with the lock of the condition held: see `lock`. The bit is cleared when no task is left in the queue: one that comes to wait sets it again with that lock held)
                # (the task is taken out of the queue with the lock held, and woken after it is let go: waking one is a call of the system, and the tasks that come to wait would spin for the lock of the condition that long)
                lock(c)
                local waiter = nothing
                try
                    isempty(c.waitq) || (waiter = popfirst!(c.waitq))
                    isempty(c.waitq) && (@atomic :sequentially_consistent l.havelock = 0x00)
                finally
                    unlock(c)
                end
                waiter === nothing || schedule(waiter, nothing)
            end
        else
            @atomic :release l.locked_by = nothing
            if !isempty(c.waitq) # (a task that waits for the lock goes on)
                lock(c)
                try
                    notify(c, nothing, false, false)
                finally
                    unlock(c)
                end
            end
        end
    end
    return nothing
end

@override Base.islocked(l::ReentrantLock) = (@atomic :monotonic l.locked_by) !== nothing

# (a condition that waits gives its lock up, however many times it is held, and takes it again)
@override function Base.unlockall(l::ReentrantLock)
    n = l.reentrancy_cnt
    l.reentrancy_cnt = 0x00000001
    unlock(l)
    return n
end

@override function Base.relockall(l::ReentrantLock, n::UInt32)
    lock(l)
    l.reentrancy_cnt = n
    return nothing
end

# The clocks (`jl_hrtime` and `jl_clock_now` are libjulia's, which is not there): those of StaticTools, which are `clock_gettime` of libc, and the
# performance counter and the file time of the system on Windows
@override Base.time_ns() = monotonic_clock_ns(program_system())
@inline monotonic_clock_ns(::System) = StaticTools.time_ns()
# (the C library of cosmopolitan has some of its constants as symbols, which are the numbers of the system that the program runs on: `CLOCK_MONOTONIC` is 1 on Linux, and another number on macOS and the BSDs)
@inline monotonic_clock_ns(::Linux{:cosmo}) = StaticTools.clock_gettime_ns(unsafe_load(cglobal(:CLOCK_MONOTONIC, Int32)))

@override Base.time() = StaticTools.realtime_ns() / 1e9

# There are `program_nthreads()` threads (one, if that is less)
@override Base.Threads.nthreads() = max(program_nthreads(), 1)
@override Base.Threads.maxthreadid() = max(program_nthreads(), 1) # (`OncePerThread`, and a package's per-thread scratch with it, asks)

# A program has no backtraces (they are made of the frames of the stack of Julia, and of its tables of the code): the ones that are asked for are empty, as the
# backtrace of an uncaught exception is (see `docs/src/limits.md`), so that `catch_backtrace()` and `stacktrace()` of a program that logs them compile
@override Base.backtrace() = Union{Ptr{Cvoid}, Base.InterpreterIP}[]
@override Base.catch_backtrace() = Union{Ptr{Cvoid}, Base.InterpreterIP}[]
@override Base.stacktrace() = Base.StackTraces.StackFrame[]
@override Base.stacktrace(c_funcs::Bool) = Base.StackTraces.StackFrame[]
@override Base.stacktrace(trace::Vector) = Base.StackTraces.StackFrame[]
@override Base.stacktrace(trace::Vector, c_funcs::Bool) = Base.StackTraces.StackFrame[]
@override Base.show_backtrace(io::IO, t::Vector) = nothing # (no frames: nothing to show; the table of the frames of Julia's code is not in the program)
@override Base.current_exceptions(; backtrace::Bool = true) = Base.ExceptionStack(NamedTuple{(:exception, :backtrace)}[])
@override Base.current_exceptions(task::Task; backtrace::Bool = true) = Base.ExceptionStack(NamedTuple{(:exception, :backtrace)}[])

# The time of day: `jl_gettimeofday` is a function of libjulia; `gettimeofday` is that of the C library (so
# `Dates.now()` and `today()` work: the zone is that of the machine that runs the program, from `localtime_r`)
@override function Base.Libc.TimeVal()
    if program_system() isa Windows # (its `struct timeval` has 32-bit fields: what `gettimeofday` writes is not a `TimeVal`)
        ns = StaticTools.realtime_ns()
        return Base.Libc.TimeVal(Int64(ns ÷ UInt64(1_000_000_000)), Int64(ns % UInt64(1_000_000_000) ÷ UInt64(1000)))
    end
    tv = Ref{Base.Libc.TimeVal}()
    status = ccall(:gettimeofday, Cint, (Ref{Base.Libc.TimeVal}, Ptr{Cvoid}), tv, C_NULL)
    status != 0 && error("unable to determine current time: ", status)
    return tv[]
end

# `disable_sigint(f)` (HiGHS calls its solver in it) defers what Julia does on a SIGINT (an `InterruptException`) with a
# count in the state of the thread, which a program does not have: a program has no handler that turns a SIGINT into an
# exception (it is ended by it, as a C program is), so there is nothing to defer
@override Base.sigatomic_begin() = nothing

@override Base.sigatomic_end() = nothing

# Deprecation warnings (`Base.depwarn`, which packages call from the methods that are deprecated) look at the options of
# the Julia that runs (`JLOptions()`, `--depwarn`), which a program does not have; and are not shown by default: nothing
# is done
@override Base.depwarn(msg, funcsym; force::Bool = false) = nothing

@override Base.depwarn_if_not_pure(args...) = nothing # (the deprecated properties of types, `Type.name`, which `@deprecate` reads)

# `exit(code)` ends the program with the status `code`, through the C library (which runs the functions of `atexit` and
# flushes the streams); Julia's tells the runtime, and runs them itself
@override Base.exit(code::Integer) = ccall(:exit, Union{}, (Cint,), Cint(code))

@override Base.exit() = ccall(:exit, Union{}, (Cint,), Cint(0))

# `atexit(f)`: the functions are run when the program ends, last registered first, as in Julia. The first `atexit` of
# the program registers one function of the C library (`atexit`), which runs them: it is run by the C library when
# `main` returns and when `exit` is called, whatever the entry point is, and before the streams are flushed. (The
# functions that the standard libraries register, SuiteSparse's, which shuts it down, which the system does by ending
# the process, are not kept.) An error in one of them does not stop the others. The functions are called by
# `call_callback`: they are the ones that were registered.
struct AtExit end

mutable struct AtExitState
    const hooks::Vector{Any}
    installed::Bool # (the function of the C library that runs them is registered)
    const lock::Memory{UInt} # (of the list, with threads)
end
AtExitState() = AtExitState(Any[], false, lock_words())
atexit_state() = per_program(AtExitState)


function run_atexit_hooks()
    while !isempty(atexit_state().hooks)
        f = pop!(atexit_state().hooks)
        try
            call_callback(AtExit, f)
        catch
        end
    end
    return nothing
end

@noinline function install_atexit_runner()
    atexit_state().installed && return nothing
    atexit_state().installed = true
    StaticTools.atexit(@cfunction(run_atexit_hooks, Cvoid, ()))
    return nothing
end

function add_atexit_hook!(f)
    state = atexit_state()
    with_lock_word(state.lock) do
        push!(state.hooks, f)
        install_atexit_runner()
    end
    return nothing
end

@generated function static_atexit(f::F) where {F}
    parent = parentmodule(F)
    standard = parent in (Base, Core) || nameof(parent) in (:LibSuiteSparse, :SparseArrays, :CHOLMOD, :UMFPACK, :SPQR)
    return standard ? :(nothing) : quote
        note_callback(AtExit, f)
        add_atexit_hook!(f)
        return nothing
    end
end

@override Base.atexit(f::Function) = static_atexit(f)

# `@time`, `@timed` and `@timev` (and `time_print`): the time is measured, and what Julia counts of the collector and the
# compiler is not: the heap does not count the bytes of each allocation, and nothing is compiled when the program runs. So
# the counters are zero, and `@time` writes only the seconds (`  0.000012 seconds`), and `@timed` has `bytes = 0`,
# `gctime = 0`, `compile_time = 0`. (`@allocated` needs the bytes, and is not supported; `@allocations` is -1.)
@generated zero_gc_num() = Expr(:call, Base.GC_Num, (:(zero($(fieldtype(Base.GC_Num, i)))) for i in 1:fieldcount(Base.GC_Num))...)
@override Base.gc_num() = zero_gc_num()
@override Base.cumulative_compile_timing(b::Bool) = nothing
@override Base.cumulative_compile_time_ns() = (UInt64(0), UInt64(0))
@override Base.Threads.lock_profiling(b::Bool) = nothing
# The number of allocations is not zero but -1, which `@allocations` returns to the program: 0 would be taken to be an answer
# (`@allocations f() == 0` would be true for a function that allocates), and -1 can only be taken to be none. `time_print`
# does not write what is counted.
@override Base.gc_alloc_count(diff::Base.GC_Diff) = -1
@override function Base.time_print(io::IO, elapsedtime, bytes = 0, gctime = 0, allocs = 0, lock_conflicts = 0, compile_time = 0, recompile_time = 0, newline = false; msg::Union{String, Nothing} = nothing)
    timestr = Base.Ryu.writefixed(Float64(elapsedtime / 1e9), 6)
    if msg isa String
        print(io, msg, ": ")
    else
        print(io, length(timestr) < 10 ? (" "^(10 - length(timestr))) : "")
    end
    print(io, timestr, " seconds", newline ? "\n" : "")
    nothing
end

# Libraries opened when the program runs (`Libdl.dlopen`, `dlsym`, `dlclose`): Julia's functions are those of libjulia
# (`jl_load_dynamic_library`, which also adds the extension and searches `DL_LOAD_PATH`), so these are the C library's
# `dlopen`, `dlsym` and `dlclose`. The flags of Libdl are Julia's own numbers, which are translated to those of the system.
# Not kept: `DL_LOAD_PATH`, `@executable_path/` in a name. The library is tried as it is and then with the extension.
function dl_flags(flags::UInt32)
    f = Cint(0)
    if program_system() isa MacOS
        flags & Runtime.Libdl.RTLD_LAZY != 0 && (f |= 0x1)
        flags & Runtime.Libdl.RTLD_NOW != 0 && (f |= 0x2)
        flags & Runtime.Libdl.RTLD_LOCAL != 0 && (f |= 0x4)
        flags & Runtime.Libdl.RTLD_GLOBAL != 0 && (f |= 0x8)
        flags & Runtime.Libdl.RTLD_NOLOAD != 0 && (f |= 0x10)
        flags & Runtime.Libdl.RTLD_NODELETE != 0 && (f |= 0x80)
        flags & Runtime.Libdl.RTLD_FIRST != 0 && (f |= 0x100)
    else
        flags & Runtime.Libdl.RTLD_LAZY != 0 && (f |= 0x1)
        flags & Runtime.Libdl.RTLD_NOW != 0 && (f |= 0x2)
        flags & Runtime.Libdl.RTLD_NOLOAD != 0 && (f |= 0x4)
        flags & Runtime.Libdl.RTLD_DEEPBIND != 0 && (f |= 0x8)
        flags & Runtime.Libdl.RTLD_GLOBAL != 0 && (f |= 0x100)
        flags & Runtime.Libdl.RTLD_NODELETE != 0 && (f |= 0x1000)
    end
    return f
end

@override function Runtime.Libdl.dlopen(s::AbstractString, flags::Integer = Runtime.Libdl.default_rtld_flags; throw_error::Bool = true)
    program_system() isa Windows && return windows_dlopen(s, throw_error)
    f = dl_flags(UInt32(flags))
    h = ccall(:dlopen, Ptr{Cvoid}, (Cstring, Cint), s, f)
    ext = string(".", Runtime.Libdl.dlext)
    h == C_NULL && !endswith(s, ext) && (h = ccall(:dlopen, Ptr{Cvoid}, (Cstring, Cint), string(s, ext), f))
    if h == C_NULL
        throw_error || return nothing
        msg = ccall(:dlerror, Cstring, ())
        error(msg == C_NULL ? "could not load library" : unsafe_string(msg))
    end
    return h
end

@override function Runtime.Libdl.dlsym(hnd::Ptr, s::Union{Symbol, AbstractString}; throw_error::Bool = true)
    hnd == C_NULL && throw(ArgumentError("NULL library handle"))
    program_system() isa Windows && return windows_dlsym(hnd, s, throw_error)
    p = ccall(:dlsym, Ptr{Cvoid}, (Ptr{Cvoid}, Cstring), hnd, s)
    if p == C_NULL
        throw_error || return nothing
        error("could not load symbol \"", s, "\"")
    end
    return p
end

@override Runtime.Libdl.dlclose(p::Ptr) = program_system() isa Windows ? windows_dlclose(p) : 0 == ccall(:dlclose, Cint, (Ptr{Cvoid},), p)

# the path of a `LazyLibrary`, as the compiler has it (see `host_dlpath` in `runtime/libraries.jl`)
@override Runtime.Libdl.dlpath(lib::Runtime.Libdl.LazyLibrary) = Runtime.host_dlpath(lib)

# `OncePerProcess` (what a library has to set itself up the first time that it is used: SuiteSparse, ...) and `OncePerThread`: Base's take a lock, wait for a task that is running the initializer, and tell
# the system of packages that the value is made (`jl_set_precompile_field_replace`). Here a task that asks while another runs the initializer can't wait for it (that one is lower on the stack), so it
# is an error, and so is asking again after the initializer has failed, as in Julia. The states are those of Base: 0 not run, 1 run, 2 failed, 3 running.
# (The embedded object of `OncePerProcess` starts as one that has not run: see `field_cut` in `runtime/objects.jl`.)
@noinline function once_not_ready(state::UInt8)
    state == 0x02 && error("the initializer of a `OncePerProcess` or `OncePerThread` failed previously")
    error("deadlock: the initializer of a `OncePerProcess` or `OncePerThread` is run by a task that can't go on before the one that asks for the value returns")
end

@override @inline function (once::Base.OncePerProcess{T, F})() where {T, F}
    state = @atomic once.state
    if state != 0x01
        state == 0x00 || once_not_ready(state)
        @atomic once.state = 0x03
        try
            once.value = once.initializer()
        catch
            @atomic once.state = 0x02
            rethrow()
        end
        @atomic once.state = 0x01
    end
    return once.value::T
end

# (there is one thread, so one value)
@override function Base.getindex(once::Base.OncePerThread{T, F}, tid::Integer) where {T, F}
    tid == 1 || throw(ArgumentError("thread id outside of allocated range"))
    if length(@atomic once.ss) == 0
        values = AtomicMemory{T}(undef, 1)
        states = AtomicMemory{UInt8}(undef, 1)
        @atomic states[1] = 0x00
        @atomic once.xs = values
        @atomic once.ss = states
    end
    states = @atomic once.ss
    state = @atomic states[1]
    if state != 0x01
        state == 0x00 || once_not_ready(state)
        @atomic states[1] = 0x03
        try
            value = convert(T, once.initializer())
            values = @atomic once.xs
            @atomic values[1] = value
        catch
            @atomic states[1] = 0x02
            rethrow()
        end
        @atomic states[1] = 0x01
    end
    values = @atomic once.xs
    return @atomic values[1]
end

# `rethrow()` with no exception (outside a `catch`, or in a task that was started from one) is an error, as in Julia
@override @noinline function Base.rethrow()
    ccall(:jl_current_exception, Ptr{Cvoid}, (Ptr{Cvoid},), C_NULL) == C_NULL && error("rethrow() not allowed outside a catch block")
    ccall(:jl_rethrow, Union{}, ())
end

# The entropy of the system: `Random.RandomDevice` (and with it `uuid4()`) reads the entropy of the system with `Libc.getrandom!`, which is libuv's
# `uv_random`. `getentropy` gives at most 256 bytes at a call.
@override function Libc.getrandom!(A::Union{Array, Base.RefValue})
    p = Ptr{UInt8}(pointer_from_objref(A))
    A isa Array && (p = Ptr{UInt8}(pointer(A)))
    n = sizeof(A)
    GC.@preserve A while n > 0
        m = min(n, 256)
        ok = getentropy(p, m) # (of StaticTools: the C library's, and `SystemFunction036` on Windows)
        ok == 0 || error("could not get entropy from the system")
        p += m
        n -= m
    end
    return A
end

# The memory of the machine (`Sys.total_memory()`, `Sys.free_memory()`, ...), which Base asks libuv for: the total from
# `sysctl` (macOS) or `sysconf` (Linux); what is free as libuv has it, the free pages of Mach's statistics (macOS) or
# `MemAvailable` of `/proc/meminfo` (Linux). The limit of a control group (`uv_get_constrained_memory`, Linux) is not
# read: the total is the physical memory.
function physical_memory()
    if program_system() isa MacOS
        v = Ref{UInt64}(0)
        n = Ref{Csize_t}(sizeof(UInt64))
        ok = ccall(:sysctlbyname, Cint, (Cstring, Ptr{UInt64}, Ptr{Csize_t}, Ptr{Cvoid}, Csize_t), "hw.memsize", v, n, C_NULL, 0) == 0
        return ok ? v[] : UInt64(0)
    else
        return UInt64(ccall(:sysconf, Clong, (Cint,), 85)) * UInt64(ccall(:sysconf, Clong, (Cint,), 30)) # (`_SC_PHYS_PAGES`, `_SC_PAGESIZE`)
    end
end
function free_memory_bytes()
    if program_system() isa MacOS
        info = zeros(UInt32, 40) # (a `vm_statistics_data_t`: the number of free pages is its first field)
        count = Ref{UInt32}(15)  # (`HOST_VM_INFO_COUNT`)
        host = ccall(:mach_host_self, UInt32, ())
        ok = GC.@preserve info ccall(:host_statistics, Cint, (UInt32, Cint, Ptr{UInt32}, Ptr{UInt32}), host, 2, pointer(info), count) == 0
        return ok ? UInt64(info[1]) * UInt64(ccall(:sysconf, Clong, (Cint,), 29)) : UInt64(0) # (2: `HOST_VM_INFO`; 29: `_SC_PAGESIZE`)
    elseif program_system() isa Linux{:cosmo}
        # (a file that is not there on the systems that are not Linux, which `sysconf` of the C library of cosmopolitan has the answer of, on all of them)
        return UInt64(ccall(:sysconf, Clong, (Cint,), 86)) * UInt64(ccall(:sysconf, Clong, (Cint,), 30)) # (`_SC_AVPHYS_PAGES`, `_SC_PAGESIZE`)
    else
        for line in eachline("/proc/meminfo")
            startswith(line, "MemAvailable:") && return parse(UInt64, split(line)[2]) * UInt64(1024)
        end
        return UInt64(ccall(:sysconf, Clong, (Cint,), 86)) * UInt64(ccall(:sysconf, Clong, (Cint,), 30)) # (`_SC_AVPHYS_PAGES`)
    end
end
@override Base.Sys.total_physical_memory() = physical_memory()
@override Base.Sys.total_memory() = physical_memory()
@override Base.Sys.free_physical_memory() = free_memory_bytes()
@override Base.Sys.free_memory() = free_memory_bytes()
