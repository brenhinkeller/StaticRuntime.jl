# # A shared library: statistics for C, Python, or Julia
#
# A shared library is compiled code that other programs call: the functions are symbols in it, and any language that can load a
# library and call a C function (C, Python with `ctypes`, Rust, R, Julia with `ccall`) can use them. So Julia can be the
# language that a fast piece of a program is written in, without the program needing Julia.
#
# What the functions take and give is what C has: numbers, and pointers for arrays (with their length as another argument).
# The code inside is ordinary Julia.

# ## Two functions
#
# `mean_and_deviation` reads `n` numbers from a pointer and writes the mean and the standard deviation to another. `collatz`
# is the number of steps that the sequence of the Collatz problem takes to reach 1: a function of a number, as C would write it.

function mean_and_deviation(out::Ptr{Float64}, x::Ptr{Float64}, n::Int)
    xs = unsafe_wrap(Array, x, n)
    m = sum(xs) / n
    unsafe_store!(out, m, 1)
    unsafe_store!(out, sqrt(sum(v -> (v - m)^2, xs) / (n - 1)), 2)
    return nothing
end

function collatz(n::Int)
    steps = 0
    while n != 1
        n = iseven(n) ? n ÷ 2 : 3n + 1
        steps += 1
    end
    return steps
end

# ## A recurrence
#
# `smooth` is an exponential moving average: each value is `alpha` of the new sample and the rest of the value before it. It
# is the kind of loop that is slow in Python, because each value depends on the one before it, so it cannot be written as an operation on
# the whole array (which is what makes NumPy fast). In Julia it is a loop, and it is as fast as one in C.

function smooth(out::Ptr{Float64}, x::Ptr{Float64}, n::Int, alpha::Float64)
    acc = unsafe_load(x, 1)
    for i in 1:n
        acc = alpha * unsafe_load(x, i) + (1 - alpha) * acc
        unsafe_store!(out, acc, i)
    end
    return nothing
end
