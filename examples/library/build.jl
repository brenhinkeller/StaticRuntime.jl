# ## Compiling it
#
# `compile_shlib` takes a list of the functions and the types of their arguments, and makes one library with all of them. Each
# function is a symbol, under its own name. The library is called `libstats`, with the `lib` that a linker looks for (it is used below).
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'   # once
# julia --project=. build.jl
# ```

using StaticRuntime, Libdl

include("stats.jl")

dir = mkpath(joinpath(@__DIR__, "build"))
path = compile_shlib(
    [
        (mean_and_deviation, (Ptr{Float64}, Ptr{Float64}, Int)),
        (collatz, (Int,)),
        (smooth, (Ptr{Float64}, Ptr{Float64}, Int, Float64)),
    ],
    dir, "libstats",
)
println(basename(path), ": ", round(filesize(path) / 1024; digits = 0), " kB")

# ## Calling it from Julia
#
# The library is loaded as any other, and the functions are called with `ccall`. (This Julia is here only to show that it
# works: the library does not need it.)

lib = dlopen(path)
x = [2.0, 4.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0]
out = zeros(2)
ccall(dlsym(lib, :mean_and_deviation), Cvoid, (Ptr{Float64}, Ptr{Float64}, Int), out, x, length(x))
println("mean ", out[1], ", deviation ", out[2])
println("collatz(27) = ", ccall(dlsym(lib, :collatz), Int, (Int,), 27))

# They give what the Julia functions give, for the same arguments:

collatz(27) == ccall(dlsym(lib, :collatz), Int, (Int,), 27)

# ## Calling it from Python, on NumPy arrays
#
# A NumPy array is a block of numbers, and a pointer to it is what the library takes. `use_stats.py` loads the library with `ctypes`,
# smooths 100,000 values with `smooth`, and compares the time with the same loop in Python (the results are the same). The one
# library is the same whatever the version of Python: only the library, and NumPy, are needed.
#
# ```python
# lib = ctypes.CDLL("build/libstats.dylib")     # libstats.so on Linux, libstats.dll on Windows
# lib.smooth.argtypes = [ndpointer(np.float64), ndpointer(np.float64), ctypes.c_long, ctypes.c_double]
# lib.smooth(out, x, len(x), 0.1)
# ```

python = Sys.which("python3")
if python !== nothing && success(pipeline(`$python -c "import numpy"`; stderr = devnull))
    run(`$python $(joinpath(@__DIR__, "use_stats.py")) $path`)
end

# ## Calling it from a compiled program
#
# Another program that is compiled can use the library, with `@ccall` as any program that calls C. It is linked with it by the
# `cflags` of `compile_executable`: the path of the library, or `-L` for its folder and `-l` for its name (`-lstats` for `libstats`).
# The program is `user.jl`: it calls `collatz`, which is not defined in it.

include("user.jl")

exe = compile_executable(main, (Vector{String},), dir, "user"; cflags = `-L$dir -lstats`)
run(`$exe`)

# The executable refers to the library by the place it has now, so the two are kept together (or the library is put where the system looks for libraries).
#
# ## Calling it from C
#
# ```c
# void mean_and_deviation(double *out, const double *x, long n);
# long collatz(long n);
# ```
#
# is a declaration, and `cc program.c -Lbuild -lstats` links it.
#
# The same functions can be compiled for a page, as a library for WebAssembly: see the group of examples for a browser, which starts with
# [Compiled Julia in a plain web page](web.md).
