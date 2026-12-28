# StaticRuntime

[![Docs][docs-dev-img]][docs-dev-url]
[![CI][ci-img]][ci-url]
[![Coverage][codecov-img]][codecov-url]

This experimental package attempts to allow the compilation of as much generic Julia code as possible into a single binary, without requiring `libjulia`, using [StaticCompiler.jl](https://github.com/tshort/StaticCompiler.jl) (and in turn [GPUCompiler.jl](https://github.com/JuliaGPU/GPUCompiler.jl)), and to a lesser extent [StaticTools.jl](https://github.com/brenhinkeller/StaticTools.jl). 

The approach involves (1) liberal use of `@override` to avoid un-StaticCompiler-able code (as in StaticCompiler.jl, but defined again here so as to not pollute the default StaticCompiler method table), (2) custom compiler passes, GPUCompiler params and LLVM IR transformations, to improve inference and avoid some edge cases that cannot be overridden, and (3) a minimal runtime, including a small optional garbage collector (written in pure Julia), linkers, IO handling, and anything else we need to compile into the binary.

The code and documentation in this package is (unlike StaticCompiler and StaticTools) almost entirely LLM-generated, 
specifically via Claude code, primarily running Sonnet 5.5. I'm not yet sure how far we'll be able to get, but it's worth a try.

Currently targets Julia 1.14

## Examples

Ordinary type-stable Julia code, including allocations,
becomes a small native executable that doesn't need Julia installed:

```julia
using StaticRuntime

# A sieve of Eratosthenes, with the limit from the command line
function main(args::Vector{String})
    n = length(args) > 0 ? parse(Int, args[1]) : 50
    sieve = fill(true, n)
    sieve[1] = false
    for i in 2:isqrt(n), j in i*i:i:n
        sieve[j] = false
    end
    primes = findall(sieve)
    println("The $(length(primes)) primes up to $n: ", primes)
    println("Their mean is ", sum(primes) / length(primes))
    return 0
end

compile_executable(main, (Vector{String},), "build", "primes"; small=true)
```

```
shell> ls -logh build
total 568
-rwxr-xr-x  1    115K Nov 12 11:04 primes
-rw-r--r--  1    168K Nov 12 11:04 primes.o

shell> ./build/primes 30
The 10 primes up to 30: [2, 3, 5, 7, 11, 13, 17, 19, 23, 29]
Their mean is 12.9
```

The entry point used in the example above is `main(args)`, though `main()` is also an option for a program with no arguments, as is a C-style `main(argc, argv)` (`(Int, Ptr{Ptr{UInt8}})`, which must return an integer); see [Entry points](docs/src/usage.md). 

Alternatively, a whole script can be compiled with `compile_script("script.jl", "build")`, which gives the program `ARGS` as in `julia script.jl` (see [Compiling scripts](docs/src/scripts.md)).

If not otherwise specified, the garbage collector will be included only if it is thought to be needed (`gc = :auto`, the default). This includes the GC for anything that allocates repeatedly in a loop or other cycle (not counting error paths), and excludes it otherwise. Alternatively, a program compiled with `gc = true` always has one, and with `gc = false` never does. Meanwhile, the `small = true` option attempts to make the file smaller where possible (no names of functions or segment of constants in the file). A small program is then a few tens of kilobytes, depending on architecture (see [Binary size](docs/src/runtime.md)).

### More advanced examples

Heterogeneous data, dictionaries of symbols, structs and matrices print as they do in Julia (here, through the static `IOContext` and `text/plain` machinery), and the garbage collector frees what the program no longer uses:

```julia
using LinearAlgebra

struct Sample; name::Symbol; values::Vector{Float64}; end

function main(args::Vector{String})
    samples = [Sample(:a, randn(1000)), Sample(:b, 2 .+ randn(1000))]
    stats = Dict(s.name => (sum(s.values) / length(s.values), maximum(s.values)) for s in samples)
    println(stats)                                  # Dict(:a => (0.0019, 2.88), :b => (1.98, 5.38))
    A = [s.values[i] for i in 1:3, s in samples]
    display(A' * A)                                 # a 2x2 Matrix{Float64}, through BLAS
    return 0
end

compile_executable(main, (Vector{String},), "build", "stats")
```

#### A differential equation, plotted in the terminal

Packages compile like Base does. Here the Lorenz system is solved with [OrdinaryDiffEq](https://github.com/SciML/OrdinaryDiffEq.jl) and the attractor plotted with [UnicodePlots](https://github.com/JuliaPlots/UnicodePlots.jl), with the parameter ρ from the command line:

```julia
using StaticRuntime
using SciMLBase, OrdinaryDiffEqTsit5, StaticArrays, UnicodePlots

lorenz(u, p, t) = SVector(p[1] * (u[2] - u[1]), u[1] * (p[2] - u[3]) - u[2], u[1] * u[2] - p[3] * u[3])

function main(args::Vector{String})
    ρ = length(args) > 0 ? parse(Float64, args[1]) : 28.0
    prob = ODEProblem{false, SciMLBase.FullSpecialize}(lorenz, SVector(1.0, 0.0, 0.0), (0.0, 30.0), SVector(10.0, ρ, 8 / 3))
    sol = solve(prob, Tsit5(); saveat = 0.01)
    x = [u[1] for u in sol.u]
    z = [u[3] for u in sol.u]
    println(lineplot(x, z; title = "Lorenz attractor, ρ = $ρ", xlabel = "x", ylabel = "z", width = 60, height = 20))
    println(length(sol.t), " points, ", sol.stats.naccept, " steps")
    return 0
end

compile_executable(main, (Vector{String},), "build", "lorenz"; small = true) # About 30s to compile
```

```
shell> tree --du -h build
[6.8M]  build
├── [3.0M]  lorenz
└── [3.7M]  lorenz.o

 6.8M used in 1 directory, 2 files

shell> time ./build/lorenz 28
        ⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀Lorenz attractor, ρ = 28.0⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀ 
        ┌────────────────────────────────────────────────────────────┐ 
     50 │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣀⡠⠤⠤⡀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⡠⠔⠒⠉⠀⠀⠀⠀⠈⢣│ 
        │⠀⠀⠀⠀⡠⠤⠤⠤⢄⣀⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡠⠔⠊⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸│ 
        │⠀⠀⠀⢠⠃⢠⡲⠮⠵⠶⢬⣕⡤⣀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣀⠤⠒⠉⢀⡠⢤⣔⣮⣭⣭⡉⠲⡀⠀⠀⠀⡸│ 
        │⠀⠀⠀⢸⠀⣷⠁⡴⢚⣿⣶⣶⣽⣷⠯⣖⡤⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⣀⠤⠒⠁⢀⣠⣶⡷⢟⣛⠭⣉⡉⠑⣵⡀⡇⠀⠀⢀⠇│ 
        │⠀⠀⠀⠈⡆⣿⠀⣧⡿⣕⢮⣻⣿⣿⣿⣷⣯⣟⢵⣢⢄⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⢀⡠⠔⠉⠀⡠⣔⡭⣗⣭⣵⣿⠯⠿⡭⡱⣱⠀⣿⢣⠃⠀⠀⡸⠀│ 
        │⠀⠀⠀⠀⢱⠸⡇⢇⣧⣿⣷⡱⣶⣿⣿⣿⣿⣿⣿⣷⣷⢯⣦⢄⠀⠀⠀⠀⠀⠀⡇⢀⡠⠔⠊⠁⢀⡠⡲⡽⣚⣽⣺⣿⡿⠷⠛⠻⡕⣼⡇⣿⢰⡿⡎⠀⠀⢠⠃⠀│ 
        │⠀⠀⠀⠀⠀⢇⢻⡜⣽⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣷⣷⡮⣷⢯⣒⢄⣀⡠⠔⡏⠁⠀⠀⡠⣴⡵⢞⣽⡽⣿⡽⠋⠁⠀⠀⠀⠀⣷⣻⣻⠇⣾⢹⠀⠀⢀⠏⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⢇⢻⡱⣻⣿⣿⣿⣿⣿⣿⡿⢿⣿⣿⣿⣷⣿⣿⢷⢞⡻⣬⠑⢄⡇⣀⢔⣾⠾⣃⢮⣿⢮⠞⠁⠀⠀⠀⠀⠀⠀⣰⢯⣿⠟⣼⢣⠃⠀⢀⠎⠀⠀⠀│ 
   z    │⠀⠀⠀⠀⠀⠀⠈⢎⢳⡱⣿⡿⣯⣿⣿⣿⣷⣤⣹⣿⣿⣿⣿⡪⣗⢷⣵⣄⠫⡢⣏⣶⡟⡡⡪⣷⣫⠞⠁⠀⠀⠀⠀⠀⠀⠀⣰⣯⣫⢏⣾⣣⠃⠀⢀⠎⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠈⢣⠻⣜⢿⢿⣯⣿⡻⣿⣿⣿⣿⣿⣿⣿⡷⣽⡧⣻⣿⠻⣜⡿⡣⡸⣝⣼⡱⡝⠀⠀⠀⠀⠀⠀⠀⣠⣞⣿⢽⢣⡾⡟⠀⠀⢀⠎⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠱⡙⢮⡱⣿⣾⣿⣽⣟⡿⣿⣿⣿⣟⣇⡏⣾⡗⣟⣿⡽⡇⡼⣝⣜⡏⡗⣇⡀⠀⠀⢀⣀⣔⣝⡵⣻⠕⣱⢟⠎⠀⠀⢠⠃⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢢⡳⣪⠻⡻⣟⣿⣾⢯⣶⣾⣭⡺⡴⡝⣜⡿⣿⡇⣷⡇⡏⢯⢧⡱⢌⣚⠭⣝⣳⣭⣞⣞⠏⣡⠞⡕⠁⠀⠀⡠⠃⠀⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠑⢜⠵⣌⠺⢟⡾⣿⣭⣵⠮⢭⣚⣕⢝⡟⣼⢳⣿⣧⣇⠘⢿⡿⢭⣶⡻⢭⡵⠝⢉⣤⠞⡣⠊⠀⠀⠀⡔⠁⠀⠀⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠱⢌⠫⢦⢌⠓⠯⢽⣛⣛⣩⠵⠋⢠⡿⣸⡟⡞⣿⣦⡀⠉⠉⠉⢉⡡⣤⡾⢛⡡⠊⠀⠀⠀⡠⠊⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠑⠢⡉⠻⠶⣢⡤⣀⣀⠤⣔⡷⠁⡇⡇⠱⣈⠙⠻⠿⠿⠟⠛⣋⠥⠒⠁⠀⠀⠀⡠⠚⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⠑⠢⢄⣈⠉⠉⠉⠀⣀⡜⠁⡇⠀⠈⠑⠒⠒⠒⠚⠉⠀⠀⠀⠀⠀⡠⠊⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠉⠉⠉⠁⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⡠⠊⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀│ 
        │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⣀⠤⠊⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀│ 
      0 │⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇⣀⣀⣀⠤⠴⠒⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀│ 
        └────────────────────────────────────────────────────────────┘ 
        ⠀-20⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀20⠀ 
        ⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀x⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀ 
3001 points, 358 steps

real    0m0.004s
user    0m0.001s
sys     0m0.001s
```

This takes about 30 seconds to compile, and makes a 3 MB program that needs only the C standard library, runs in a few milliseconds, and prints exactly what it would in Julia.

### External libraries

Some Julia code, including both in Base itself and in packages, relies upon C libraries.
For example: GMP and MPFR (`BigInt` and `BigFloat`), PCRE2 (`Regex`), BLAS and LAPACK (linear algebra), SuiteSparse (sparse factorizations), libdSFMT (`MersenneTwister`) and utf8proc (`Unicode.normalize`), as well as any library that a package calls through its JLL, or that you `ccall` yourself. 

The `libraries` keyword determines what a compiled program does with such external libraries:

* `libraries = :system` (the default for native compilation): the library is opened when the program runs, at the path that it had when compiling (a JLL in `~/.julia/artifacts`, say). Nothing is copied, but the compiled program needs that library to stay at that path.
* `libraries = :bundle`: the libraries that the program needs (and their dependencies, if any) are copied into a `lib` folder next to the compiled binary, which it looks in first, so that the folder can be moved to another machine of the same kind (posix-only).
* `libraries = :replace`: attempt to replace external library calls with pure Julia replacements; what cannot be replaced  is bundled, as with `:bundle`. There are currently replacements for PCRE2 (`Regex`, with `using Automa`), BLAS and LAPACK (most of what `LinearAlgebra` uses), libdSFMT, the factorizations of square sparse matrices (with `using PureKLU`; KLU's, not UMFPACK's). `BigInt` and `BigFloat` still need GMP and MPFR. **This is the default for a target that can't load the host machine's libraries**: cross-compilation to any system or architecture other than the host's, including compilation to WebAssembly.
* `libraries = :error`: no library calls are allowed, and compiling says which functions of which libraries are called, and from where, so this is also how to find what pulls one in. The C library and `libm` are not counted.

Let us consider some concrete examples. 
Here, a C library is linked explicitly, with `ccall`. 
Compiling with `libraries=:system` (the default), this library is looked up when the program runs at the same path it had when compiling (here zlib's checksum, through its JLL):

```julia
using Zlib_jll
crc(s::String) = ccall((:crc32, Zlib_jll.libz), Culong, (Culong, Ptr{UInt8}, Cuint), 0, pointer(s), sizeof(s))

main(args::Vector{String}) = (println(crc(get(args, 1, "hello"))); 0)

compile_executable(main, (Vector{String},), "build", "crc")
```

```
shell> ls -lh build/crc
-rwxr-xr-x  1 user  wheel    56K Dec 21 11:53 build/crc

shell> ./build/crc
907060870

shell> ./build/crc "hello world"
222957957
```

With `:bundle`, libraries are copied to a folder next to the compiled executable.
Here is an example using big numbers, wherein the compiled binary links against the same libraries as Julia does, 
but as a potentially relocatable bundle:

```julia
function bignums(args::Vector{String})
    n = length(args) > 0 ? parse(Int, args[1]) : 1
    println("$(n)! = ", factorial(big(n)))                      # BigInt (GMP)
    println("sqrt($n) = ", sqrt(big(n)))                        # BigFloat (MPFR), 256 bits
    return 0
end

compile_executable(bignums, (Vector{String},), "build"; libraries = :bundle)
```

```
shell> tree --du -h build
[1.5M]  build
├── [207K]  bignums
├── [266K]  bignums.o
└── [1016K]  lib
    ├── [490K]  libgmp.10.dylib
    └── [526K]  libmpfr.6.dylib

 1.5M used in 2 directories, 4 files

shell> ./build/bignums 42
42! = 1405006117752879898543142606244511569936384000000000
sqrt(42) = 6.480740698407860230965967436087996657705204307058346549711354397809617377844025
```

With `:replace`, the linear algebra of a program is written in Julia, and the program has no BLAS or LAPACK to load (here `\` and `det` of a dense matrix, which are LAPACK's `getrf` and `getrs`):

```julia
using StaticRuntime, LinearAlgebra

function replaced(args::Vector{String})
    n = length(args) > 0 ? parse(Int, args[1]) : 3
    A = [i == j ? 4.0 : 1 / (i + j) for i in 1:n, j in 1:n]
    println("A \\ ones = ", A \ ones(n))                         # LAPACK (getrf, getrs)
    println("det(A) = ", det(A))
    return 0
end

compile_executable(replaced, (Vector{String},), "build"; libraries = :replace)
```

```
shell> ls -lh build
-rwxr-xr-x  1 user  wheel   204K Dec 21 12:17 replaced
-rw-r--r--  1 user  wheel   258K Dec 21 12:17 replaced.o

shell> otool -L build/replaced
build/replaced:
	/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1319.100.3)

shell> ./build/replaced
A \ ones = [0.21753046903853257, 0.22060375301173032, 0.2253741580345052]
det(A) = 63.17888888888889

shell> ./build/replaced 5
A \ ones = [0.19944811055030157, 0.2057648862949048, 0.21254441773313493, 0.2177061991303314, 0.22165150864685293]
det(A) = 1001.8206312239942
```

The replacements follow the libraries, but are not them: Julia with OpenBLAS gives `0.22165150864685296` and `1001.820631223994` for the last values of the second run, as the sums are in another order. Likewise a regular expression has to be known when compiling (a literal, or `regexes = [...]`; `using Automa`), a sparse `lu` is KLU's (`using PureKLU`), and so on. [The manual](docs/src/support.md) says what each one does differently.

### Cross-compilation

The `target` keyword makes a program for another system or architecture than the host's, from any host. 
This can be specified as a _target triple_ (e.g., `"aarch64-unknown-linux-gnu"`, `"x86_64-w64-mingw32"`, `"x86_64-apple-macosx11.0.0"`, `"wasm64-unknown-unknown"`) or as `cross_target(triple; ...)`. 
Everything up to the last step is done on the host (inference, code generation, the objects that the program has as constants, the runtime of this package), so the target has to be 64-bit and little-endian (x86-64, AArch64 and `wasm64`); 
what is the system's (the names of the C library, the standard streams, `setjmp`, the flags of `open`, `struct stat`, the clock, the stack of the collector) is chosen by the target. Then, what the target needs:

* **A code generator for the target architecture**: Julia's own LLVM has the host's (and WebAssembly's). For another architecture, a compatible `llc` (same major LLVM version as Julia's LLVM) must be given with `cross_target(triple; llc = ...)` or `STATIC_RUNTIME_CROSS_LLC` (an x86-64 one for an Apple Silicon Mac can come from `LLVM_full_jll`; see [Cross-compiling](docs/src/cross.md)).
* **Linux** needs the C library to link against: `sysroot = :glibc` is the artifact of `Glibc_jll` for the architecture (`using Glibc_jll`), fetched for any host, and the program is linked with the `lld` that Julia has. A program needs the glibc that it was linked with or a newer one (2.34 for the default; pin an older `Glibc_jll`, down to 2.17, for older systems).
* **macOS** from another host needs an SDK (`sysroot = "/path/MacOSX11.3.sdk"`, or `SDKROOT`); on a Mac, Xcode's is used.
* **Windows** (`x86_64-w64-mingw32`) is linked by `lld` with the libraries of `Mingw_jll`, fetched for any host, and needs only the system's DLLs.

Libraries that the program would load are the host's, which would not generally work on a cross-target, so `libraries` defaults to `:replace` for cross-compilation unless otherwise specified.

```julia
using StaticRuntime, Glibc_jll, Mingw_jll   # (the sysroots of Linux and of Windows), and `main` is the sieve above

compile_executable(main, (Vector{String},), "build", "primes_linux";   target = cross_target("aarch64-unknown-linux-gnu"; sysroot = :glibc), small = true)
compile_executable(main, (Vector{String},), "build", "primes_windows"; target = "x86_64-w64-mingw32", small = true)
```

```
shell> ls -lh build
-rwxr-xr-x  1 user  wheel    56K Dec 21 11:51 primes_linux
-rwxr-xr-x  1 user  wheel    67K Dec 21 11:52 primes_windows.exe

shell> file build/primes_linux build/primes_windows.exe
build/primes_linux:        ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), dynamically linked, interpreter /lib/ld-linux-aarch64.so.1, for GNU/Linux 3.7.0, stripped
build/primes_windows.exe:  PE32+ executable (console) x86-64, for MS Windows
```

For some cross-compilation tasks, or debugging, you may also consider `output = :object` and `output = :llvmir`, which give the object file or the IR for the target, to link somewhere else.

For more information, see  [Cross-compiling](docs/src/cross.md) in the docs and `test/cross` for cross-compilation CI.

### Compiling to WebAssembly

`target = "wasm64-unknown-unknown"` makes a program for WebAssembly with 64-bit memory (`memory64`). 
Julia's own LLVM and `lld` make it, so nothing else needs to be installed, and `libraries` is `:replace`, as there are no libraries to load. `compile_executable` writes `name.wasm` and, next to it, the JavaScript that runs it: `name.mjs` for Node.js 24 or later, and `name.browser.mjs` for a page (Firefox 134 and Chrome 133 or later, which have `memory64`). The JavaScript host emulates the functions of the C library that the program may call (the heap, the clock, the standard streams, and files, which are those of the machine in Node.js, and in memory in a browser). 
For example:

```julia
compile_executable(main, (Vector{String},), "build", "primes"; target = "wasm64-unknown-unknown", small = true)
```

```
shell> ls -lh build
-rw-r--r--  1 user  wheel    51K Dec 21 11:49 primes.browser.mjs
-rw-r--r--  1 user  wheel    39K Dec 21 11:49 primes.mjs
-rwxr-xr-x  1 user  wheel    56K Dec 21 11:49 primes.wasm

shell> node build/primes.mjs 30
The 10 primes up to 30: [2, 3, 5, 7, 11, 13, 17, 19, 23, 29]
```

`optimize = true` runs `wasm-opt` of Binaryen over the module afterwards, which optimizes the module (and, as for any target, the optimizer of LLVM once more on the whole program: `optimize = :wasm` is `wasm-opt` alone, see [Options that change speed and size](docs/src/performance.md)). In a page, the program belongs in a Web Worker, and `run('primes.wasm', { args, files, stdout })` of `primes.browser.mjs` gives it the files that it may open and what to do with its output. Programs that use processes or `Mmap` are refused when compiling, with a list of what they need. See [Cross-compiling](docs/src/cross.md) for the memory, the collector, and the browser host.

Regular expressions, linear algebra (most of BLAS and LAPACK, `lu`, `qr`, `svd`, the eigenproblems, ...), sparse factorizations (with `using PureKLU`), and `MersenneTwister` are written in Julia for WebAssembly (see `libraries=:replace` above). Big numbers (`BigInt`, `BigFloat`) and the packages that need a native library are not available there.

### Compiling to Cosmopolitan

A program can also be compiled to a single [Cosmopolitan](https://justine.lol/cosmopolitan/) binary that runs on Linux, macOS, Windows and the BSDs, on x86-64 and AArch64, with `target = cosmopolitan_targets()` (see [Cross-compiling](docs/src/cross.md)). The program is made for each architecture, linked statically with the C library of Cosmopolitan, and merged into one `.com` file; the tools of `cosmocc` are found on the `PATH` (or `COSMOCC`), or downloaded as an Artifact if not provided. 

Like any other target that is not the host's, a Cosmopolitan target defaults to `libraries=:replace`, 
so in the following example the sparse `\` is replaced with an implementation from the PureKLU package:

```julia
using PureKLU, SparseArrays, LinearAlgebra, Random

function solve(args::Vector{String})   # not `main`: cosmopolitan has its own, and the file is named for the entry point
    A = sprand(MersenneTwister(1), 200, 200, 0.02) + 10I
    println(sum(A \ ones(200)))
    return 0
end

compile_executable(solve, (Vector{String},), "build"; target = cosmopolitan_targets(flags = `-mtiny -s`))
```

```
shell> ls -lh build
-rwxr-xr-x  1 user  wheel   344K Dec 21 11:25 solve.com

shell> ./build/solve.com
16.739284072984287
```

This is the file for AArch64, made with `archs = ("aarch64",)` and run on macOS; a fully cosmopolitan binary would require an x86-64 `llc` as well, as above.
Note that the same code in Julia and not compiled gives 16.739284072984283, due to the difference in sparse solver implementation. 

### Compiling to Shared Libraries

Functions can also be compiled to a library, with `compile_shlib`, rather than to a program. For WebAssembly the library comes with the JavaScript to call it from a web page or Node.js (see [A library for a page](docs/src/cross.md)):

```julia
total(x::Ptr{Float64}, n::Int) = (s = 0.0; for i in 1:n; s += unsafe_load(x, i); end; s)
compile_shlib([(total, (Ptr{Float64}, Int))], "build", "stats"; target = "wasm64-unknown-unknown")
```

```js
import { load } from './stats.browser.mjs';
const stats = await load('stats.wasm');
stats.total(new Float64Array([1, 2, 3.5]), 3);          // 6.5
```

## Status

What compiles to a standalone binary (the arguments of the command line included), and is checked against Julia in the tests:

* **The language and Base**: allocating code (`Vector`, `Dict` including mixed key and value types, `Set`, `String`, `Symbol` including `Symbol(string)` made at run time, structs, tuples, fields of a `Union{Node,Nothing}`), closures (also stored in collections and called through them), `@cfunction` callbacks (`qsort`, `bsearch`, ...), `try`/`catch`/`finally`, non-`const` global variables, `deepcopy`, `IdDict`, `rand` and `RandomDevice`, files and the standard input, logging (`@warn` and friends), splatting arrays into vector literals, `print`, `string`, `max`, `+` and the like, tasks that run to completion (`@async`, `Channel`, `wait`, `fetch`), `atexit`, and finalizers.
* **Printing**: `print`, `println`, `show`, `display` and `text/plain` of numbers, strings, symbols, containers, structs, tuples and matrices, with `IOContext` properties known when compiling; `printf` and `@printf(STDOUT, ...)`.
* **Filesystem**: `stat`, `mkdir`, `rm`, `readdir`, `cp`, `mv`, and temporary files.
* **Dynamic dispatch**: Limited support; calls on `Any` and abstract types are closed over a list of registered types, so they compile (and are exact for abstract types with few concrete subtypes).
* **Libraries**: BLAS and LAPACK (through libblastrampoline), `BigInt`, `BigFloat`, `Regex`, SuiteSparse (sparse `\`, `lu`, `cholesky`, `qr`), **MPI** (MPI.jl programs run under `mpiexec`), any JLL or library of your own through `ccall`, with `libraries = :system` or `:bundle`; and `finalizer(f, x)` frees what they allocate.
* **Standard libraries**: `Base64`, `CRC32c`, `DelimitedFiles` (must specify element types for `readdlm`), `Downloads` (`download`, through libcurl), `Future`, `Libdl`, `LinearAlgebra`, `Logging` (the default logger and `NullLogger`), `Mmap`, `Printf`, `Random`, `SHA`, `Serialization` (`serialize`, and `deserialize` over the types that the program has), `Sockets` (client side of TCP, on macOS and Linux), `Statistics`, `StyledStrings`, `Unicode`, `UUIDs` (including `uuid4()`), and most of `Dates` and `SparseArrays`.
* **Packages**: code from other packages compiles like Base's. The standard libraries and these packages are a survey kept as tests (`test/packages`), with the cases that don't work listed in the manual: OrdinaryDiffEq.jl (SciML), Enzyme.jl, UnicodePlots.jl, JuMP.jl with HiGHS, LsqFit.jl, Makie.jl and CairoMakie.jl, DataStructures.jl, Distributions.jl, Graphs.jl, NaNStatistics.jl, OrderedCollections.jl, Observables.jl, OptParse.jl, Parsers.jl, ProgressMeter.jl, StatsBase.jl, StaticArrays.jl and MPI.jl.

`test/` is the up-to-date list of what is checked, and `test/core/limitations.jl` of what is refused, and what happens then.

Code that we know can't work in a standalone binary is rejected when compiling, with an explanation (one can set `allow_unsafe = true` to compile it anyway, though this is not recommended).

### How it works

* **An overlay method table** (`@override`) replaces the methods of Base that can't be compiled (they use tasks, locks, libuv, `inferencebarrier`, ...) with ones that can.
* **A runtime written for compiled programs** is linked into the code: allocation, exceptions, boxing, type tags and the like. Julia objects that the code uses as constants (strings, arrays, `Ref`s, types, symbols, non-`const` globals) are copied into the binary, with their type information, so no libjulia is needed.
* **A garbage collector** (conservative, non-moving, mark and sweep, written in Julia and compiled into the program) frees memory as Julia does, and runs the C finalizers of libraries (e.g., GMP's). It is only in the programs that need it (`gc = :auto`); `gc = true` and `gc = false` always and never include it. See the [manual](docs/src/runtime.md) for how it works and what it can't see.
* **A loader for libraries** looks functions up the first time that they are called (`dlopen`, `dlsym`), after the libraries that they need, and can find them in a `lib` folder next to the program.
* **Inference is helped along in some cases**: calls on abstract values are made over registered types, calls of functions that are not known (a closure taken out of a collection) over the closures that the program has, `@cfunction` callbacks are given a target that is compiled, tuples that have a `Union` as an element are favored for inlining, and keyword and context arguments propagate as constants so that code like `IOContext(io, :compact => true)` compiles.
* **Checks for silent wrong results**: what would differ from Julia is refused when compiling (for instance constant tables hashed by address), and numbers are never mistaken for addresses.

### Limitations

The main limits, which the manual has in full:

* **Dynamic behavior**: a value of an unregistered type aborts the program when it reaches a dispatch over registered types (compiling says what it did this way, with `JULIA_DEBUG=StaticRuntime`; `add_dispatch_candidates!` adds types). Not supported: types that are only known when the program runs and can't be listed, `eval`, threads (tasks run to completion, on one thread), and a tuple that has a `Union` as an element and is not removed by inlining (one that a function that is not inlined returns, or that is stored in a collection).
* **Libraries of Julia that are not libraries of their own**: `Markdown` (its parser needs Julia's) and `TOML.parse`.
* **Standard libraries**: Any not explicitly listed above may not work.
* **Libraries**: by default a program needs its libraries at the paths that they had when compiling (`libraries = :bundle` copies them, BLAS included, next to the program; not yet on Windows). `libraries = :replace`, the default for WebAssembly and for any system or architecture other than the host's, replaces what has a replacement in Julia (PCRE2, BLAS and LAPACK for most of what `LinearAlgebra` uses, libdSFMT, and the factorizations of square sparse matrices with PureKLU); `BigInt` and `BigFloat` (GMP and MPFR), the QR of a sparse matrix and other libraries still need to be loaded, and are not available where that can't be done. A replacement gives the results of the library up to the last digits (another order of sums, KLU's factorization and not UMFPACK's).
* **Platforms**: macOS, Linux and Windows (MinGW-w64, x86-64) as hosts and as targets of `compile_executable`, WebAssembly (`wasm64`, run with Node.js 24 or later, or in a browser that has `memory64`) and Cosmopolitan (one file for Linux, macOS, Windows and the BSDs, on x86-64 and AArch64) as targets. Windows, WebAssembly and Cosmopolitan are generally more experimental than the other targets (x86-64 Cosmopolitan has not been run). The `target` keyword argument (e.g.,  `target = "x86_64-w64-mingw32"` or `target = cross_target(triple)`) allows you to specify a target system, which need not be the host (though not all combinations may be supported, and a target of another architecture than the host's needs an `llc` for it; see [Cross-compiling](docs/src/cross.md)). Shared libraries (`compile_shlib`) are made for macOS, Linux and WebAssembly. The package is developed on aarch64 Mac, and all three systems are tested in CI (Linux on both x86 and aarch64).
* **Memory**: the collector is conservative and the heap is thread-safe for the threads of a program (`nthreads >= 2`) but not for a library, which needs a lock if several threads call it (on a stack that is not its thread's it frees nothing).
* **Runtime differences**: at most 256 nested `try` blocks, no stack overflow check (infinite recursion crashes), and uncaught exceptions exit with a short message and no backtrace.

See [Known Limitations](https://brenhinkeller.github.io/StaticRuntime.jl/dev/#Known-limitations) in the manual for the complete list and the reasons.

[docs-dev-img]: https://img.shields.io/badge/docs-dev-blue.svg
[docs-dev-url]: https://brenhinkeller.github.io/StaticRuntime.jl/dev/
[ci-img]: https://github.com/brenhinkeller/StaticRuntime.jl/workflows/CI/badge.svg
[ci-url]: https://github.com/brenhinkeller/StaticRuntime.jl/actions/workflows/CI.yml
[codecov-img]: http://codecov.io/github/brenhinkeller/StaticRuntime.jl/coverage.svg?branch=main
[codecov-url]: http://app.codecov.io/github/brenhinkeller/StaticRuntime.jl?branch=main
