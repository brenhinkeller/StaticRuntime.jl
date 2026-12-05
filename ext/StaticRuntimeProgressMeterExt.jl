# ProgressMeter.jl in a program. The package compiles as it is, but for `progress_map` (which `@showprogress map(...)`
# is): it shows the progress from a task that waits on a channel that the mapping fills. The tasks of a program run to
# their end on the one thread, so such a task can not wait for its caller. Here each call moves the meter on itself.

module StaticRuntimeProgressMeterExt

using StaticRuntime: @device_override
using ProgressMeter: ProgressMeter, Progress, ncalls, next!

@device_override function ProgressMeter.progress_map(args...; mapfun = map, progress = Progress(ncalls(mapfun, args...)),
                                                     channel_bufflen = 0, kwargs...)
    isempty(args) && return mapfun(; kwargs...)
    f = first(args)
    return mapfun(Base.tail(args)...; kwargs...) do x...
        value = f(x...)
        next!(progress)
        return value
    end
end

end
