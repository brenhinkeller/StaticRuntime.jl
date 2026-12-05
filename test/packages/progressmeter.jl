# ProgressMeter. The meters write to a buffer, of which only what does not depend on the time is looked at.

using ProgressMeter

meter_text(p) = String(take!(p.output))

function pm_progress()
    p = Progress(opaque(4); dt = 0.0, output = IOBuffer(), barlen = 8, desc = "work")
    for i in 1:4
        next!(p; force = true, showvalues = [(:i, i)])
    end
    s = meter_text(p)
    println(occursin("work", s), " ", occursin(" 50%", s), " ", occursin("100%", s), " ", occursin("i: 2", s))
    return p.counter
end

function pm_threshold_and_unknown()
    p = ProgressThresh(1e-3; dt = 0.0, output = IOBuffer())
    x = Float64(opaque(1))
    while x > 1e-3
        x /= 4
        ProgressMeter.update!(p, x; force = true) # (other packages export an `update!` too)
    end
    q = ProgressUnknown(; dt = 0.0, output = IOBuffer(), spinner = true)
    next!(q; force = true)
    finish!(q)
    println(occursin("iterations", meter_text(p)), " ", occursin("✓", meter_text(q)))
    return p.counter + 10 * q.counter
end

function pm_showprogress_and_map()
    s = 0
    @showprogress output = IOBuffer() for i in 1:opaque(4)
        s += i
    end
    p = Progress(4; output = IOBuffer())
    v = progress_map(x -> x * s, 1:4; progress = p)
    w = @showprogress output = IOBuffer() map(x -> x + 1, v)
    println(v, " ", w)
    return p.counter
end

@testset "ProgressMeter" begin
    check_cases([pm_progress, pm_threshold_and_unknown, pm_showprogress_and_map])
end
