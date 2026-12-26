# Benchmarks and measurement tools

Tools to run by hand (none is part of the tests). Run them from the root of the repository, with Julia 1.14.

| File | What it measures |
|---|---|
| `singlethreaded/run.jl` | **Single-threaded performance and size**: eleven programs as StaticRuntime executables and in C or C++ (`clang -O2`) |
| `multithreaded/run.jl` | **Multithreaded performance**: the same kernels as a StaticRuntime executable, in Julia, and in C with OpenMP |
| `dispatch.jl` | What dynamic dispatch costs: compile time, binary size and run time of programs, and what the compiler split |
| `wasm_survey.jl` | Which cases of the test suite work when compiled for WebAssembly, and why the others fail |
| `unicode_layers.jl` | Checks the Unicode normalization replacement against utf8proc for every code point (a few minutes) |

Each file begins with a comment that says how to run it.

## Single-threaded benchmarks (`singlethreaded/`)

```
julia +1.14 --project=. bench/singlethreaded/run.jl [small] [optimize] [ffp_contract] [programs...]    # default: all programs
```

Each program is compiled by StaticRuntime, made again in C or C++ with `clang -O2` (`programs.c`, `programs.cpp`, `trees.cpp`), and run by Julia itself (the function of `programs.jl`, in a process of Julia); all three run with the same argument, and the answers they print have to agree (a row ends in `!` if not). The table has the time of the best of five runs (of the whole process for the compiled program and the C, so the start of it is in both; of the call, for Julia), the ratios `static/C` and `static/Julia`, and the size of the two files. The words `small`, `optimize` and `ffp_contract` are the options of `compile_executable` of the same names; with none, the programs are made as a user gets them (the default file is larger than the `small` one that the documentation quotes: `small` is 34 kB for a loop that does not allocate, and 85 kB for one that does).

| Program | What it does | Compares with |
|---|---|---|
| `fib` | Recursive `fib(38)` | C |
| `sieve` | Sieve of Eratosthenes up to 50M | C |
| `matmul` | 500×500 matrix product, written as loops | C |
| `mandel` | Mandelbrot set on a 1500×1500 grid, 50 iterations | C |
| `nbody` | The five bodies of the outer solar system, 5M steps (an array of structs) | C |
| `collatz` | Longest Collatz chain below 3M | C |
| `math` | `sin`, `exp`, `log`, `atan` and `sqrt` summed over 20M numbers | C (`libm`) |
| `trees` | Binary trees of depth up to 18, made and counted: many small allocations | C++ with `malloc` and `free` |
| `strings` | Build a string from a number, cut it, and parse it back, 2M times | C++ `std::string` |
| `sort` | Sort 3M integers | C++ `std::sort` |
| `hash` | Insert 2M integer keys in a hash table, and look up 2M | C++ `std::unordered_map` |

The loops have `@inbounds` (C has no checks) and the data are laid out as in C. A program that prints a `Float64` uses `printf` of StaticTools, as C does. The first seven read their size with `atol` from `argv` as C does; the others take `args::Vector{String}`.

### Reference results

