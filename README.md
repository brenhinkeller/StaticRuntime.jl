# StaticRuntime

[![Docs][docs-dev-img]][docs-dev-url]
[![CI][ci-img]][ci-url]
[![Coverage][codecov-img]][codecov-url]

This experimental package attempts to allow the compilation of as much generic Julia code as possible into a single binary, without requiring `libjulia`, using [StaticCompiler.jl](https://github.com/tshort/StaticCompiler.jl) (and in turn [GPUCompiler.jl](https://github.com/JuliaGPU/GPUCompiler.jl)), and to a lesser extent [StaticTools.jl](https://github.com/brenhinkeller/StaticTools.jl). 

The approach involves (1) liberal use of `@device_override` to avoid un-StaticCompiler-able code (as in StaticCompiler.jl, but defined again here so as to not pollute the default StaticCompiler method table), (2) custom compiler passes, GPUCompiler params and LLVM IR transformations, to improve inference and avoid some edge cases that cannot be overridden, and (3) a minimal runtime, including a small optional garbage collector (written in pure Julia), linkers, IO handling, and anything else we need to compile into the binary.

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

### A differential equation, plotted in the terminal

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

Big numbers and regular expressions are some of the Julia base features that currently rely on external libraries (GMP, MPFR, and PCRE2). These will continue to work in compiled Julia code, linking against the same libraries; `libraries = :bundle` copies those libraries next to the program, so that the folder can be moved:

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

A function of any library can be called with `ccall`; it is looked up when the program runs (here zlib's checksum, through its JLL):

```julia
using Zlib_jll
crc(s::String) = ccall((:crc32, Zlib_jll.libz), Culong, (Culong, Ptr{UInt8}, Cuint), 0, pointer(s), sizeof(s))

main(args::Vector{String}) = (println(crc(get(args, 1, "hello"))); 0)

compile_executable(main, (Vector{String},), "build", "crc")
```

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
* **Dynamic dispatch**: calls on `Any` and abstract types are closed over a list of registered types, so they compile (and are exact for abstract types with few concrete subtypes).
* **Libraries**: BLAS and LAPACK (through libblastrampoline), `BigInt`, `BigFloat`, `Regex`, SuiteSparse (sparse `\`, `lu`, `cholesky`, `qr`), **MPI** (MPI.jl programs run under `mpiexec`), any JLL or library of your own through `ccall`, with `libraries = :system` or `:bundle`; and `finalizer(f, x)` frees what they allocate.
* **Standard libraries**: `Base64`, `CRC32c`, `DelimitedFiles` (`readdlm` with the type of the elements), `Downloads` (`download`, through libcurl), `Future`, `Libdl`, `LinearAlgebra`, `Logging` (the default logger and `NullLogger`), `Mmap` (of files by their path), `Printf`, `Random`, `SHA`, `Serialization` (`serialize`, and `deserialize` over the types that the program has), `Statistics`, `StyledStrings`, `UUIDs` (including `uuid4()`), `Sockets` (client side of TCP, on macOS and Linux), and most of `Dates` and `SparseArrays`.
* **Packages**: code from other packages compiles like Base's. The standard libraries and these packages are a survey kept as tests (`test/packages`), with the cases that don't work listed in the manual: OrdinaryDiffEq.jl (SciML), UnicodePlots.jl, JuMP.jl with HiGHS, LsqFit.jl, Makie.jl and CairoMakie.jl, DataStructures.jl, Distributions.jl, Graphs.jl, NaNStatistics.jl, OrderedCollections.jl, Observables.jl, OptParse.jl, Parsers.jl, ProgressMeter.jl, StatsBase.jl, StaticArrays.jl and MPI.jl.

`test/` is the up-to-date list of what is checked, and `test/core/limitations.jl` of what is refused, and what happens then.

Code that we know can't work in a standalone binary is rejected when compiling, with an explanation (one can set `strict = false` to compile it anyway, though this is not recommended).

### How it works

* **An overlay method table** (`@device_override`) replaces the methods of Base that can't be compiled (they use tasks, locks, libuv, `inferencebarrier`, ...) with ones that can.
* **A runtime written for compiled programs** is linked into the code: allocation, exceptions, boxing, type tags and the like. Julia objects that the code uses as constants (strings, arrays, `Ref`s, types, symbols, non-`const` globals) are copied into the binary, with their type information, so no libjulia is needed.
* **A garbage collector** (conservative, non-moving, mark and sweep, written in Julia and compiled into the program) frees memory as Julia does, and runs the C finalizers of libraries (e.g., GMP's). It is only in the programs that need it (`gc = :auto`); `gc = true` and `gc = false` always and never include it. See the [manual](docs/src/runtime.md) for how it works and what it can't see.
* **A loader for libraries** looks functions up the first time that they are called (`dlopen`, `dlsym`), after the libraries that they need, and can find them in a `lib` folder next to the program.
* **Inference is helped along in some cases**: calls on abstract values are made over registered types, calls of functions that are not known (a closure taken out of a collection) over the closures that the program has, `@cfunction` callbacks are given a target that is compiled, tuples that have a `Union` as an element are favored for inlining, and keyword and context arguments propagate as constants so that code like `IOContext(io, :compact => true)` compiles.
* **Checks for silent wrong results**: what would differ from Julia is refused when compiling (for instance constant tables hashed by address), and numbers are never mistaken for addresses.

### Limitations

The main limits, which the manual has in full:

* **Dynamic behavior**: a value of an unregistered type aborts the program when it reaches a dispatch over registered types (compiling says what it did this way, with `JULIA_DEBUG=StaticRuntime`; `add_dispatch_candidates!` adds types). Not supported: types that are only known when the program runs and can't be listed, `eval`, threads (tasks run to completion, on one thread), and a tuple that has a `Union` as an element and is not removed by inlining (one that a function that is not inlined returns, or that is stored in a collection).
* **Libraries of Julia that are not libraries of their own**: `Markdown` (its parser needs Julia's), `TOML.parse`, `Unicode.normalize` (its tables are in libjulia's utf8proc).
* **Standard libraries**: Any not explicitly listed above may not work.
* **Libraries**: by default a program needs its libraries at the paths that they had when compiling (`libraries = :bundle` copies them next to the program; BLAS is not bundled yet). For WebAssembly, and for cross-compilation, `libraries = :replace` attempts to replace parts of Julia Base and stdlibs that call external libraries with pure Julia code.
* **Platforms**: macOS, Linux and Windows (MinGW-w64, x86-64) as hosts and as targets of `compile_executable`, and WebAssembly (`wasm64`, run with Node.js 24 or later) as a target. Windows and WebAssembly are generally more experimental than the other targets. The `target` keyword argument (e.g.,  `target = "x86_64-w64-mingw32"` or `target = cross_target(triple)`) allows you to specify a target system, which need not be the host (though not all combinations may be supported; see [Cross-compiling](docs/src/cross.md)). The package is developed on aarch64 Mac, and all three systems are tested in CI (Linux on both x86 and aarch64).
* **Memory**: the collector is conservative and the heap is not thread-safe (a library called from several threads needs a lock; on a stack that is not its thread's it frees nothing).
* **Runtime differences**: at most 256 nested `try` blocks, no stack overflow check (infinite recursion crashes), and uncaught exceptions exit with a short message and no backtrace.

See [Known Limitations](https://brenhinkeller.github.io/StaticRuntime.jl/dev/#Known-limitations) in the manual for the complete list and the reasons.

[docs-dev-img]: https://img.shields.io/badge/docs-dev-blue.svg
[docs-dev-url]: https://brenhinkeller.github.io/StaticRuntime.jl/dev/
[ci-img]: https://github.com/brenhinkeller/StaticRuntime.jl/workflows/CI/badge.svg
[ci-url]: https://github.com/brenhinkeller/StaticRuntime.jl/actions/workflows/CI.yml
[codecov-img]: http://codecov.io/github/brenhinkeller/StaticRuntime.jl/coverage.svg?branch=main
[codecov-url]: http://app.codecov.io/github/brenhinkeller/StaticRuntime.jl?branch=main
