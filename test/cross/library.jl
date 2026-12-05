# Functions of a library for WebAssembly, called from JavaScript (`test/cross/check_library.mjs`)
total(x::Ptr{Float64}, n::Int) = (s = 0.0; for i in 1:n; s += unsafe_load(x, i); end; s)
function sorted!(x::Ptr{Float64}, n::Int)
    v = sort!([unsafe_load(x, i) for i in 1:n])
    for i in 1:n; unsafe_store!(x, v[i], i); end
    return nothing
end
function shout(s::Ptr{UInt8})
    text = uppercase(unsafe_string(s))
    println(text)
    return length(text)
end
even(x::Int32) = iseven(x)
# (state that stays between calls, and enough allocation that the collector runs)
const SEEN = Dict{Int,String}()
function remember(k::Int)
    for i in 1:20_000; join(string.(1:20)); end
    SEEN[k] = string(k)^3
    return sum(length, values(SEEN); init = 0)
end
checked(x::Float64) = x < 0 ? error("negative") : sqrt(x)
# functions of the page (`@jsimport`), which JavaScript gives when it loads the library
using StaticRuntime: @jsimport
@jsimport function progress(step::Int, total::Int, fraction::Float64)::Bool
    return true
end
@jsimport function narrow(a::Int8, b::UInt16, c::Bool, x::Float32)::Int32
    return Int32(0)
end
@jsimport function done()::Nothing
end
function steps(n::Int)
    i = 0
    while i < n
        i += 1
        progress(i, n, i / n) || break
    end
    done()
    return i
end
narrowed(x::Int) = narrow((-x) % Int8, 0xffff, true, 1.5f0)
@jsimport function path(t::Vector{Float64}, steps::Vector{Int64}, flags::Vector{Bool}, small::Vector{Float32}, label::String)::Nothing
end
function send(n::Int)
    t = [i / 2 for i in 1:n]
    path(t, collect(1:n), [isodd(i) for i in 1:n], Float32[i for i in 1:n], "påth " * string(n))
    t[1:min(n, 1)] .= -1.0 # (what the page was given is a copy)
    path(t, Int64[], Bool[], Float32[], "")
    return nothing
end
const LIBRARY = [(send, (Int,)), (steps, (Int,)), (narrowed, (Int,)), (total, (Ptr{Float64}, Int)), (sorted!, (Ptr{Float64}, Int)), (shout, (Ptr{UInt8},)), (even, (Int32,)), (remember, (Int,)), (checked, (Float64,))]
