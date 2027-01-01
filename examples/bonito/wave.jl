# # A page with compiled Julia: sliders and a wave
#
# A web page whose sliders call Julia, with no Julia behind the page. The function is compiled to WebAssembly, and
# the page, made with [Bonito](https://github.com/SimonDanisch/Bonito.jl), is a static set of files that any web server
# (or GitHub Pages) can serve. Moving a slider calls the compiled function in the browser, which is fast enough to be
# live.
#
# This page is in two parts: the function (this file), and the page that calls it (`build.jl`, below).

# ## The function
#
# A library for WebAssembly is made from functions with simple arguments: numbers, and pointers to numbers (which the
# page gives as typed arrays, `Float64Array` for a `Ptr{Float64}`). `wave!` fills the array `out` with `n` samples of a damped
# sine wave, `exp(-damping t) sin(2π frequency t)` for `t` from 0 to 1, and gives nothing back.
#
# It is plain Julia, and the module has nothing to do with the compiler. Anything that
# [`compile_shlib`](@ref) takes would do here, not only loops over numbers: see the [SciML page](sciml.md) for a function
# that runs a solver of differential equations.

module Wave

function wave!(out::Ptr{Float64}, n::Int, frequency::Float64, damping::Float64)
    for i in 1:n
        t = (i - 1) / n
        unsafe_store!(out, exp(-damping * t) * sin(2pi * frequency * t), i)
    end
    return nothing
end

# `compile_shlib` is given the functions as a list of `(function, argument types)`.

const SIGNATURES = [(wave!, (Ptr{Float64}, Int, Float64, Float64))]

end
