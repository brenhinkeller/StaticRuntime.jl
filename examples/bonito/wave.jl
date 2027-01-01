# The function that the page calls: the samples of a damped wave, written into `out`.
# (Anything that `compile_shlib` takes would do: numbers and pointers to numbers in, a number or `nothing` out.)
module Wave

function wave!(out::Ptr{Float64}, n::Int, frequency::Float64, damping::Float64)
    for i in 1:n
        t = (i - 1) / n
        unsafe_store!(out, exp(-damping * t) * sin(2pi * frequency * t), i)
    end
    return nothing
end

const SIGNATURES = [(wave!, (Ptr{Float64}, Int, Float64, Float64))]

end
