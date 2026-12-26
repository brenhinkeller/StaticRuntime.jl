# Binary size and performance

## Binary size

A program has the code it uses, and the Julia objects that it refers to, copied into the binary (strings, constant arrays and `Dict`s, and the type objects that the type tags and `isa` read). What is not used is not included. Measured on macOS (arm64, Julia 1.14.0-beta1): the bytes of the sections of the executable that are in the file (code, constants and data; `size -m`), and the file, which is made of pages of 16 kB and has the table of the symbols of the entry point. The last column is with `small = true` (see below), which changes the file and not the sections (the sections differ by a few bytes at most). The collector is left out of a program that does not need it (`gc = :auto`), and the code that only runs to stop with an error is optimized for size:

| program                                            | sections | file    | file, `small` |
|:---------------------------------------------------|---------:|--------:|--------------:|
| `main(argc, argv)`: `println("hello")`             |   2.1 kB |   51 kB |     34 kB |
| `main(argc, argv)`: `println(fib(30))`             |   8.9 kB |   54 kB |     34 kB |
| `main(args)`: `println("hello")`                   |   2.1 kB |   51 kB |     34 kB |
| `main(args)`: `println(length(args) + 42)`         |   8.8 kB |   54 kB |     34 kB |
| a `Dict` of strings, a lookup                      |    33 kB |   75 kB |     51 kB |
| `parse(Int, ...)` in a `try`, the message printed  |    51 kB |   97 kB |     68 kB |
| `sqrt` and `println` of a `Float64`                |    47 kB |   89 kB |     67 kB |
| `sort(rand(100))`                                  |    67 kB |  110 kB |    101 kB |
| a sieve of Eratosthenes (the README example)       |    93 kB |  132 kB |    118 kB |
| a `Dict` of tuples, a matrix product, `display`    |   126 kB |  168 kB |    135 kB |

What a compiled binary includes, and when:

* **The collector** (20 kB of code and 8 kB of data) is there if the program needs it (`gc = :auto`, the default for executables; `gc = true` always has it, `gc = false` never does). With `gc = :auto`, there is no collector if the program allocates a "finite" amount of memory in all, which is to say nothing that it allocates is in a loop, or in a function that is called from a loop or that calls itself (or that something refers to without calling it, as in a callback of a library). The analysis is of the code, and not of the sizes: a program that allocates a gigabyte once has no collector.
* **GC Hooks for finalizers** (5 kB) are there if the program registers a finalizer (`BigInt`, the wrappers of libraries, `finalizer(f, x)`).
* **Tables of characters** are included, one for each question that is asked: `isspace` of a character that is not ASCII is a table of a few bytes; `show` of a string (the printable characters) 12 kB; `isletter` and the like 33 kB.
* **Code that runs only to stop with an error is optimized for size**, as `-Oz` does: it is about 10% of the code of a program that prints, parses or sorts, and nothing waits for it. The same for all of the program would be 18 to 23% smaller, but 12 to 34% slower.

What the program is known not not use is not included. For example, the infrastructure for `===` of types is included only if the code calls `jl_egal__unboxed`; and the table of the types of the small tags is made only if the code indexes it with something that is not a constant (`isa` on a boxed value does). Otherwise each of the types that the code names is one object. The `isa` table (`ijl_subtype`) is as large as the number of types asked about times the number of types in the binary that are subtypes of them. Meanwhile, `println(Any[...])` is substantially larger than `println` of a concrete type because it has the code to show each of the types that inference found to possibly exist in that slot,  plus any that were registered with [`add_dispatch_candidates!`](@ref).

As an example, the data section of a program that prints a number consists mostly of two things: 
* about 4.5 kB of objects, which includes the type of `Int64` that the error for a conversion that fails (an `InexactError`) holds, with the name of it; and
* about 5 kB that is zero at the start (the stack of the exception handlers and the task that the runtime stands in for, which are not in the file). 
A program without any code that can throw(`main(argc, argv)` with `println("hello")`) has neither. The objects that are types are copied for what a program does with them: telling the type of an object from another (the tag), its name (`nameof`) and its parameters. Not for what a type refers to: its supertypes, the wrapper and the names of the fields. A program does not have these (a call that would need them is dynamic anyway), and with them the objects of a small program were more than twice as many. Showing a string needs a table of the characters that can be printed, which is about 12 kB (and not that of the categories of all characters, which is 33 kB). `%f` of a `Float64` in `@printf` needs the tables of Ryu for the fixed format, which are 190 kB: `%g`, `%e` and `show` have much smaller ones.

