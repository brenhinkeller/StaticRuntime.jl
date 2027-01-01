# ## Compiling it
#
# `compile_executable(main, (Vector{String},), dir, name; nthreads)` compiles `main` to an executable. The
# keyword `nthreads` says how many threads the program has:
#
# * `0` (the default) has no threads, and each task runs to its end when something waits for it. It makes the smallest programs.
# * `1` gives each task a stack of its own, so that tasks can wait for each other (channels, locks, `sleep`), on one thread.
# * `2` or more starts that many threads, each with its own scheduler and its own memory to allocate from, and a collector that
#   stops them when it needs to. (On macOS and Linux for programs, and on WebAssembly as workers.)
#
# So the same `main` is compiled twice, and both executables are run. The threads, the schedulers and the collector are in
# the executable: it is 175 kB with one thread, and 212 kB with four, and needs no Julia to run.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'   # once
# julia --project=. build.jl
# ```

using StaticRuntime

include("mandelbrot.jl")

dir = mkpath(joinpath(@__DIR__, "build"))

for nthreads in (1, 4)
    exe = compile_executable(main, (Vector{String},), dir, "mandelbrot_$nthreads"; nthreads)
    println("\n== nthreads = $nthreads: $(round(filesize(exe) / 1024; digits = 0)) kB")
    run(`$exe`)
end

# ## What it prints
#
# The picture is the same for both. The time depends on the machine: on a laptop, the rendering took 0.044 s on one thread and
# 0.012 s on four, a speed-up of 3.7 (it is the time of the tasks, from starting them to having their rows). `bench/multithreaded` in
# the repository measures what scales and what does not: allocation, locks, channels, atomics and random numbers as well as loops like this one.
#
# ```
# == nthreads = 4: 212.0 kB
#                                ......................................
#                            ...............................::.............
#                         .................................::+:::.............
#                      ....................................::-+--=::.............
#                    .....................................:::-=@--::...............
#                                             ⋮
# threads: 4, rendered in 0.012 s
# ```