Apple M1 Max, default options (no `small`), seconds; a smaller time is faster. The columns go in the order C, static, Julia, JuliaC (the times, and then the sizes, as the sizes of C, static and JuliaC); `static / JuliaC` is the time of `static` as a fraction of that of JuliaC, so below 1 it is faster. The `Julia` column is the same function run by `julia` (best of five calls after one that compiled it): it leaves out the start of Julia and the compilation, which the other two columns include or do not need, so it is the most favorable time for Julia. The `JuliaC` column is the program made by [JuliaC](https://github.com/JuliaLang/JuliaC.jl) (`--trim=safe`, the same Julia), timed as a process like `static`, so it includes the start of the Julia runtime that is bundled with it; `JuliaC MB` is the size of the whole bundle, which has to go with the executable (the executable file itself is 1.8 MB). JuliaC cannot resolve `println` to `stdout` (and what `--trim=unsafe-warn` makes crashes), so its programs are made from a copy in which `println(` is `Core.println(`; a program that it could not make would be left blank, and there is none. The C compiled by clang fuses multiplications and additions where Julia does not: with `ffp_contract` (see the options above) `mandel` is 0.99 of C (from 1.08) and `nbody` 0.96 (from 1.09); `matmul` and `math` do not change.

| Program | C/C++ (s) | static (s) | Julia (s) | JuliaC (s) | static / JuliaC | C kB | static kB | JuliaC MB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `fib` | 0.1181 | 0.1495 | 0.15 | 0.2056 | 0.73 | 33.5 | 55.0 | 98.4 |
| `sieve` | 0.1007 | 0.1091 | 0.1117 | 0.1146 | 0.95 | 33.6 | 56.0 | 98.4 |
| `matmul` | 0.02154 | 0.02147 | 0.02084 | 0.02723 | 0.79 | 33.6 | 51.7 | 98.4 |
| `mandel` | 0.121 | 0.1305 | 0.1295 | 0.1351 | 0.97 | 33.5 | 55.0 | 98.4 |
| `nbody` | 0.2627 | 0.2853 | 0.2887 | 0.2934 | 0.97 | 33.6 | 33.4 | 98.4 |
| `collatz` | 0.4261 | 0.4267 | 0.4284 | 0.4411 | 0.97 | 33.5 | 55.1 | 98.4 |
| `math` | 0.2203 | 0.2278 | 0.3717 | 0.3666 | 0.62 | 33.6 | 53.3 | 98.4 |
| `trees` | 3.349 | 0.3326 | 0.3519 | 0.3619 | 0.92 | 33.7 | 116.4 | 98.4 |
| `strings` | 0.09454 | 0.1589 | 0.2285 | 0.2558 | 0.62 | 34.3 | 115.4 | 98.4 |
| `sort` | 0.1793 | 0.02889 | 0.02616 | 0.03383 | 0.85 | 34.6 | 116.8 | 98.5 |
| `hash` | 0.6126 | 0.09371 | 0.09466 | 0.1064 | 0.88 | 35.0 | 116.6 | 98.4 |

* **Loops of arithmetic are the same as Julia, minus compilation** (0.99-1.03 of its time) **and within about 10% of C** (`fib` is 26% behind C, as Julia is: it is the cost of recursion).
* **Against Julia, three programs differ**: `math` is 0.61 of Julia's time (its time is that of C's `libm`, so probably the compiled program calls the `libm` of the system where Julia runs its own functions; not checked), `strings` is 0.72, and `trees` is 5% **faster** (0.33 s against 0.35 s: runs of free cells are cut with a cursor, and a pointer finds its block by its address, with no search). `sort` and `hash` are within 11% of Julia.
* **What is faster than C or C++ is the library**: `sort!` of integers is a counting sort for a small range, `Dict` is a flat table where `unordered_map` has a node for each key, and the allocator and collector of `trees` are cheaper than `malloc` and `free` for this pattern.
* **JuliaC makes all eleven, and they are about as fast as `Julia` (within about 35%, the difference being the start of the runtime and `Core.println`)**, at 98 MB for the bundle against 33-117 kB for the others. `static` is faster than it by 1.6× on `strings` and `math`, 1.4× on `fib`, 1.1-1.3× on `matmul`, `sort` and `hash`, and within 5% of it on the rest (`sieve`, `mandel`, `nbody`, `collatz`); `trees` is the one where it is slower (0.39 s against 0.36 s).
* **`strings` is the slowest relative to C++** (1.7×, though faster than Julia); it has not been profiled.
* The files are 52–56 kB (a program that has a `println` has an extra 16 kB page of writable data on arm64 macOS: see `small`), and 115 kB for the programs that allocate, which have the collector in them.

## Multithreaded benchmarks (`multithreaded/`)

```
julia +1.14 --project=. bench/multithreaded/run.jl [kernels...] [threads...]    # default: all kernels, 1 2 4 8 10
```

`kernels` are names of kernels, or the groups `runtime` and `science` (below); with none, all of them run. For example `run.jl science 1 8` or `run.jl locked atomic 4`. The word `ffp_contract` makes the static executable with `ffp_contract = true` (see below): `run.jl ffp_contract lorenz md 1`. For each thread count it builds and runs three programs of the same kernels:

* **static**: an executable compiled by StaticRuntime with `nthreads = N` and the garbage collector (what a user of the package gets);
* **Julia**: the same source, run by `julia -tN`;
* **C**: the kernel written in C with OpenMP (`OMP_NUM_THREADS=N`), as the reference for what the hardware allows. It needs `clang`, and the `libomp` of `LLVMOpenMP_jll` (`using LLVMOpenMP_jll` installs it).

