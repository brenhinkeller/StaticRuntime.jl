# `Timer`: Julia's is a timer of libuv, which needs the event loop. Here a timer is the object that Julia has (the same type, so a callback that takes a `Timer` is as it is in Julia), and a task that
# sleeps until its time (in the list of the timers of the scheduler, as `sleep` is: see `tasks.jl`) sets the flag and wakes the tasks that wait for it, once, or for every interval. The task is on the
# thread that made the timer. It needs tasks that have stacks (`nthreads >= 1`): without them there is nothing that runs while the one that waits for the timer waits.

const TIMER_MS = UInt64(1_000_000) # (nanoseconds in a millisecond)

# the fields of the timer are set as Julia's constructor does, without the handle of libuv (null, which nothing here looks at): the object is made by the runtime, as `new` of this type is its constructor's
@override function Base.Timer(timeout::Real; interval::Real = 0.0)
    timeout >= 0 || throw(ArgumentError("timer cannot have negative timeout of $timeout seconds"))
    interval >= 0 || throw(ArgumentError("timer cannot have negative repeat interval of $interval seconds"))
    have_stacks() || error("a `Timer` needs tasks that have stacks: make the program with `nthreads >= 1`")
    # (as Julia has it: libuv times out a millisecond early, so a timeout that is not zero is a millisecond longer)
    timeoutms = ceil(UInt64, timeout * 1000) + !iszero(timeout)
    intervalms = ceil(UInt64, interval * 1000)
    timer = ccall(:static_new_object, Any, (Any, Int), Base.Timer, sizeof(Base.Timer))::Base.Timer
    setfield!(timer, :cond, Base.ThreadSynchronizer())
    setfield!(timer, :isopen, true, :release)
    setfield!(timer, :timeout_ms, timeoutms)
    setfield!(timer, :interval_ms, intervalms)
    deadline = Base.time_ns() + timeoutms * TIMER_MS
    schedule(Task(() -> timer_ticks(timer, deadline)))
    return timer
end

# the task of a timer: at each time it is set, and those that wait go on. A timer that is closed has nothing more to do; one that has no interval is closed when it is set (and stays set, for those that wait after it)
function timer_ticks(timer::Base.Timer, deadline::UInt64)
    while true
        sleep_until!(scheduler(), current_task(), deadline)
        wait()
        (@atomic :acquire timer.isopen) || return nothing
        lock(timer.cond)
        try
            @atomic :monotonic timer.set = true
            iszero(timer.interval_ms) && (@atomic :release timer.isopen = false)
            notify(timer.cond, true)
        finally
            unlock(timer.cond)
        end
        iszero(timer.interval_ms) && return nothing
        deadline += timer.interval_ms * TIMER_MS
    end
end

# whether the timer was set (`false`: it was closed before). A timer with an interval is set again by its next time; a timer that has none stays set, as in Julia
@override function Base._trywait(timer::Base.Timer)
    lock(timer.cond)
    try
        while !(@atomic :acquire timer.set) && (@atomic :acquire timer.isopen)
            wait(timer.cond)
        end
        set = @atomic :acquire timer.set
        iszero(timer.interval_ms) || (@atomic :monotonic timer.set = false)
        return set
    finally
        unlock(timer.cond)
    end
end

@override function Base.close(timer::Base.Timer)
    lock(timer.cond)
    try
        @atomic :release timer.isopen = false
        notify(timer.cond, true) # (those that wait see that it is closed)
    finally
        unlock(timer.cond)
    end
    return nothing
end

# the function of `Timer(f, timeout)` is called at each time, by a task of its own, until the timer is closed (an error in it is said, and ends the timer's calls, as in Julia)
@override function Base.Timer(cb::Function, timeout; spawn::Union{Nothing, Bool} = nothing, kwargs...)
    timer = Base.Timer(timeout; kwargs...)
    schedule(Task(() -> timer_calls(cb, timer)))
    return timer
end

function timer_calls(cb::F, timer::Base.Timer) where {F}
    while Base._trywait(timer)
        try
            cb(timer)
        catch err
            msg = err isa ErrorException ? err.msg : nothing
            print(STDERR, msg isa String ? string("Error in Timer: ", msg, "\n") : string("Error in Timer: ", nameof(typeof(err)), "\n"))
            return nothing
        end
        isopen(timer) || return nothing
    end
    return nothing
end
