# # Bonito: sliders and a wave
#
# The [previous example](web.md) wrote the page by hand. If the page is made in Julia, with
# [Bonito](https://github.com/SimonDanisch/Bonito.jl), the same compiled library can be used from it: this is a web page whose sliders call Julia, with no Julia behind the page.
# The function is compiled to WebAssembly, and the page is a static set of files that any web server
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
# This file is a script, as `compile_script` takes: plain Julia, with no module around it and nothing in it that is about the
# compiler, and [`WasmLibrary`](@ref) reads the definitions of it (it also works out `const`s when compiling, and follows `include`). Anything that
# [`compile_shlib`](@ref) takes would do here, not only loops over numbers: see the [SciML page](sciml.md) for a function
# that runs a solver of differential equations.

function wave!(out::Ptr{Float64}, n::Int, frequency::Float64, damping::Float64)
    for i in 1:n
        t = (i - 1) / n
        unsafe_store!(out, exp(-damping * t) * sin(2pi * frequency * t), i)
    end
    return nothing
end

# The one thing that a library needs that a script does not: which functions are the library's, and the types of their arguments.
# `SIGNATURES` is a list of `(function, argument types)`.

const SIGNATURES = [(wave!, (Ptr{Float64}, Int, Float64, Float64))]
