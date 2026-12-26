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
| 1 | `compute` | **0.4927** | 0.5012 | 0.4995 | 1.027 | 1.003 |
| 1 | `allocating` | 0.1012 | 0.03787 | **0.03766** | 0.06564 | 0.08377 |
| 1 | `many_tasks` | **0.002318** | 0.01816 | 0.01733 | 0.02338 | 0.0372 |
| 1 | `stream` | 0.01209 | 0.01206 | 0.01194 | 0.01188 | **0.01187** |
| 1 | `matmul` | 0.2915 | 0.2261 | 0.2291 | **0.2255** | 0.2259 |
| 1 | `pfib` | 0.1174 | 0.1535 | **0.1101** | 0.1614 | 0.2107 |
| 1 | `atomic` | **0.05488** | 0.0549 | 0.05489 | 0.05489 | 0.05491 |
| 1 | `locked` | 0.02683 | 0.01732 | **0.01729** | 0.02764 | 0.02812 |
| 1 | `nbody` | 0.1056 | 0.109 | **0.1036** | 0.108 | 0.108 |
| 1 | `heat` | 0.08689 | 0.08061 | 0.08072 | 0.07947 | **0.0772** |
| 1 | `ising` | **0.03852** | 0.04194 | 0.04387 | 0.04156 | 0.04147 |
| 1 | `cg` | 0.437 | 0.4399 | **0.4364** | 0.4531 | 0.448 |
| 1 | `mandelbrot` | 0.3226 | 0.336 | **0.3154** | 0.3364 | 0.3359 |
| 1 | `lorenz` | **0.1273** | 0.1654 | 0.1277 | 0.1652 | 0.165 |
| 1 | `md` | **0.3681** | 0.4358 | 0.3944 | 0.4522 | 0.4423 |
| 1 | `psort` | **0.2997** | 0.3136 | 0.3173 | 0.3153 | 0.315 |
| 1 | `monte_carlo` | 0.1858 | 0.1985 | **0.1555** | 0.194 | 0.1924 |
| 2 | `compute` | **0.2509** | 0.2569 | 0.2567 | 0.5277 | 0.5175 |
| 2 | `allocating` | 0.05218 | 0.02331 | **0.02281** | 0.04231 | 0.04744 |
| 2 | `many_tasks` | **0.02134** | 0.04089 | 0.04158 | 0.05129 | 0.03616 |
| 2 | `stream` | 0.006599 | **0.006391** | 0.006405 | 0.006443 | 0.006457 |
| 2 | `matmul` | 0.1464 | **0.1135** | 0.1154 | 0.1145 | 0.1167 |
| 2 | `pfib` | 0.06026 | 0.07818 | **0.0559** | 0.07665 | 0.1019 |
| 2 | `atomic` | 0.1391 | **0.1292** | 0.1341 | 0.1311 | 0.1339 |
| 2 | `locked` | 0.1998 | 0.1596 | 0.1692 | 0.07719 | **0.06216** |
| 2 | `nbody` | 0.05455 | 0.05635 | **0.0534** | 0.05596 | 0.05592 |
| 2 | `heat` | 0.05822 | 0.042 | **0.04173** | 0.05034 | 0.04552 |
| 2 | `ising` | 0.02276 | **0.02176** | 0.02314 | 0.0235 | 0.02295 |
| 2 | `cg` | **0.2439** | 0.2623 | 0.259 | 0.2709 | 0.2663 |
| 2 | `mandelbrot` | 0.1661 | 0.168 | **0.1579** | 0.1678 | 0.1727 |
| 2 | `lorenz` | 0.0656 | 0.08268 | **0.0639** | 0.08298 | 0.08507 |
| 2 | `md` | **0.1917** | 0.2294 | 0.2088 | 0.2366 | 0.2314 |
| 2 | `psort` | **0.1695** | 0.1779 | 0.1733 | 0.178 | 0.1754 |
| 2 | `monte_carlo` | 0.09561 | 0.102 | **0.07858** | 0.09894 | 0.09905 |
| 4 | `compute` | **0.129** | 0.1319 | 0.1321 | 0.2709 | 0.2658 |
| 4 | `allocating` | 0.02686 | **0.0155** | 0.01571 | 0.01614 | 0.02992 |
| 4 | `many_tasks` | 0.0476 | **0.04477** | 0.04661 | 0.05877 | 0.0611 |
| 4 | `stream` | 0.006646 | **0.006378** | 0.006569 | 0.006435 | 0.006607 |
| 4 | `matmul` | 0.07502 | **0.05816** | 0.05906 | 0.05835 | 0.05997 |
| 4 | `pfib` | 0.03108 | 0.03975 | **0.02834** | 0.0394 | 0.05242 |
| 4 | `atomic` | 0.1995 | 0.1982 | 0.198 | **0.1958** | 0.1986 |
| 4 | `locked` | 0.2977 | 0.1456 | 0.1299 | **0.05365** | 0.05482 |
| 4 | `nbody` | 0.02848 | 0.02949 | **0.02788** | 0.02902 | 0.02905 |
| 4 | `heat` | 0.05708 | 0.04954 | 0.04665 | 0.04058 | **0.03725** |
| 4 | `ising` | **0.01284** | 0.01304 | 0.01375 | 0.01357 | 0.01294 |
| 4 | `cg` | 0.2151 | **0.1799** | 0.1947 | 0.2213 | 0.2191 |
| 4 | `mandelbrot` | 0.08558 | 0.08768 | **0.08228** | 0.08663 | 0.08856 |
| 4 | `lorenz` | **0.03379** | 0.04385 | 0.03388 | 0.04283 | 0.04382 |
| 4 | `md` | **0.1015** | 0.1198 | 0.1107 | 0.126 | 0.123 |
| 4 | `psort` | 0.1212 | 0.1123 | 0.1094 | **0.1089** | 0.1095 |
| 4 | `monte_carlo` | 0.04923 | 0.05264 | **0.04047** | 0.05087 | 0.05104 |
| 6 | `compute` | **0.0861** | 0.08807 | 0.08816 | 0.1804 | 0.1774 |
| 6 | `allocating` | 0.01797 | 0.01415 | 0.01429 | **0.0141** | 0.02084 |
| 6 | `many_tasks` | 0.09411 | 0.08356 | 0.08779 | **0.06042** | 0.07022 |
| 6 | `stream` | 0.006951 | 0.006556 | 0.006502 | 0.006451 | **0.006435** |
| 6 | `matmul` | 0.05171 | 0.04018 | 0.0407 | **0.04016** | **0.04016** |
| 6 | `pfib` | 0.02107 | 0.0267 | **0.01909** | 0.02654 | 0.03506 |
| 6 | `atomic` | 0.3684 | 0.3291 | 0.3271 | 0.323 | **0.3178** |
| 6 | `locked` | 0.8062 | 0.3002 | 0.1905 | **0.05563** | 0.05794 |
| 6 | `nbody` | 0.01942 | 0.02014 | **0.01887** | 0.0196 | 0.01961 |
| 6 | `heat` | 0.03471 | 0.03629 | 0.03621 | 0.03459 | **0.0335** |
| 6 | `ising` | 0.01131 | 0.009817 | 0.0102 | 0.01072 | **0.009162** |
| 6 | `cg` | 0.1963 | 0.1675 | **0.1631** | 0.1737 | 0.1652 |
| 6 | `mandelbrot` | 0.05654 | 0.05884 | **0.05519** | 0.05939 | 0.05896 |
| 6 | `lorenz` | 0.02261 | 0.02919 | **0.0226** | 0.02927 | 0.02925 |
| 6 | `md` | **0.07078** | 0.08387 | 0.07814 | 0.088 | 0.08574 |
| 6 | `psort` | 0.09677 | 0.09495 | **0.0902** | 0.09155 | 0.09083 |
| 6 | `monte_carlo` | 0.0329 | 0.03509 | **0.027** | 0.03409 | 0.03401 |
| 8 | `compute` | **0.06501** | 0.06659 | 0.06641 | 0.1364 | 0.1336 |
| 8 | `allocating` | 0.01387 | 0.01413 | 0.01374 | 0.01227 | **0.01115** |
| 8 | `many_tasks` | 0.09064 | 0.0779 | 0.08644 | **0.0654** | 0.07532 |
| 8 | `stream` | 0.006521 | **0.006417** | 0.006419 | 0.00655 | 0.006455 |
| 8 | `matmul` | 0.03896 | **0.03009** | 0.03055 | 0.03078 | 0.03021 |
| 8 | `pfib` | 0.01606 | 0.02033 | **0.0144** | 0.02013 | 0.02661 |
| 8 | `atomic` | **0.3405** | 0.3489 | 0.3616 | 0.362 | 0.3601 |
| 8 | `locked` | 0.8112 | 0.4373 | 0.3849 | **0.04898** | 0.05537 |
| 8 | `nbody` | 0.0163 | 0.01524 | **0.01445** | 0.01608 | 0.01573 |
| 8 | `heat` | **0.02597** | 0.02695 | 0.0268 | 0.03228 | 0.02986 |
| 8 | `ising` | 0.01291 | **0.008725** | 0.009252 | 0.0132 | 0.0128 |
| 8 | `cg` | 0.1829 | 0.1604 | **0.1573** | 0.2078 | 0.1856 |
| 8 | `mandelbrot` | 0.04312 | 0.04462 | **0.0419** | 0.04494 | 0.04468 |
| 8 | `lorenz` | 0.01703 | 0.02198 | **0.017** | 0.02235 | 0.02204 |
| 8 | `md` | **0.05573** | 0.06471 | 0.05957 | 0.06968 | 0.06744 |
| 8 | `psort` | 0.09143 | 0.07885 | **0.07302** | 0.07725 | 0.07697 |
| 8 | `monte_carlo` | 0.02483 | 0.0264 | **0.02037** | 0.02568 | 0.02563 |