The output is one row for each (threads, kernel): the times in seconds, one column for each way of running the kernel (each is the mean of sixteen runs inside one process, after one that is not timed, so the start-up and the compilation are not counted). Each program also prints a checksum of its result, and a row ends in `!` if the three disagree.

These are comparisons of runtimes, not of algorithms: the kernels are written the same way in each language, but C and OpenMP schedule loops differently from Julia tasks, so a difference in the kernels that are about the runtime itself (the first group below) is expected, and says something about the runtime.

The kernels are in `multithreaded/kernels.jl` (Julia, which runs them as they are, and StaticRuntime compiles them) and `multithreaded/kernels.c` (C with OpenMP), in two groups.

### Group `runtime`: the parts threads are made of

| Kernel | What it does | What it stresses |
|---|---|---|
| `compute` | Sum of `sin(x)cos(x)` over 10⁸ numbers, one long task per thread | Compute-bound work, few long tasks |
| `allocating` | 20 000 iterations, each allocating a 32 KiB array and summing it, divided among one task per thread | Allocation from many threads, and the collector |
| `many_tasks` | 10⁵ tiny tasks, each started and waited for | Cost of starting, scheduling and finishing a task |
| `stream` | `a = b + 3c` over 4·10⁷ elements | Memory bandwidth |
| `matmul` | 640×640 matrix product, rows divided among threads | Compute and cache |
| `pfib` | `fib(38)` that starts a task for each call above a size | Divide and conquer: tasks that wait for others |
| `atomic` | One counter that all tasks add to atomically (sequentially consistent) | Contention on an atomic |
| `locked` | The same counter, under a lock | Contention on a lock |

### Group `science`: simulations and models

Kernels shaped like real simulation codes: mostly a loop over time steps, and a parallel loop (`@threads` or `parallel for`) inside each step, so every step has a fork and a join (`monte_carlo` is the exception, with one long task for each thread). None allocates in its hot loop.

| Kernel | What it does |
|---|---|
| `nbody` | Gravitational pull of 3000 bodies on each other, 10 steps (compute-bound, all-pairs) |
| `heat` | Diffusion on a 1500² grid, 100 steps of a 4-neighbour stencil (memory-bound) |
| `ising` | Metropolis sweeps of a 512² Ising model, 30 sweeps (checkerboard update, random numbers) |
| `cg` | Conjugate gradient on a 600² Poisson problem, 200 iterations (sparse matrix-vector product and dot products, many joins) |
| `mandelbrot` | 1000×800 image, up to 500 iterations, one task per row (the rows are uneven work, so the scheduler has to balance them) |
| `lorenz` | An ensemble of 8000 Lorenz systems, each integrated for 1000 steps with fourth-order Runge-Kutta (independent ODEs) |
| `md` | Molecular dynamics: 28³ = 21 952 Lennard-Jones particles in a periodic box, cell lists, 20 steps (forces in parallel, moves in one thread) |
| `psort` | Parallel merge sort of 4·10⁶ numbers (recursive tasks) |
| `monte_carlo` | Estimate of π from 8·10⁷ random points, one task and one random stream for each thread (random numbers in a hot loop) |

### Reference results

