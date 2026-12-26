# Scalar elementary functions in a loop (`bench/math/run.jl`): the time of one call, in nanoseconds, over 4·10⁶ arguments, for each function in `ops.jl`.
include("ops.jl")

const N = 4_000_000

# the arguments, spread over [lo, hi] by the golden ratio (the same numbers in each language)
function fill_args!(xs::Vector{Float64}, lo::Float64, hi::Float64)
    for i in eachindex(xs)
        xs[i] = lo + (hi - lo) * ((i * 0.6180339887498949) % 1.0)
    end
    return xs
end

@inline function sum_over(f::F, xs::Vector{Float64}) where {F}
    s = 0.0
    @inbounds for i in eachindex(xs)
        s += f(xs[i])
    end
    return s
end

function report(name::String, f::F, xs::Vector{Float64}, lo::Float64, hi::Float64) where {F}
    fill_args!(xs, lo, hi)
    s = sum_over(f, xs)
    best = typemax(Int)
    for _ in 1:5
        t0 = time_ns()
        s = sum_over(f, xs)
        best = min(best, Int(time_ns() - t0))
    end
    println(name, " ", best / length(xs), " ", s)
    return nothing
end

let calls = [:(report($name, x -> $expr, xs, $lo, $hi)) for (name, expr, _, lo, hi) in OPS]
    @eval function run_math(xs::Vector{Float64})
        $(calls...)
        return nothing
    end
end