![The time of all the threads (the time multiplied by the number of threads) of C, static, static+opt, Julia and JuliaC for each of the kernels of simulations, at 1, 2, 4, 6 and 8 threads](multithreaded/times.png)

The figure is of the kernels of the group `science` (the ones that are shaped like real simulation codes, which scale alike). The y axis is the time multiplied by the number of threads, which is the seconds of work of all the threads: a kernel that scales perfectly (twice the threads, half the time) is a horizontal line, and one that scales less well goes up, by as much as the work that the threads add (waiting for each other, the memory that they share, starting and joining the tasks). The x axis is the number of threads. It has the five columns of the table: C (blue), static (a thin red line), static+opt (a bold dashed red line with hollow marks, over that of static), Julia (green) and JuliaC (purple). C, static and static+opt, which are compiled, have circles, and Julia and JuliaC, thinner lines, have diamonds. Each kernel has its own logarithmic y axis, so that the same ratio is the same distance in every panel and the distance between two lines is the ratio of their times. Julia is drawn under JuliaC, so where they are the same time only the larger green diamonds show around the purple ones. It is made from the table by `julia +1.14 --project=bench/multithreaded bench/multithreaded/plot_times.jl` (the environment of that folder has CairoMakie), so it is made again when the table is.

Single rows vary from run to run (`locked` at 8 threads has taken from 0.06 to 0.7 s in different runs, and `nbody` at 8 threads from 0.015 to 0.022 s), so rerun a kernel (`run.jl nbody 8`) before drawing a conclusion from one row.