Apple M1 Max (10 cores, arm64, macOS), Julia 1.14. Seconds; a smaller time is faster. The columns go in the order C, static, static+opt, Julia, JuliaC, and the fastest time in each row is in bold. `static+opt` is the static executable made with `optimize = true` (see below), and `static` without; every time is the mean of sixteen runs inside one process, after one that is not timed (`run.jl optimize 1 2 4 6 8`). `JuliaC` is the same kernel made into an executable by [JuliaC](https://github.com/JuliaLang/JuliaC.jl) (`--trim=safe`, the same Julia) and run with `JULIA_NUM_THREADS`: it needs `f::F where {F}` on the functions that only pass a function on (`mean_of`, `measure`) and prints with `Core.print`, as it cannot resolve `println` to `stdout`; it makes all of the kernels. Timings vary some from run to run (`locked` and `atomic` at high thread counts most), so read these as the shape of the comparison.

| Threads | Kernel | C (s) | static (s) | static+opt (s) | Julia (s) | JuliaC (s) |
|---:|---|---:|---:|---:|---:|---:|
| 1 | `compute` | **0.4945** | 0.8058 | 0.7967 | 1.032 | 1.01 |
| 1 | `allocating` | 0.1012 | 0.03811 | **0.03765** | 0.06293 | 0.08147 |
| 1 | `many_tasks` | **0.002296** | 0.01734 | 0.01686 | 0.02398 | 0.03597 |
| 1 | `stream` | 0.01215 | 0.01195 | **0.01191** | 0.01197 | 0.01193 |
| 1 | `matmul` | 0.2919 | 0.2287 | 0.2327 | **0.2276** | **0.2276** |
| 1 | `pfib` | 0.1175 | 0.1533 | **0.11** | 0.1623 | 0.2107 |
| 1 | `atomic` | 0.05503 | **0.05492** | 0.05493 | 0.05504 | 0.05499 |
| 1 | `locked` | 0.02686 | 0.01736 | **0.01734** | 0.02749 | 0.02816 |
| 1 | `nbody` | 0.1063 | 0.1092 | **0.1043** | 0.1093 | 0.108 |
| 1 | `heat` | **0.07535** | 0.07623 | 0.07576 | 0.07868 | 0.07615 |
| 1 | `ising` | **0.03864** | 0.04175 | 0.04187 | 0.04155 | 0.04155 |
| 1 | `cg` | 0.4402 | 0.4389 | **0.4345** | 0.4522 | 0.4482 |
| 1 | `mandelbrot` | 0.3227 | 0.3376 | **0.3146** | 0.3361 | 0.3362 |
| 1 | `lorenz` | **0.1275** | 0.1655 | **0.1275** | 0.1655 | 0.1654 |
| 1 | `md` | **0.3729** | 0.434 | 0.4157 | 0.4567 | 0.4586 |
| 1 | `psort` | **0.3** | 0.3142 | 0.3175 | 0.3156 | 0.3158 |
| 1 | `monte_carlo` | **0.1862** | 0.1984 | 0.1964 | 0.1926 | 0.1925 |
| 2 | `compute` | **0.2513** | 0.4125 | 0.4107 | 0.5304 | 0.5186 |
| 2 | `allocating` | 0.05211 | **0.02348** | 0.02653 | 0.04281 | 0.05018 |
| 2 | `many_tasks` | **0.02062** | 0.04045 | 0.04351 | 0.04915 | 0.05279 |
| 2 | `stream` | 0.00658 | **0.006439** | 0.007085 | 0.008593 | 0.006453 |
| 2 | `matmul` | 0.1471 | **0.1147** | 0.1166 | 0.1151 | 0.1166 |
| 2 | `pfib` | 0.06029 | 0.07826 | **0.05556** | 0.07675 | 0.102 |
| 2 | `atomic` | 0.1393 | 0.1411 | 0.1393 | **0.1385** | 0.1407 |
| 2 | `locked` | 0.2113 | 0.1701 | 0.2076 | **0.06128** | 0.07083 |
| 2 | `nbody` | 0.0546 | 0.0565 | **0.05385** | 0.05596 | 0.05602 |
| 2 | `heat` | 0.06106 | 0.04193 | **0.04188** | 0.05206 | 0.04547 |
| 2 | `ising` | **0.02124** | 0.02152 | 0.02395 | 0.02285 | 0.02295 |
| 2 | `cg` | 0.2575 | 0.2858 | **0.2431** | 0.281 | 0.2651 |
| 2 | `mandelbrot` | 0.1664 | 0.1684 | **0.1583** | 0.1681 | 0.1728 |
| 2 | `lorenz` | 0.06559 | 0.08279 | **0.06423** | 0.08309 | 0.08511 |
| 2 | `md` | **0.1935** | 0.2267 | 0.2139 | 0.2369 | 0.239 |
| 2 | `psort` | **0.1694** | 0.1764 | 0.173 | 0.1769 | 0.1764 |
| 2 | `monte_carlo` | **0.09568** | 0.1031 | 0.1017 | 0.09905 | 0.09916 |
| 4 | `compute` | **0.1286** | 0.2149 | 0.2154 | 0.2701 | 0.2652 |
| 4 | `allocating` | 0.02682 | 0.01644 | **0.01595** | 0.01661 | 0.02879 |
| 4 | `many_tasks` | 0.06207 | **0.05141** | 0.05202 | 0.05467 | 0.06537 |
| 4 | `stream` | 0.006658 | **0.006397** | 0.006615 | 0.006474 | 0.006595 |
| 4 | `matmul` | 0.07519 | 0.05824 | 0.05911 | **0.05819** | 0.05982 |
| 4 | `pfib` | 0.03094 | 0.03986 | **0.0283** | 0.03955 | 0.05245 |
| 4 | `atomic` | 0.2804 | 0.2587 | 0.2634 | **0.2561** | 0.2688 |
| 4 | `locked` | 0.5986 | 0.1445 | 0.1239 | **0.05471** | 0.05801 |
| 4 | `nbody` | 0.02882 | 0.0296 | **0.02816** | 0.0292 | 0.02907 |
| 4 | `heat` | 0.0536 | 0.05949 | 0.05115 | 0.04289 | **0.03735** |
| 4 | `ising` | 0.01295 | **0.01282** | 0.01393 | 0.01413 | 0.01347 |
| 4 | `cg` | 0.2212 | 0.2055 | **0.1947** | 0.2148 | 0.2192 |
| 4 | `mandelbrot` | 0.08441 | 0.08849 | **0.08236** | 0.08644 | 0.08804 |
| 4 | `lorenz` | **0.03374** | 0.04387 | 0.03389 | 0.04303 | 0.04375 |
| 4 | `md` | **0.1032** | 0.1195 | 0.1123 | 0.1259 | 0.127 |
| 4 | `psort` | 0.1177 | 0.1113 | 0.109 | 0.1085 | **0.1081** |
| 4 | `monte_carlo` | **0.0492** | 0.05239 | 0.05178 | 0.0507 | 0.05094 |
| 6 | `compute` | **0.08621** | 0.1432 | 0.1482 | 0.1809 | 0.1774 |
| 6 | `allocating` | 0.01795 | 0.01411 | 0.01433 | **0.01322** | 0.02052 |
| 6 | `many_tasks` | 0.08863 | 0.08797 | 0.08065 | **0.06014** | 0.07224 |
| 6 | `stream` | 0.00663 | **0.006423** | 0.006437 | 0.006509 | 0.006437 |
| 6 | `matmul` | 0.05186 | 0.04017 | 0.04069 | **0.04005** | 0.0402 |
| 6 | `pfib` | 0.02118 | 0.02689 | **0.01909** | 0.02667 | 0.03525 |
| 6 | `atomic` | 0.3741 | 0.3415 | 0.3432 | 0.3399 | **0.3359** |
| 6 | `locked` | 1.152 | 0.311 | 0.2711 | **0.0569** | 0.05804 |
| 6 | `nbody` | 0.01956 | 0.02008 | **0.01902** | 0.01972 | 0.01976 |
| 6 | `heat` | 0.03479 | 0.03626 | 0.03634 | 0.03479 | **0.03126** |
| 6 | `ising` | 0.01151 | 0.009786 | 0.01038 | 0.01034 | **0.009285** |
| 6 | `cg` | 0.1929 | 0.1725 | 0.1682 | 0.1718 | **0.1661** |
| 6 | `mandelbrot` | 0.05705 | 0.05908 | **0.05599** | 0.05942 | 0.05913 |
| 6 | `lorenz` | 0.02271 | 0.02932 | **0.02267** | 0.02933 | 0.0294 |
| 6 | `md` | **0.07223** | 0.08408 | 0.07881 | 0.08831 | 0.08939 |
| 6 | `psort` | 0.1002 | 0.0962 | **0.09019** | 0.09111 | 0.09067 |
| 6 | `monte_carlo` | **0.03302** | 0.03512 | 0.03478 | 0.03407 | 0.03407 |
| 8 | `compute` | **0.06553** | 0.1143 | 0.1145 | 0.1372 | 0.1348 |
| 8 | `allocating` | 0.01381 | 0.01416 | 0.0142 | 0.01178 | **0.01073** |
| 8 | `many_tasks` | 0.1002 | 0.08797 | 0.08669 | **0.06271** | 0.07706 |
| 8 | `stream` | 0.006564 | **0.006409** | 0.006413 | 0.006483 | 0.006452 |
| 8 | `matmul` | 0.03908 | **0.03018** | 0.03065 | 0.03021 | 0.03033 |
| 8 | `pfib` | 0.01625 | 0.02032 | **0.01443** | 0.02018 | 0.02684 |
| 8 | `atomic` | **0.3544** | 0.3829 | 0.3843 | 0.3779 | 0.3758 |
| 8 | `locked` | 1.106 | 0.3864 | 0.5706 | **0.04285** | 0.05538 |
| 8 | `nbody` | 0.01543 | 0.01549 | **0.0148** | 0.01584 | 0.01587 |
| 8 | `heat` | **0.02608** | 0.02693 | 0.02674 | 0.03174 | 0.02973 |
| 8 | `ising` | 0.0122 | **0.008699** | 0.009455 | 0.01284 | 0.01281 |
| 8 | `cg` | 0.1819 | 0.1588 | **0.1571** | 0.2126 | 0.1839 |
| 8 | `mandelbrot` | 0.04329 | 0.04474 | **0.04203** | 0.04503 | 0.04484 |
| 8 | `lorenz` | 0.01716 | 0.02208 | **0.01711** | 0.02299 | 0.02216 |
| 8 | `md` | **0.05688** | 0.06559 | 0.06193 | 0.06935 | 0.07493 |
| 8 | `psort` | 0.08927 | 0.07909 | **0.07469** | 0.0792 | 0.07796 |
| 8 | `monte_carlo` | **0.02499** | 0.02722 | 0.02629 | 0.02591 | 0.02589 |

![The time of all the threads (the time multiplied by the number of threads) of C, static, static+opt, Julia and JuliaC for each of the kernels of simulations, at 1, 2, 4, 6 and 8 threads](multithreaded/times.svg)

The figure is of the kernels of the group `science` (the ones that are shaped like real simulation codes, which scale alike). The y axis is the time multiplied by the number of threads, which is the seconds of work of all the threads: a kernel that scales perfectly (twice the threads, half the time) is a horizontal line, and one that scales less well goes up, by as much as the work that the threads add (waiting for each other, the memory that they share, starting and joining the tasks). The x axis is the number of threads. It has the five columns of the table: C (blue), static (a thin red line), static+opt (a bold dashed red line with hollow marks, over that of static), Julia (green) and JuliaC (purple). C, static and static+opt, which are compiled, have circles, and Julia and JuliaC, thinner lines, have diamonds. Each kernel has its own logarithmic y axis, so that the same ratio is the same distance in every panel and the distance between two lines is the ratio of their times. Julia is drawn under JuliaC, so where they are the same time only the larger green diamonds show around the purple ones. It is made from the table by `julia +1.14 --project=bench/multithreaded bench/multithreaded/plot_times.jl` (the environment of that folder has CairoMakie), so it is made again when the table is.

Single rows vary from run to run (`locked` at 8 threads has taken from 0.06 to 0.7 s in different runs, and `nbody` at 8 threads from 0.015 to 0.022 s), so rerun a kernel (`run.jl nbody 8`) before drawing a conclusion from one row.

* **Memory-bound and most compute-bound kernels are at parity with Julia** (`stream`, `matmul`, `pfib`, `monte_carlo`, `mandelbrot`, `psort`, `lorenz`, `md`, `ising`; `ising` and `cg` are up to 32% and 25% faster at some thread counts), and within about 30% of C. `compute` (a `sin`/`cos` loop) is about 1.2-1.3× faster than Julia (and 1.6-1.7× slower than C); the cause has not been investigated.
* **The costs of the runtime itself are where the executables are behind Julia**: `locked` from 2 threads up (2.8× at 2, 2.6× at 4, 5.5× at 6 and 9× at 8, erratic: many threads meeting at one lock), `many_tasks` at 6 and 8 threads (1.5× and 1.4×; faster than Julia at 1, 2 and 4), and `allocating` at 8 threads (1.2×; 0.6× at 1 and 2 threads, and at parity from 4). The time of `allocating` goes to the threads that wait while one of them collects, not to the heap lock. Small objects, which the heap gives to each thread a block at a time, scale as Julia's do (a kernel of binary trees, 1 to 8 threads: 0.088, 0.050, 0.028 and 0.018 s, against Julia's 0.098, 0.052, 0.029 and 0.018).
* **JuliaC's executables are as fast as Julia's own run in most kernels** (the threaded kernels are the same code), with two differences: `pfib` is about 1.3× slower, and `allocating` is 1.2-1.7× slower from 1 to 6 threads (and faster at 8).
* `atomic` is the same in all five. C's is `omp atomic seq_cst`, as `Threads.atomic_add!` is sequentially consistent (an `omp atomic` alone is relaxed, and 2-3.6× faster).
* `monte_carlo` is 3-5% behind C at every thread count, and 2% behind Julia. The loops are the same algorithm, and the loop of the executables is no longer than C's (28 instructions against 31), but the C here is made by the Apple clang 14 of the system, which orders the instructions of this loop better than the LLVM 23 of Julia does: the same C source made with the LLVM 23 clang is as slow as the executables. LLVM schedules for Apple CPUs with one model that is far from the M1, so what order it picks is hard to predict.
* `many_tasks` at 1 thread is 7.5× slower than C, whose OpenMP runtime runs a task at once in the thread that makes it when there is only one thread, so it does not measure a scheduler there.