### Optional flags

* **`small = true`** (for `compile_executable`) makes a smaller file where that makes no difference to what the program does.
In this case, the linker leaves out the **names of the functions** of the program, but its entry point (on macOS, `-x`: 5 to 25 kB; on Linux `-s`), and, on macOS, the segment for the **constants and the table of the addresses of functions** that is made read-only as a safety feature when the program starts (`-no_data_const`: a page of 16 kB, of which a small program uses a few hundred bytes). Passing your own `cflags` replaces these.

## Performance compared with C and C++

The same programs in C and C++ (Apple clang 14, `-O2`) and in Julia compiled by this package (macOS, Apple M1 Max; the time of the best of 5 runs, in seconds; the answers are the same). The Julia of the loops has `@inbounds` as the C has no checks, and the  data are laid out as in C. (The C is compiled with clang's default, which fuses a multiplication and an addition into one instruction: Julia does that only where `muladd` or `fma` is written.)

| program                          | C       | C++     | here    | here, `small` (file) |
|:---------------------------------|--------:|--------:|--------:|---------------------:|
| recursive `fib(38)`              | 0.120   |         | 0.150   | 34 kB (C: 33 kB)     |
| sieve of Eratosthenes (50M)      | 0.101   |         | 0.108   | 34 kB                |
| matrix product (500, loops)      | 0.022   |         | 0.022   | 34 kB                |
| Mandelbrot (1500)                | 0.122   |         | 0.130   | 34 kB                |
| n-body (5M steps, array of structs) | 0.265 |        | 0.292   | 34 kB                |
| Collatz (3M)                     | 0.429   |         | 0.430   | 34 kB                |
| `sin`, `exp`, `log`, `atan`, `sqrt` (20M) | 0.222 |    | 0.228   | 34 kB                |
| binary trees (allocation, depth 18) | 3.34 |         | 0.545   | 86 kB                |
| string building and parsing (2M) |         | 0.086   | 0.161   | 86 kB                |
| sort of 3M integers              | 0.28 (`qsort`) | 0.179 (`std::sort`) | 0.029 | 102 kB |
| hash table of 2M keys            |         | 0.573   | 0.093   | 86 kB                |

The first seven examples have `main(argc, argv)` and `atol` as in C; the others have `main(args)` and `parse`. Programs that allocate a finite amount of memory have no collector, which is why the examples with non-allocating loops are 34 kB. Those that print a `Float64` do it with `printf` of [StaticTools](https://github.com/brenhinkeller/StaticTools.jl), as C does; `println` of a `Float64` adds the code for Julia's shortest representation (about 33 kB).

The programs, the C and C++ that they are compared with, and a script that makes and times them are in `bench/singlethreaded` (and `bench/multithreaded` has the same for threads: tasks, locks, allocation and kernels of simulations, against Julia and C with OpenMP; see `bench/README.md`). That README also has the results of the threaded kernels against Julia, [JuliaC](https://github.com/JuliaLang/JuliaC.jl) and C at 1, 4 and 8 threads, and what `optimize`, `ffp_contract` and `reassoc` do to each of them (see [Options that change speed and size](@ref)).

For loop-heavy arithmetic, programs are within about 10% of C (`fib` aside). What is faster than C or C++ is the library (`sort!` of integers is a counting sort for a small range, and `Dict` is a flat table where `unordered_map` has a node for each key; the allocator and collector of the binary tree program). The things that are slower: recursion (`fib`, 25% behind; plain Julia is the same: it is LLVM's code for it), some functions of the math library (Julia's own `log`, `tan` and `^` take 1.1 to 1.3 times what those of the C library do on this machine; `sin`, `cos` and `atan` are as fast or faster. On Apple Silicon the code generator is told not to build constants from integer instructions (`fuse-literals`), which made them 1.3 to 1.5 times slower), and string building, where `string` of several pieces and `parse` of a `SubString` take 1.9 times what C++'s `std::string` and `strtol` do. With `optimize = true` the program is optimized once more after it is linked (`O2` on the whole program): `fib` takes 0.106 s (faster than C), the binary trees 0.43 s and the strings 0.149 s. It is not the default: it can add up the elements of a reduction in `@simd` (and of a `Float16` sum) in another order than Julia does, and so give a result that differs from Julia's in the last digits, and it has failed tests on CI that the default passes. A program that allocates and keeps memory in lists and hash tables has more of it than C does (the hash table program is 135 MB where C++'s is 75 MB). The files are as small as C's for a program that does not allocate (`small = true`, a raw `main(argc, argv)`), and tens of kilobytes more when it prints, parses, or allocates in loops (see [Binary size](@ref)).

## Options that change speed and size

Everything that changes how fast a program is, or how large, is a keyword of [`compile_executable`](@ref) (and `compile_shlib`). None of them changes what the program does, except that `ffp_contract` and `reassoc` can change the last digits of floating-point results. The defaults are the smallest program, and arithmetic as Julia does it.

| keyword | default | what it changes |
|:--|:--|:--|
| `optimize` | `false` | the optimizer of LLVM on the whole program after the link; for WebAssembly `wasm-opt` also |
| `ffp_contract` | `:auto` | fused multiply-add (the last digits) |
| `reassoc` | `false` | reordered floating-point operations: vectorized sums (the last digits) |
| `fuse_sincos` | `:auto` (on) | a `sin(x)` and a `cos(x)` of the same number are made by one call of `sincos` (and `sinpi`, `cospi` by `sincospi`) |
| `wide_rng` | `:auto` (on with `optimize`) | `rand()` is made of eight generators side by side, as vector instructions (not Julia's numbers, but reproducible) |
| `vector_math` | `:auto` (on with `optimize`) | `exp`, `log`, `sin`, `cos`, `tan`, `sinh`, `sqrt` and more, of a `Float64` or `Float32`, are polynomials that the vectorizer can use, not Julia's tables (within 2 units in the last place; not always Julia's digits; `log` of a negative number and `sin` of an infinity are `NaN`) |
| `align_loops` | `:auto` (on with `optimize`) | where the innermost loops start in memory (a few bytes of padding for each) |
| `cpu` | `:auto` | the instructions and vector widths that the code uses |
| `small` | `false` | the size of the file (what the linker leaves out) |
| `merge_functions` | `true` | the size of programs that print and show many types |
| `gc` | `:auto` | whether the collector is in the program |
| `nthreads` | `0` | whether tasks run in parallel, and the size of the runtime |
| `libraries` | `:system` (`:replace` where nothing can be loaded) | what code the calls of libraries run |

**`optimize`** (`true`, `false`, `:llvm` or `:wasm`) runs the `O2` pipeline of LLVM once more on the whole program after the runtime is linked and the functions are inlined, which the first stage cannot do (it ran on one function at a time). It is for the programs that spend their time in the code of the author: recursion (`pfib` 30% faster, which is C's time), simulations that have `fma` (`lorenz` is 0.165 s to 0.127 s, which is C's time, `md` 0.43 s to 0.40 s), and 4 to 6% for `nbody`, `mandelbrot` and `cg`. The others are as fast as they were. `optimize = :llvm` is this alone, `:wasm` is `wasm-opt` alone (which does not reorder the sums of a reduction, as `:llvm` can with `reassoc`), and `true` both. It is `false` by default, and the environment variable `STATIC_RUNTIME_OPTIMIZE` (`true`, `false`, `llvm` or `wasm`) sets the default, for running a whole test suite with it. With it, two things are done that the pipeline does not: the vectorizer that makes a vector of several loads and additions that are not a loop (`SLP`) is turned off for this pass, where it made `ising` 25% slower with a branch that is not predicted; and a sum that goes round a loop is not fused with its product, see `ffp_contract`.

**`ffp_contract`** (`true`, `false` or `:auto`) lets `a * b + c` be one `fma` instruction. On AArch64 every CPU has it, and on x86-64 it is for `cpu = :native` on a CPU that has `fma`. It is what C compiled by `clang` does by default, and the reason that C is 1.2 to 1.3 times faster than Julia for an ensemble of ODEs (`lorenz`) or a molecular dynamics (`md`). It rounds once, so the result is not Julia's last digit. It applies to the code that is yours: not to `Base`, the standard libraries or the runtime, whose functions are exact only if each operation is rounded (`x^y` has a splitting of a number in two). `:auto` is `true` with `optimize = true` or `:llvm`, and `false` without; it is always `false` for WebAssembly, which has no scalar `fma` (`true` there is an error). A sum that goes round a loop, in which the product has no part of the sum (`s += a[i] * b[j]`), is **not** fused: an `fma` takes 4 cycles on an M1 where an addition takes 3, and the chain of the sum is a third longer (`matmul` was 31% slower, as it is in C). Where the product has the sum in it (`x += h * x`) it is fused, as that makes the chain shorter.

**`reassoc`** (`true` or `false`) lets the additions, subtractions, multiplications and divisions of your code be done in another order, as `@fastmath` does, but without `nnan` and `ninf`: numbers that are not finite behave as they do. A sum of a loop can be vectorized or made as several sums, a division by a number is a multiplication by its reciprocal, and the sign of a zero is not kept. The result is not always Julia's last digit. It is useful with `optimize` (the molecular dynamics `md` is 5% faster, which is C's time), and on its own marks the instructions only, for the optimizer that runs on the code. Like `ffp_contract`, it is for your code only. Both are made by the step of this package that links the runtime: a program that is given its own `llvm_postprocess` (which replaces that step) has neither, and the optimizer of LLVM after the link (`optimize = true`) is not run either.

**`fuse_sincos`** (`true`, `false` or `:auto`, which is on) makes the sine and the cosine of one number, where one of them is always followed by the other (in one block of the code, or in blocks that are always run together: not where a branch can leave one out, which would be a call that the program did not make), one call of `sincos` (`sincospi` for `sinpi` and `cospi`): the two share the reduction of the argument, which is then done once. It is what clang does with `sin(x) * cos(x)` (the C library has a `sincos`), and a loop of that takes 0.51 s for 0.80 s (10⁸ numbers, one thread), which is the time of the same loop in C. The results are those of the separate calls, bit for bit (compared over millions of numbers, in `Float64` and `Float32`), so it is on whether or not `optimize` is: the one difference is the message of the error for an infinite number (`DomainError`, which names `sincos`). It costs nothing that can be measured when compiling (a program of all the kernels of `bench/`: 3.1 s with and without it). Nothing is fused when the sine and the cosine are of different numbers (a loop that changes the number between them), or one of them can be left out.

**`wide_rng`** (`true`, `false` or `:auto`) makes the `rand()` of a thread of eight xoshiro256++ generators (the lanes) that make eight numbers in one step of vector instructions (two vectors of four), and are handed out one at a time. A loop that asks for numbers one after another waits for the end of each step of Julia's generator, which is a chain of operations on its state; the eight lanes are eight chains that go on together, and a loop of `rand()` (the `monte_carlo` kernel of `bench/`: 80 million turns of two numbers) takes 0.131 s for 0.193 s. The numbers are **not Julia's** for the same seed, which is why it is on only with `optimize` (where the program is meant to be fast and does not have to match Julia, as it does for the sizes of the binaries): they are reproducible, the same for a seed in each task whatever the threads do, because each lane is made from the four words of the state of the task (by a hash), and the lanes are folded back into the words when the task stops, when a task is made, and when anything else looks at the state (`getstate`, which `rand!` of an array, `copy` and `seed!` do). Explicit generators (`Xoshiro(seed)`) are not changed, and give Julia's numbers. It is off for WebAssembly.

**`vector_math`** (`true`, `false` or `:auto`) makes `exp`, `exp2`, `log`, `log2`, `log10`, `sin`, `cos`, `sincos`, `tan`, `sinpi`, `cospi`, `sincospi`, `sinh`, `cosh` and `sqrt` of a `Float64` (and the same of a `Float32`, by rounding those) of polynomials of the argument with no table and no branch (src/overrides/vector_math.jl), which LLVM can vectorize. A loop over an array of random numbers takes about 1.4 times less time for `exp` on a CPU (1.9 times less on WebAssembly), 2 times less for `log`, 3 times less for `sin`, `cos`, `tan`, `sinpi` and `cospi` (Julia's branch on the quadrant), 5 times less for `sinh` and `cosh`, and 3 times less for `sqrt`; a program that uses `exp` is about 2 KB smaller. With SpecialFunctions.jl loaded, `erfc` (which the cumulative distribution of a normal distribution is made of) is made so as well, from the quotient of two polynomials and `exp(-x^2)` (`ext/StaticRuntimeSpecialFunctionsExt.jl`, with its coefficients from `tools/erfc_coefficients.jl`): a loop takes 6.0 ns for each number where the math library takes 11.4, and 11 ns on WebAssembly, where the library's function takes 224. `erf` is not made so, as Julia's is as fast as it can be with the same branches and polynomials. The results are within 0.65 (`exp`), 0.8 (`log`, `sin`, `cos`, `sinpi`, `cospi`), 1.1 to 1.5 (`cosh`, `log2`, `log10`, `sinh`), 1.8 (`tan`) and 6 (`erfc`) units in the last place of the true values, where Julia's are within 0.5 to 0.8, so a digit can differ from Julia's. A branch that throws keeps a loop from being vectorized, so `log`, `log2`, `log10` and `sqrt` of a negative number are `NaN` and not a `DomainError`, and `sin`, `cos`, `sincos` and `tan` of an infinity, and of a number of more than 1e8 (which the reduction of the argument is exact for), are `NaN` (for `sinpi`, `cospi` and `sincospi`, more than 1e15). `:auto` is on with `optimize` (`true` or `:llvm`) and off without.

**`align_loops`** (`true`, `false`, `:auto` or a power of two, in bytes) makes the innermost loops start at a multiple of 32 bytes (or of that number), by the metadata `llvm.loop.align`, which costs at most that many bytes of padding for each loop. The code generator does not choose where a loop starts, and the same loop can run a few percent faster or slower for where it is. `:auto` is on when `optimize` runs the optimizer of LLVM, and off otherwise, and always off for WebAssembly. A loop of random numbers that was measured, at 0.38 s whether or not it was aligned, did not change, and the force loop of a molecular dynamics kernel was 3% faster (0.371 s to 0.359 s for 32, 64 or 128 bytes, not 16): it is a setting for the loops that are the whole of a program, and it is as likely to do nothing as to help.

**`cpu`** (`:auto`, `:native`, `:generic` or a name) is the CPU that the code is made for, which says which instructions it has (`fma`, wider vectors) and the width of the vectors that the vectorizers choose. See [The CPU that a program is made for](@ref).

**`small`** makes a smaller file, by leaving out the names of the functions and (on macOS) the page of constants that is made read-only: 17 to 33 kB less for the small programs, and nothing of what the program does changes. See [Optional flags](@ref).

**`merge_functions`** merges the functions that are the same code (`print` of each kind of number): a program that prints and shows many types is up to a fifth smaller. It is on, and only a program that is being debugged has a reason to turn it off.

**`gc`** decides whether the program has a collector (20 kB of code and 8 kB of data). `:auto` has one only if the program allocates in a loop. `gc = false` leaves it out always, and nothing is then ever freed: it suits a program that runs briefly, and not one that allocates in a loop (see [Memory and the garbage collector](@ref)).

**`nthreads`** is `0` by default: each task runs to its end on the stack of the one that waits, and the smallest programs result. `nthreads >= 1` gives each task a stack, and with more than one thread the tasks run in parallel with a collector that stops the threads (see [Tasks](@ref)). The allocation of small objects scales to 8 threads: the binary-trees kernel at 1, 2, 4 and 8 threads takes 0.088, 0.050, 0.028 and 0.018 s, where Julia takes 0.098, 0.052, 0.029 and 0.018 s.

**`libraries`** is `:system`, `:bundle`, `:replace` or `:error`. With `:replace`, the calls of the libraries that have a replacement (`BLAS` and `LAPACK`, `PCRE2` for `Regex`, the random numbers) run code in Julia that is in the binary, and the program needs no library file. See [Libraries: `BigInt`, `BigFloat`, `Regex`, JLLs and libraries of your own](@ref).

What is done without an option: the code that runs only to stop with an error is optimized for size (see [Binary size](@ref)); and the collector, the finalizer hooks and the tables of characters are in the program only if it uses them.

For the time that the options take, and the kernels that they change, see `bench/README.md`: `bench/multithreaded/run.jl optimize reassoc ...` makes a table of a kernel with and without them.

## The CPU that a program is made for

A program that is made for the machine that compiles it uses everything that its CPU has: its instructions (fused multiply-add, wider vectors) and the vector widths that the vectorizers choose by. `cpu` of [`compile_executable`](@ref) (and `compile_shlib`) says which CPU:

* `:auto` (the default): the host's own CPU, for an executable or a library for the host. For what is made to be taken to other machines (`output = :object` and `:llvmir`) and for any other target the generic CPU of the architecture, which every machine of it runs.
* `:native`: the host's own CPU for `output = :object` and `:llvmir` too.
* `:generic`: the generic CPU, for an executable that is to run on any machine of the architecture (the one that is made on a machine with AVX-512 does not run on one that has not). Where a program is not made for the host's own CPU, the libraries of the machine are not what it finds (`libraries` is `:replace` unless it is given).
* a name (`"skylake"`, `"apple-m2"`): that CPU.

The machine code is the CPU's, and the IR is made for the generic CPU for all but `:auto` and `:native` of a program for the host. For a triple that is not the host's, `cpu` is the CPU of the program (see [The CPU of a target](@ref)); a target that is made already (`cross_target(triple; cpu = ...)`, a `StaticTarget`) has its own, and `cpu` is an error with it.