* **Memory-bound and most compute-bound kernels are at parity with Julia** (`stream`, `matmul`, `pfib`, `monte_carlo`, `mandelbrot`, `psort`, `lorenz`, `md`, `ising`; `ising` and `cg` are up to 32% and 25% faster at some thread counts), and within about 30% of C. `compute` (a `sin`/`cos` loop) is about 2× faster than Julia and at parity with C: clang makes `sin(x) * cos(x)` one call of the `sincos` of the C library (the same C with the two calls kept apart is 1.3× slower), and the `sin` and `cos` of Julia are a further 1.26× slower than that of the C library. `fuse_sincos` (on by default) makes the pair one call of `sincos` as well, and the executable is at parity with C (0.50 s, 0.13 s and 0.067 s at 1, 4 and 8 threads, for C's 0.49, 0.13 and 0.066).
* **The costs of the runtime itself are where the executables are behind Julia**: `locked` from 2 threads up (2.8× at 2, 2.6× at 4, 5.5× at 6 and 9× at 8, erratic: many threads meeting at one lock), `many_tasks` at 6 and 8 threads (1.5× and 1.4×; faster than Julia at 1, 2 and 4), and `allocating` at 8 threads (1.2×; 0.6× at 1 and 2 threads, and at parity from 4). The time of `allocating` goes to the threads that wait while one of them collects, not to the heap lock. Small objects, which the heap gives to each thread a block at a time, scale as Julia's do (a kernel of binary trees, 1 to 8 threads: 0.088, 0.050, 0.028 and 0.018 s, against Julia's 0.098, 0.052, 0.029 and 0.018).
* **JuliaC's executables are as fast as Julia's own run in most kernels** (the threaded kernels are the same code), with two differences: `pfib` is about 1.3× slower, and `allocating` is 1.2-1.7× slower from 1 to 6 threads (and faster at 8).
* `atomic` is the same in all five. C's is `omp atomic seq_cst`, as `Threads.atomic_add!` is sequentially consistent (an `omp atomic` alone is relaxed, and 2-3.6× faster).
* `monte_carlo` is 20-25% faster than C and Julia with `optimize` (0.156 s at 1 thread and 0.0204 s at 8, for C's 0.186 s and 0.0248 s), and 2-6% slower than Julia without it. `optimize` turns on `wide_rng`: eight lanes of the generator, stepped by two vector steps that go on together (the numbers are not Julia's, but are the same for the same seed). Without it the loops are the same algorithm and the loop of the executables is no longer than C's (28 instructions against 31), but the C here is made by the Apple clang 14 of the system, which orders the instructions of this loop better than the LLVM 23 of Julia does: the same C source made with the LLVM 23 clang is as slow as those executables.
* `ising` is the one kernel that `wide_rng` makes slower, by 5% at 1 thread (0.0439 s for 0.0419 s): a number is drawn only at the sites where the branch `de <= 0 || rand() < p` is not decided by the energy, which no predictor can guess, and that branch is what the kernel waits for, not the numbers (more lanes, or a refill that is a call, are not faster). It is faster than Julia from 6 threads up.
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
