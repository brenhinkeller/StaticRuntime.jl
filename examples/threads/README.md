# Threads

`mandelbrot.jl` prints the Mandelbrot set in the terminal, as the number of steps of each point, with one `Threads.@spawn` task for each row. `build.jl` compiles it
twice, for one thread and for four (`nthreads = 4`: the threads, their schedulers and the collector are part of the
executable, and it is about 210 kB), and runs both, so the two times can be compared.

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once
    julia --project=. build.jl

On a laptop the time goes from about 0.04 s to about 0.01 s. `nthreads >= 2` works for programs on macOS and Linux (and
on WebAssembly, as workers on a shared memory, on Node.js 24 or later). See [Known Limitations](../../docs/src/limits.md) and
`bench/multithreaded` for what scales and what does not.