#### `optimize`, `ffp_contract` and `reassoc`

`optimize = true` (a keyword of `compile_executable`) runs the optimizer of LLVM on the whole program after the link, and turns on `ffp_contract` where the target has an `fma` (i.e., most targets except for WebAssembly). The table of the reference results above has the static executable made without it (`static`) and with it (`static+opt`) (`run.jl optimize ...`), with the columns of C, Julia and JuliaC of the same run.

**`lorenz` and `md` are slower than C by 1.2-1.3× by default, because clang fuses multiplications and additions (`fma`) and Julia does not**: C compiled with `-ffp-contract=off` is as slow as Julia and the executables. `ffp_contract = true` (which `optimize = true` implies; it applies to your code, and not to `Base` or the standard libraries, whose functions are exact only if each operation is rounded) closes most of the gap. The results differ from Julia's in the last digits, which is why it is not the default. `run.jl ffp_contract ...` makes the executable with it and without the optimizer, to see the effect of the fusing alone (`md` is 0.398 s that way at 1 thread, against 0.415 s with `optimize`).


* **`lorenz` is at parity with C with `optimize`** (0.127 s against 0.127 s at 1 thread, and 0.0172 against 0.0170 at 8), and `md` is 4-8% faster (still 1.1× behind C). `nbody` and `mandelbrot` are 4-6% faster, and `cg` 5% faster at 4 and 8 threads.
* **`pfib` is 30% faster** (0.153 s to 0.108 s at 1 thread, and 0.0202 to 0.0141 at 8), which is C's time and faster than Julia's (0.161 s): the optimizer inlines the recursion that the first stage leaves as calls.
* **`ising` and `matmul` are as fast as without `optimize`** (within the variation from run to run: `ising` at 8 threads is 0.0116 s and 0.0124 s). Two things made them slower, and are handled: the SLP vectorizer of the second pass of LLVM turned the four neighbours that `ising` adds into a gather and a reduction (25% slower than the loads and additions, the branch after it cannot be predicted), and the fusing of `s += A[i,k] * B[k,j]` made `matmul` 31% slower, as the `fma` of the chain of the sum takes 4 cycles and the addition 3 (C is as slow, 0.294 s). The pass runs without the SLP vectorizer, and a sum that goes round a loop is not fused where its product has no part of the sum in it (`x += h * x` is, as that makes its chain shorter).
* The other kernels are the same within the variation from run to run. No checksum differs between the two executables, and none fails to compile.

`reassoc = true` lets the operations of your code be reordered (the `reassoc`, `nsz` and `arcp` of LLVM; not `nnan` and `ninf`), which is what `@fastmath` does for the code that has it. With `optimize = true` at 1 thread (`run.jl optimize reassoc ...`) the only kernel that it changes is `md`: 0.401 s to 0.379 s (5%; C 0.370 s). `matmul` stays at 0.231 s, and `lorenz`, `nbody`, `heat` and `cg` are as they were. It is off by default, as the sum of a loop is in another order and the last digits are not Julia's.

### Adding a kernel

Write it as a plain function in `kernels.jl` (it must work both under Julia and when compiled), add a method `run_kernel(::Val{:name}, nt) = measure("name", () -> ..., reps)` and list the name in `RUNTIME_KERNELS` or `SCIENCE_KERNELS`; add the C version to `kernels.c` with the same name (a `BEST(...)` line guarded by `want`). Use a deterministic checksum as the result so the three can be compared, or give it a tolerance in `TOLERANCE` in `run.jl` if it cannot be.
