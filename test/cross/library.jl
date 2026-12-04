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
const LIBRARY = [(total, (Ptr{Float64}, Int)), (sorted!, (Ptr{Float64}, Int)), (shout, (Ptr{UInt8},)), (even, (Int32,)), (remember, (Int,)), (checked, (Float64,))]
