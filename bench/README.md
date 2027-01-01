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

## How the benchmarks work

The two performance benchmarks, `singlethreaded/run.jl` and `multithreaded/run.jl`, are run from the root of the repository (`julia +1.14 --project=. bench/<folder>/run.jl [words...]`). Each one builds the same programs several ways, runs them, and prints one row for each program (and, for the multithreaded one, each thread count), with one column for each way:

* **static**: an executable made by StaticRuntime (`compile_executable`) with its default options, which is what a user of the package gets (`optimize = :auto`, which is `:O2`: the optimizer of LLVM on the whole program, with the numbers that Julia gives);
* **static+opt**: the same made with `optimize = true`, which is `:O2` and also turns on several other options (that change the last digits) (see [`optimize` and related keywords](#Effects-of-optimize-and-related-keywords)). It is an added column, made when the `optimize` keyword is given;
* **Julia**: the same source run by `julia` itself;
* **JuliaC**: the same source made into an executable by [JuliaC](https://github.com/JuliaLang/JuliaC.jl) (`--trim=safe`, the same Julia), which bundles the Julia runtime: the table has the size of its executable (about 1.7 MB) and of the bundle (about 42 MB on macOS with Julia 1.14.0-rc1: the executable and the libraries of Julia that it needs, which trimming does not make smaller), where the static ones are tens of kB;
* **C** and **C+opt**: the same program in C, C++ or C with OpenMP, made with the `clang` of the system with `-O2` (`C`, the pipeline of the default `optimize`) and with `-O2 -march=native -ffast-math` (`C+opt`, which, like `optimize = true`, may change the last digits of an answer). The multithreaded ones need the `libomp` of `LLVMOpenMP_jll` (`using LLVMOpenMP_jll` installs it).

Optional keywords to `run.jl` may include `small`, `optimize`, `ffp_contract`, and `reassoc`; these invoke the eponymous options of `compile_executable` (`optimize` adds the `static+opt` column).

Both tools print their columns in the order of the tables, and the tables are not copied by hand: `run.jl optimize update [programs or kernels...]` writes the rows that it measured into the table of the page (`README.md` for the single-threaded programs, `multithreaded/RESULTS.md` for the kernels, which also takes thread counts, `1 2 4 6 8` by default with `update`), by the names of the columns (`tables.jl`), and refuses to write the columns of a build that is not the one that the table says. `multithreaded/plot_times.jl` then makes the figures from `RESULTS.md`, and stops if its columns are not those that the tools write.
For example, `run.jl ffp_contract lorenz md 1` runs `lorenz` and `md` with 1 thread, as compiled with `ffp_contract=true`.
Every program prints a checksum of its result, and a row ends in `!` if the ways disagree (`~` for `C+opt`, which is allowed to differ in its last digits), so that a program that is fast because it does less work is noticed.

All timings exclude compilation and warmup, and give the mean of thirty-two runs (not counting an initial run that is excluded as warmup).

The reference results are in the tables below (single-threaded) and on their own page, [multithreaded/RESULTS.md](multithreaded/RESULTS.md); both are from an Apple M1 Max with Julia 1.14.

## Single-threaded benchmarks (`singlethreaded/`)

```
julia +1.14 --project=. bench/singlethreaded/run.jl [small] [optimize] [ffp_contract] [programs...]    # default: all programs
```

The C and C++ are in `programs.c`, `programs.cpp` and `trees.cpp`, and the Julia in `programs.jl`; all the ways run with the same argument. Besides the times (and the ratios `static/C` and `static/Julia`) the table has the sizes of the files. The word `small` makes the static program as small as it can be, and without it the programs are made as a user gets them (the default file is larger than the `small` one that the documentation quotes: `small` is 34 kB for a loop that does not allocate, and 85 kB for one that does). See [How the benchmarks work](#how-the-benchmarks-work) for the columns and the other words.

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

Apple M1 Max, Julia 1.14.0-rc1, default options except where `+opt` indicates otherwise, seconds; a smaller time is faster, and the fastest in each row is in bold. The sizes of the files are in kB, and those of the JuliaC bundle (the executable and the libraries of Julia that it needs; `--trim=safe`) in MB. 

| Program | $\color{#257de0}{\text{C/C++ (s)}}$ | $\color{#257de0}{\text{C+opt (s)}}$ | $\color{#A2142F}{\text{static (s)}}$ | $\color{#A2142F}{\text{static+opt (s)}}$ | $\color{#4aa832}{\text{Julia (s)}}$ | $\color{#4aa832}{\text{JuliaC (s)}}$ | $\color{#257de0}{\text{C kB}}$ | $\color{#A2142F}{\text{static kB}}$ | $\color{#4aa832}{\text{JuliaC kB}}$ | $\color{#4aa832}{\text{JuliaC bundle MB}}$ |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `fib` | $\color{#257de0}{0.1195}$ | $\color{#257de0}{0.118}$ | $\color{#A2142F}{0.1071}$ | $\color{#A2142F}{\mathbf{0.1064}}$ | $\color{#4aa832}{0.1482}$ | $\color{#4aa832}{0.2038}$ | $\color{#257de0}{33.5}$ | $\color{#A2142F}{54.5}$ | $\color{#4aa832}{1755.9}$ | $\color{#4aa832}{41.8}$ |
| `sieve` | $\color{#257de0}{\mathbf{0.114}}$ | $\color{#257de0}{0.1143}$ | $\color{#A2142F}{0.1151}$ | $\color{#A2142F}{0.1212}$ | $\color{#4aa832}{0.1185}$ | $\color{#4aa832}{0.1144}$ | $\color{#257de0}{33.6}$ | $\color{#A2142F}{55.7}$ | $\color{#4aa832}{1759.2}$ | $\color{#4aa832}{41.8}$ |
| `matmul` | $\color{#257de0}{0.02097}$ | $\color{#257de0}{0.02048}$ | $\color{#A2142F}{0.02126}$ | $\color{#A2142F}{0.02101}$ | $\color{#4aa832}{\mathbf{0.02017}}$ | $\color{#4aa832}{0.02684}$ | $\color{#257de0}{33.6}$ | $\color{#A2142F}{51.6}$ | $\color{#4aa832}{1756.1}$ | $\color{#4aa832}{41.8}$ |
| `mandel` | $\color{#257de0}{\mathbf{0.12}}$ | $\color{#257de0}{0.1435}$ | $\color{#A2142F}{0.1297}$ | $\color{#A2142F}{0.1269}$ | $\color{#4aa832}{0.1282}$ | $\color{#4aa832}{0.1348}$ | $\color{#257de0}{33.5}$ | $\color{#A2142F}{54.5}$ | $\color{#4aa832}{1755.5}$ | $\color{#4aa832}{41.8}$ |
| `nbody` | $\color{#257de0}{0.2599}$ | $\color{#257de0}{0.2369}$ | $\color{#A2142F}{\mathbf{0.1308}}$ | $\color{#A2142F}{0.1309}$ | $\color{#4aa832}{0.2894}$ | $\color{#4aa832}{0.2976}$ | $\color{#257de0}{33.6}$ | $\color{#A2142F}{33.4}$ | $\color{#4aa832}{1757.9}$ | $\color{#4aa832}{41.8}$ |
| `collatz` | $\color{#257de0}{0.4278}$ | $\color{#257de0}{0.4277}$ | $\color{#A2142F}{0.4302}$ | $\color{#A2142F}{0.4278}$ | $\color{#4aa832}{\mathbf{0.427}}$ | $\color{#4aa832}{0.4359}$ | $\color{#257de0}{33.5}$ | $\color{#A2142F}{54.5}$ | $\color{#4aa832}{1755.5}$ | $\color{#4aa832}{41.8}$ |
| `math` | $\color{#257de0}{\mathbf{0.2227}}$ | $\color{#257de0}{0.2239}$ | $\color{#A2142F}{0.2293}$ | $\color{#A2142F}{0.2653}$ | $\color{#4aa832}{0.3733}$ | $\color{#4aa832}{0.3707}$ | $\color{#257de0}{33.6}$ | $\color{#A2142F}{53.2}$ | $\color{#4aa832}{1793.1}$ | $\color{#4aa832}{41.9}$ |
| `trees` | $\color{#257de0}{3.352}$ | $\color{#257de0}{3.385}$ | $\color{#A2142F}{0.2706}$ | $\color{#A2142F}{\mathbf{0.2698}}$ | $\color{#4aa832}{0.3574}$ | $\color{#4aa832}{0.3609}$ | $\color{#257de0}{33.7}$ | $\color{#A2142F}{115.8}$ | $\color{#4aa832}{1755.6}$ | $\color{#4aa832}{41.8}$ |
| `strings` | $\color{#257de0}{0.09438}$ | $\color{#257de0}{0.09481}$ | $\color{#A2142F}{\mathbf{0.06742}}$ | $\color{#A2142F}{0.0683}$ | $\color{#4aa832}{0.2219}$ | $\color{#4aa832}{0.2543}$ | $\color{#257de0}{34.3}$ | $\color{#A2142F}{80.8}$ | $\color{#4aa832}{1754.2}$ | $\color{#4aa832}{41.8}$ |
| `sort` | $\color{#257de0}{0.1773}$ | $\color{#257de0}{0.1788}$ | $\color{#A2142F}{0.02885}$ | $\color{#A2142F}{0.02882}$ | $\color{#4aa832}{\mathbf{0.02678}}$ | $\color{#4aa832}{0.03723}$ | $\color{#257de0}{34.6}$ | $\color{#A2142F}{116.0}$ | $\color{#4aa832}{1834.5}$ | $\color{#4aa832}{41.9}$ |
| `hash` | $\color{#257de0}{0.6076}$ | $\color{#257de0}{0.5822}$ | $\color{#A2142F}{0.09704}$ | $\color{#A2142F}{\mathbf{0.0943}}$ | $\color{#4aa832}{0.09545}$ | $\color{#4aa832}{0.1056}$ | $\color{#257de0}{35.0}$ | $\color{#A2142F}{116.0}$ | $\color{#4aa832}{1756.5}$ | $\color{#4aa832}{41.8}$ |

* **Loops of arithmetic are the same as Julia, minus compilation** (0.97-1.05 of its time, and `fib` 0.72, where the optimizer inlines the recursion) **and within about 8% of C** (`fib` is 0.107 s, faster than C's 0.120 s).
* **`nbody` is more than twice as fast as Julia and C** (0.131 s against 0.289 s of Julia and 0.260 s of C with `-O2`, and faster than the 0.237 s of C with `-O2 -march=native -ffast-math`): the loops over the five bodies are unrolled completely (the cost limit for that is 300, as in `O3`, and not LLVM's 150 for `O2`), and the positions and velocities are then in registers and not read and written for each pair. The default is all of that: `optimize = true` adds nothing here (0.131 s), and changes the other programs by no more than 16% (`math` is the one that gets slower, 0.265 s from 0.229 s). `optimize = :O3` (all of the `O3` pipeline) gave no more than `:O2`. **C+opt (with `-ffast-math`) is hardly faster than static on any program** (`matmul` by 4% and `math` by 2%, the rest the same within 1% or slower: `mandel` takes 0.144 s against 0.130 s).
* **Against Julia, three programs differ**: `math` is 0.61 of Julia's time (its time is that of C's `libm`, so probably the compiled program calls the `libm` of the system where Julia runs its own functions; not checked), `strings` is 0.30 (a `string` of strings, characters and integers is made once, of its size, with no buffer), and `trees` is 24% **faster** (0.271 s against 0.357 s: runs of free cells are cut with a cursor, and a pointer finds its block by its address, with no search). `hash` is within 2% of Julia and `sort` 8% slower.
* **What is faster than C or C++ is the library**: `sort!` of integers is a counting sort for a small range, `Dict` is a flat table where `unordered_map` has a node for each key, and the allocator and collector of `trees` are cheaper than `malloc` and `free` for this pattern.
* **JuliaC makes all eleven, and they are about as fast as `Julia` (within about 40%, the difference being the start of the runtime and `Core.println`)**, at 1.7-1.8 MB for the executable and 42 MB for the bundle (see above), against 33-116 kB for the others. `static` is faster than it by 3.8× on `strings`, 2.3× on `nbody`, 1.9× on `fib`, 1.6× on `math`, 1.3× on `matmul`, `trees` and `sort`, 1.1× on `hash`, and within 4% of it on the rest (`sieve`, `mandel`, `collatz`).
* **`strings` is faster than C++** (0.71 of its time, and 0.30 of Julia's): the pieces of `string("x", i, "y")` are written to a `String` that is made at once, as `std::to_string` and `+` make three, and `parse` of the slice is as fast as `strtol`. (It was 1.7× behind C++ when the `string` was printed to a buffer.)
* The files are 52–56 kB (a program that has a `println` has an extra 16 kB page of writable data on arm64 macOS: see `small`), and 81 to 116 kB for the programs that allocate, which have the collector in them.

## Multithreaded benchmarks (`multithreaded/`)

```
julia +1.14 --project=. bench/multithreaded/run.jl [optimize] [ffp_contract] [reassoc] [kernels...] [threads...]    # default: all kernels, 1 2 4 8 10
```

`kernels` are names of kernels, or the groups `runtime` and `science` (below); with none, all of them run. For example `run.jl science 1 8` or `run.jl locked atomic 4` (see [How the benchmarks work](#how-the-benchmarks-work) for the columns and the other words). Each kernel runs with `nthreads = N` and the garbage collector for the static executable, `julia -tN` for Julia, `JULIA_NUM_THREADS=N` for JuliaC and `OMP_NUM_THREADS=N` for C. JuliaC requires `f::F where {F}` on the functions that only pass a function on, and prints with `Core.print`.

These are comparisons of runtimes, not of algorithms: the kernels are written the same way in each language, but C and OpenMP schedule loops differently from Julia tasks, so a difference in the kernels that are about the runtime itself (the first group below) is expected, and says something about the runtime.

The kernels are in `multithreaded/kernels.jl` (Julia, which runs them as they are, and StaticRuntime compiles them) and `multithreaded/kernels.c` (C with OpenMP), in two groups. The full tables of results and a figure for each group are on [multithreaded/RESULTS.md](multithreaded/RESULTS.md) (`multithreaded/plot_times.jl` makes the figures from the tables); each group below has the figure and the short version.

### `runtime` group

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
| `channel` | 2·10⁵ numbers sent through a `Channel` (buffer of 256) to one task for each thread, which add them up | Channels: a lock and a wait for every handoff |

![Total core time of each runtime kernel at 1 to 8 threads](multithreaded/runtime_times.png)

Our compiled executables match Julia on the kernels that are about compute and memory, and fall behind it where the performance of the (static) runtime itself is the cost (locks, many small tasks, the collector). The figure shows the total core time, the time multiplied by the number of threads, so a flat line is perfect scaling.

* **Compute- and memory-bound kernels are on par with Julia** (`stream`, `matmul`, `pfib`), and within about 30% of C.
* **`compute` (a `sin`/`cos` loop) is about twice as fast as Julia and matches C**, because the fusing of `sin` and `cos` (always on) turns the pair into one call of `sincos`, as clang does.
* **The runtime's own costs are where the executables fall behind Julia**, and only in a few places: `locked` from four threads up (many threads fighting over one lock; between 3.6 and 9 times slower than Julia and erratic), `many_tasks` at 8 threads (about 10% slower) and `allocating` at 6 and 8 threads (13 to 17% slower, because the other threads wait while one of them collects). Small objects scale as Julia's do.
* **`atomic` is the same everywhere**: C's version is `omp atomic seq_cst`, to match `Threads.atomic_add!`, which is sequentially consistent.
* `many_tasks` at 1 thread is much slower than C only because OpenMP runs a task immediately when there is a single thread, so C does not measure a scheduler there.
* **JuliaC's executables are about as fast as Julia's own** here too, except that `pfib` is around 1.3 times slower and `allocating` up to 2 times slower at low thread counts.

### `science` group: simulations and models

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

![Total core time of each science kernel at 1 to 8 threads](multithreaded/science_times.png)

For example workloads more similar to users are likely to actually write, a default StaticRuntime executable runs at about the same speed as Julia itself and within roughly 30% of C, and it scales with threads the same way. With `optimize = true` it often catches up with C or passes it (details below). The figure shows the total core time, the time multiplied by the number of threads, so a flat line is perfect scaling.

* **Most kernels are on par with Julia** (`heat`, `mandelbrot`, `psort`, `lorenz`, `md`, `monte_carlo`, `ising`), and `cg` and `ising` are up to a fifth faster at some thread counts. Compared with C they are within about 30%.
* **`monte_carlo` with `optimize` is 22-33% faster than C and Julia**, thanks to `wide_rng` (eight lanes of the random generator; the numbers are not Julia's but are repeatable for a given seed). `ising` does not get slower with it.
* **JuliaC's executables are as fast as Julia's own** in these (the code is the same).

### Effects of `optimize` and related keywords

The optimizer of LLVM on the whole program after the link is on by default (`optimize = :O2`, with the numbers that Julia gives, digit for digit), and `optimize = true` (a keyword of `compile_executable`) is the one switch to flip for more speed: it is `:O2` and, with `:auto` (the default of each), five more keywords that change the last digits. The tables of results have the static executable made with the defaults (`static`) and with `optimize = true` (`static+opt`), next to C, Julia and JuliaC of the same run (`run.jl optimize ...`). Each of the keywords can also be set by itself, and `false` turns one off even with `optimize = true`. `optimize = false` turns the optimizer off.

* **`optimize = :O2`** (the default) lets LLVM inline across the whole program (recursion such as `pfib` gets much faster: 28%, and `fib` 29%) and unroll short loops. `:O3` runs the larger pipeline, which made no program faster here. For WebAssembly the default is `:llvm` (the same, without `wasm-opt`, which has to be installed); `:O2` and `true` also run `wasm-opt`.
* **`ffp_contract`** fuses `a * b + c` into one `fma` where the CPU has it, as clang does by default. C is 1.2-1.3× faster than Julia on `lorenz` and `md` for this reason alone, and with it the executables catch up. The last digits then differ from Julia's. Not for WebAssembly.
* **`reassoc`** lets the sums of a loop be reordered, so that they vectorize (what `@fastmath` does, for your code only). It is what makes `nbody` (47%), `cg` (21%) and `matmul` (18%) faster, and for WebAssembly a plain sum of a loop three to five times as fast.
* **`align_loops`** starts the innermost loops on a 32-byte boundary, which takes away a few percent of luck with where a loop lands in memory. Not for WebAssembly.
* **`wide_rng`** makes `rand()` eight xoshiro generators side by side, which makes `monte_carlo` 28% faster and is why it beats C. The numbers are not Julia's for a given seed, but they are repeatable. Not for WebAssembly.
* **`vector_math`** replaces `exp`, `log`, `sin`, `cos`, `^` and the other elementary functions by polynomials that the vectorizer can use (within about 2 units in the last place, not always Julia's digits). Of the kernels here only `compute` (a `sin` and a `cos`) uses them much, and gains from it (with `fuse_sincos`); loops over arrays of them run 1.4 to 5 times faster; see [`docs/src/performance.md`](../docs/src/performance.md). It is also enabled by default for WebAssembly, where `libm` is not available.

* **Fused `sin` and `cos`** (one call for a `sin` and a `cos` of the same number, with the same results bit for bit) is always on, with or without `optimize`; it is why `compute` matches C.

What `optimize = true` adds to each kernel, over the default `:O2`, at 1 thread (the `static` and `static+opt` columns of [RESULTS.md](multithreaded/RESULTS.md)):

* **Faster:** `nbody` 47%, `monte_carlo` 28%, `cg` 21%, `lorenz` 19%, `md` 15%, `matmul` 18%, `compute` 14%, `mandelbrot` 6%. `lorenz` ends at parity with C and `md` ahead of it, `nbody` and `matmul` close to `C+opt` (`-O2 -march=native -ffast-math`), and `pfib` is the same as `C+opt` with the default (the optimizer is what it needed).
* **Slower:** none. Two things made kernels slower in earlier versions and are handled: the second pass of LLVM has its SLP vectorizer off (it turned the four neighbours that `ising` adds into a gather and a reduction), and a sum that goes round a loop is not fused where its product has no part of the sum in it (that made `matmul` 31% slower, as the chain of an `fma` is longer than that of an addition).
* **The same, within the variation from run to run:** the rest, and `allocating` does not get the 2.9× that `C+opt` has at 8 threads. No checksum differs between the two executables, and none fails to compile.

To see one keyword alone, `run.jl ffp_contract ...` and `run.jl reassoc ...` make the executable with it and without `optimize`.

### Adding a kernel

Write it as a plain function in `kernels.jl` (it must work both under Julia and when compiled), add a method `run_kernel(::Val{:name}, nt) = measure("name", () -> ..., reps)` and list the name in `RUNTIME_KERNELS` or `SCIENCE_KERNELS`; add the C version to `kernels.c` with the same name (a `BEST(...)` line guarded by `want`). Use a deterministic checksum as the result so the three can be compared, or give it a tolerance in `TOLERANCE` in `run.jl` if it cannot be.