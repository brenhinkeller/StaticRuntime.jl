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

The same programs in C and C++ (Apple clang 14, `-O2`, the pipeline of the default of this package; and `tuned`, with `-O2 -march=native -ffast-math`, which is to C what `optimize = true` is to this package: it may change the last digits, as in the Mandelbrot, marked `~`) and in Julia compiled by this package (macOS, Apple M1 Max; the mean of 16 runs, in seconds; the answers are the same). The Julia of the loops has `@inbounds` as the C has no checks, and the  data are laid out as in C. (The C is compiled with clang's default, which fuses a multiplication and an addition into one instruction: Julia does that only where `muladd` or `fma` is written.)

| program | C or C++ | C or C++, tuned | here | here, `optimize = true` | here, `small` (file) |
|:--|--:|--:|--:|--:|--:|
| recursive `fib(38)` | 0.1194 | 0.1189 | 0.1067 | 0.1069 | 34 kB (C: 34 kB) |
| sieve of Eratosthenes (50M) | 0.1 | 0.1005 | 0.1085 | 0.1107 | 34 kB |
| matrix product (500, loops) | 0.0217 | 0.02066 | 0.02278 | 0.02123 | 34 kB |
| Mandelbrot (1500) | 0.1208 | 0.1441 (`~`) | 0.1308 | 0.1279 | 34 kB |
| n-body (5M steps, array of structs) | 0.2703 | 0.2407 | 0.1318 | 0.132 | 33 kB |
| Collatz (3M) | 0.4281 | 0.4268 | 0.4258 | 0.4289 | 34 kB |
| `sin`, `exp`, `log`, `atan`, `sqrt` (20M) | 0.2219 | 0.2216 | 0.2278 | 0.2182 | 34 kB |
| binary trees (allocation, depth 18; `malloc`) | 3.381 | 3.429 | 0.2685 | 0.2691 | 85 kB |
| string building and parsing (2M; `std::string`) | 0.0957 | 0.09539 | 0.06682 | 0.06709 | 85 kB |
| sort of 3M integers (`std::sort`) | 0.1798 | 0.1811 | 0.03013 | 0.02897 | 85 kB |
| hash table of 2M keys (`std::unordered_map`) | 0.6123 | 0.6375 | 0.09596 | 0.09614 | 85 kB |

The first seven examples have `main(argc, argv)` and `atol` as in C; the others have `main(args)` and `parse`. Programs that allocate a finite amount of memory have no collector, which is why the examples with non-allocating loops are 34 kB. Those that print a `Float64` do it with `printf` of [StaticTools](https://github.com/brenhinkeller/StaticTools.jl), as C does; `println` of a `Float64` adds the code for Julia's shortest representation (about 33 kB).

The programs, the C and C++ that they are compared with, and a script that makes and times them are in `bench/singlethreaded` (and `bench/multithreaded` has the same for threads: tasks, locks, allocation and kernels of simulations, against Julia and C with OpenMP; see `bench/README.md`). That README summarizes the results of the threaded kernels against Julia, [JuliaC](https://github.com/JuliaLang/JuliaC.jl) and C (the tables and figures are in `bench/multithreaded/RESULTS.md`), and what `optimize`, `ffp_contract` and `reassoc` do to each of them (see [Options that change speed and size](@ref)).

For loop-heavy arithmetic, programs are within about 10% of C (`fib` aside). What is faster than C or C++ is the library (`sort!` of integers is a counting sort for a small range, and `Dict` is a flat table where `unordered_map` has a node for each key; the allocator and collector of the binary tree program; `string` of strings, characters and integers, which is made once, of its size). The things that are slower: recursion (`fib`, 26% behind; plain Julia is the same: it is LLVM's code for it), some functions of the math library (Julia's own `log`, `tan` and `^` take 1.1 to 1.3 times what those of the C library do on this machine; `sin`, `cos` and `atan` are as fast or faster. On Apple Silicon the code generator is told not to build constants from integer instructions (`fuse-literals`), which made them 1.3 to 1.5 times slower). By default the program is optimized once more after it is linked (`optimize = :O2`: `O2` on the whole program, which gives Julia's numbers), and `optimize = true` does that and turns on the options that change the last digits: with the default `fib` takes 0.107 s (faster than C, and 0.151 s without the optimizer), the binary trees 0.270 s (0.323 s) and `nbody` 0.132 s (0.294 s), and `true` adds to that in the loops of floating-point sums (the kernels of `bench/multithreaded` show it). `true` is not the default because it can add up the elements of a reduction in `@simd` (and of a `Float16` sum) in another order than Julia does, and so give a result that differs from Julia's in the last digits. A program that allocates and keeps memory in lists and hash tables has more of it than C does (the hash table program is 135 MB where C++'s is 75 MB). The files are as small as C's for a program that does not allocate (`small = true`, a raw `main(argc, argv)`), and tens of kilobytes more when it prints, parses, or allocates in loops (see [Binary size](@ref)).

## Options that change speed and size

Everything that changes how fast a program is, or how large, is a keyword of [`compile_executable`](@ref) (and `compile_shlib`). The defaults are the arithmetic that Julia does, and the optimizer of LLVM on the whole program (`optimize = :O2`; `small = true` makes the smallest file). Most of the options below change only speed or size, but some change the last digits of floating-point results (`ffp_contract`, `reassoc`, `vector_math`), the random numbers of a seed (`wide_rng`), or what the program frees (`gc = false`), and each says so.

There are two levels of optimization. `optimize = :O2` (or `:O3`) is the optimizer of LLVM on the whole program, and it gives the same numbers as Julia, digit for digit: it changes how fast the program is, and not what it computes. `optimize = true` is the one switch for speed: it is `:O2` and, with `:auto` (the default of each), it turns on `reassoc` and `vector_math` (for every target) and `ffp_contract` and `wide_rng` (not by default for WebAssembly, where the engine makes the code that runs, and fused multiply-adds and the eight lanes of random numbers are no faster, or slower; `true` asks for them there), which do change the last digits or the random numbers. `align_loops` goes with both. Each can be set by itself, and `false` turns one off even with `optimize = true`, and `true` turns one on with `:O2`.

What each value of `optimize` runs. The options that change the numbers (`reassoc`, `vector_math`, `ffp_contract`, `wide_rng`) follow `true` alone: `:O2`, `:O3`, `:llvm` and `:wasm` change none of them.

| `optimize` | LLVM after the link | `wasm-opt` (WebAssembly only) | turns on `reassoc`, `vector_math`, ... (changes the numbers) |
|:--|:--|:--|:--|
| `:auto` (the default) | pipeline `O2` (for WebAssembly, as `:llvm`) | no | no |
| `false` | no | no | no |
| `true` | pipeline `O2` | yes | yes |
| `:O2` | pipeline `O2` | yes | no |
| `:O3` | pipeline `O3` | yes | no |
| `:llvm` | pipeline `O2` | no | no |
| `:wasm` | no | yes | no |

| keyword | default | what it changes |
|:--|:--|:--|
| `optimize` | `:auto` (`:O2`; `:llvm` for WebAssembly) | the optimizer of LLVM on the whole program after the link; `wasm-opt` also, for WebAssembly, with `true`, `:O2` or `:O3` |
| `ffp_contract` | `:auto` (on with `optimize = true`, except on wasm) | fused multiply-add (the last digits) |
| `reassoc` | `:auto` (on with `optimize = true`) | reordered floating-point operations: vectorized sums (the last digits) |
| `align_loops` | `:auto` (on with `optimize`, except on wasm and with `small = true`) | where the innermost loops start in memory |
| `wide_rng` | `:auto` (on with `optimize = true`, except on wasm) | `rand()` is eight generators side by side (not Julia's numbers, but reproducible) |
| `vector_math` | `:auto` (on with `optimize = true`, for the functions that are faster on the target) | `exp`, `log`, `sin`, `^` and more are polynomials that the vectorizer can use (the last digits) |
| `cpu` | `:auto` | the instructions and vector widths that the code uses |
| `small` | `false` | the size of the file (what the linker leaves out) |
| `merge_functions` | `true` | the size of programs that print and show many types |
| `gc` | `:auto` | whether the collector is in the program |
| `nthreads` | `0` | whether tasks run in parallel, and the size of the runtime |
| `libraries` | `:system` (`:replace` where nothing can be loaded) | what code the calls of libraries run |
| `limits` | `(split = 64, dispatch = 16, slot = 64)` | how far calls on abstract types are expanded: compile time and size (see [Compiling: overrides, passes, and inference](@ref)) |

### Optimization options:

**`optimize`** (`true`, `false`, `:O2`, `:O3`, `:llvm` or `:wasm`) runs the `O2` pipeline of LLVM once more on the whole program after the runtime is linked and the functions are inlined, which the first stage (one function at a time) cannot do, and for WebAssembly `wasm-opt` on the module. It helps the programs that spend their time in the code of the author: recursion (`pfib` 29% faster, faster than C), loops of arithmetic (with the options above), and the others are as fast as they were. `:O2` is the same without the options that change the numbers (`reassoc`, `ffp_contract`, `vector_math`, `wide_rng`), which is why loops of floating-point arithmetic are not made faster by it, and recursion and allocation are; `:O3` runs the pipeline `O3` instead, which was no faster in the benchmarks and made `fib` 15% slower; `:llvm` and `:wasm` are only the first and only the second. The default, `:auto`, is `:O2` (and `:llvm` for WebAssembly, which does not need `wasm-opt`); `false` is no optimization after the link. The environment variable `STATIC_RUNTIME_OPTIMIZE` sets the default, for running a whole test suite with it. The vectorizer for loads and additions that are not in a loop (`SLP`) is turned off for this pass, as it made `ising` 25% slower.

**`ffp_contract`** (`true`, `false` or `:auto`) lets `a * b + c` be one `fma`, as `clang` does by default, which is why C is 1.2 to 1.3 times faster than Julia for an ensemble of ODEs (`lorenz`) or a molecular dynamics (`md`). It rounds once, so the result is not always Julia's last digit. It is for the code that is yours, not `Base`, the standard libraries or the runtime, whose functions are exact only if each operation is rounded. It is on where the CPU has `fma` (all of AArch64, and x86-64 with `cpu = :native` on a CPU that has it), never by default for WebAssembly, whose stand-in for `fma` is no faster (`true` makes it there), and a sum that goes round a loop (`s += a[i] * b[j]`) is not fused, as the chain of the sum would be longer (`matmul` was 31% slower).

**`reassoc`** (`true`, `false` or `:auto`) lets the additions, subtractions, multiplications and divisions of your code be done in another order, as `@fastmath` does but without `nnan` and `ninf`. The sum of a loop is then vectorized (`nbody` 47% faster, `cg` 23%, `matmul` 18%, the time of C with `-ffast-math`), at the cost of not always giving Julia's last digit. It is marked before the first optimization of LLVM, which is what lets it vectorize, and it is for your code only. It is on for WebAssembly as well, where a plain sum of a loop is three to five times as fast (the engine does not reorder a sum itself), for a module that is a little larger.

**`align_loops`** (`true`, `false`, `:auto` or a power of two, in bytes) starts the innermost loops at a multiple of 32 bytes (at most that many bytes of padding for each), as the code generator does not choose where a loop starts and the same loop can be a few percent faster or slower for where it is. It is a setting for loops that are the whole of a program, and as likely to do nothing as to help. `:auto` leaves it off with `small = true`, as the padding makes the file larger.

**`wide_rng`** (`true`, `false` or `:auto`) makes `rand()` eight xoshiro256++ generators side by side, made eight numbers at a time by vector instructions, where Julia's is one chain of operations that a loop waits for: a loop of `rand()` is about 30% faster (`monte_carlo` 31%). The numbers are not Julia's for the same seed, which is why it is on only with `optimize`, but they are reproducible: the same for a seed, in each task, whatever the threads do. A generator that you make (`Xoshiro(seed)`) is not changed.

**`vector_math`** (`true`, `false` or `:auto`) replaces `exp`, `exp10`, `log`, `sin`, `cos`, `tan`, `tanpi`, `atan`, `sinh`, `tanh`, `sqrt`, `^` of two floating-point numbers and the other elementary functions of a `Float64` (and a `Float32`, by rounding) by polynomials with no table and no branch (`src/overrides/vector_math.jl`), which LLVM can vectorize. Whether that is faster depends on how wide the vectors are and on the function: on the 128-bit vectors of an Apple M1 (two `Float64`) a loop is 1.2 to 2.2 times faster for `log`, `log2`, `log10`, `sincos`, `tand`, `asinh`, `acosh`, `atanh` and `sqrt`, and no faster or up to 2 times slower for `exp`, `sin`, `cos`, `tan`, `^` and the others, which Julia has a table or a short path for. So `:auto` follows the width of the vectors: those nine functions for 128 bits (AArch64, and x86-64 without AVX2), 18 for 256 bits (AVX2), 25 for 512 (AVX-512 with `vector_width = 512`), and all of them for WebAssembly, where the other choice is a call to the host. The wider lists are predictions and not measurements (the time of a number is a part that more lanes do not shorten and a part that they do, and two measurements on the M1 give both for each function), until they are timed on a CPU that has those vectors. `true` is all of them. With SpecialFunctions.jl, `erf` and `erfc` are made so too. The results are within about 2 units in the last place of the true value (`^` 0.83, `erfc` 6), where Julia's are within 0.8, so a digit can differ from Julia's. A branch that throws would keep a loop from being vectorized, so `log` of a negative number, `x^y` of a negative `x` and a `y` that is not an integer, and `sin` of an infinity or of a number of more than 1e8 (`tanpi` of an infinity: Julia's is an error) are `NaN` and not an error, as are `asin`, `acos`, `acosh`, `atanh` and `log1p` outside of their domains. It does not make `cbrt`, `hypot`, the functions of a `Float16` or the other special functions (`gamma`, `loggamma`, `erfinv`, the Bessel functions). The functions are replaced and not copied (`replace_on_target!`), so without the option they are Julia's own. Notably, **Fused `sin` and `cos`** need no option. Where one is always followed by the other for the same number (`sin(x) * cos(x)`, or `sinpi` and `cospi`), they are one call of `sincos` (`sincospi`), which does the reduction of the argument once: a loop of `sin(x) * cos(x)` takes 0.51 s for 0.80 s, as clang does it. The results are the same as the separate calls, bit for bit, with or without `optimize`.

**`cpu`** (`:auto`, `:native`, `:generic` or a name) is the CPU that the code is made for, which says which instructions it has (`fma`, wider vectors) and the width of the vectors that the vectorizers choose. See [CPU options](@ref).

### Size options

**`small`** makes a smaller file, by leaving out the names of the functions and (on macOS) the page of constants that is made read-only: 17 to 33 kB less for the small programs, and nothing of what the program does changes. See [Optional flags](@ref).

**`merge_functions`** merges the functions that are the same code (`print` of each kind of number): a program that prints and shows many types is up to a fifth smaller. It is on, and only a program that is being debugged has a reason to turn it off.

### Other options that influence size and performance

**`gc`** decides whether the program has a collector (20 kB of code and 8 kB of data): `:auto` has one only if the program needs it (it allocates in a loop). `gc = false` leaves it out always, and nothing is then ever freed: it suits a program that runs briefly, not one that allocates in a loop (see [Memory and the garbage collector](@ref)).

**`nthreads`** is `0` by default: each task runs to its end on the stack of the one that waits, and the smallest programs result. `nthreads >= 1` gives each task a stack, and with more than one thread the tasks run in parallel, with a collector that stops the threads (see [Tasks](@ref)). The allocation of small objects scales to 8 threads as Julia's does.

**`libraries`** is `:system`, `:bundle`, `:replace` or `:error`. With `:replace`, the calls of the libraries that have a replacement (`BLAS` and `LAPACK`, `PCRE2` for `Regex`, the random numbers) run code in Julia that is in the binary, so the program needs no library file; the replaced `erfc` is polynomials as with `vector_math`. See [Libraries: `BigInt`, `BigFloat`, `Regex`, JLLs and libraries of your own](@ref).

**`limits`**, a `NamedTuple` of `split`, `dispatch` and `slot` (any of them), bounds how far a call on an abstract type or on `Any` is expanded: the most calls that one call is split into (64), the most subtypes of an abstract type that a call is made over without being asked (16), and the most types that a slot holds before it is given up (64). Larger limits make more of such code compile, with a larger binary and a longer compilation (see [Compiling: overrides, passes, and inference](@ref)).

What is done without an option: the code that runs only to stop with an error is optimized for size (see [Binary size](@ref)); and the collector, the finalizer hooks and the tables of characters are in the program only if it uses them.

For the time that the options take, and the kernels that they change, see `bench/README.md`: `bench/singlethreaded/run.jl` and `bench/multithreaded/run.jl` take the words `optimize`, `ffp_contract` and `reassoc` and make the table with and without them.

### CPU options

A program that is made for the machine that compiles it uses everything that its CPU has: its instructions (fused multiply-add, wider vectors) and the vector widths that the vectorizers choose by. `cpu` of [`compile_executable`](@ref) (and `compile_shlib`) says which CPU:

* `:auto` (the default): the host's own CPU, for an executable or a library for the host. For what is made to be taken to other machines (`output = :object` and `:llvmir`) and for any other target the generic CPU of the architecture, which every machine of it runs.
* `:native`: the host's own CPU for `output = :object` and `:llvmir` too.
* `:generic`: the generic CPU, for an executable that is to run on any machine of the architecture (the one that is made on a machine with AVX-512 does not run on one that has not). Where a program is not made for the host's own CPU, the libraries of the machine are not what it finds (`libraries` is `:replace` unless it is given).
* a name (`"skylake"`, `"apple-m2"`): that CPU.

The machine code is the CPU's, and the IR is made for the generic CPU for all but `:auto` and `:native` of a program for the host. For a triple that is not the host's, `cpu` is the CPU of the program (see [The CPU of a target](@ref)); a target that is made already (`cross_target(triple; cpu = ...)`, a `StaticTarget`) has its own, and `cpu` is an error with it.
