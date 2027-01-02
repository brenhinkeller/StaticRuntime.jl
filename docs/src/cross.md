# Cross-compiling

`compile_executable` can make a program for another architecture than the one that compiles it:

```julia
using StaticRuntime
compile_executable(main, (Vector{String},), "build", "hello"; target = "x86_64-apple-macosx11.0.0")
```

`target` is a triple, or [`cross_target`](@ref)`(triple; ...)`, which also says how the machine code is made and how it is linked. It is a `CrossTarget{System}` (`System` is `MacOS`, `Linux`, `Windows` or `WebAssembly`, which is what the code that differs between systems chooses by), with the triple and the architecture, and the `StaticTarget` of StaticCompiler.jl in `target.static`: made for by retargeting (`target.static.machine` has the triple, the CPU and the features, and `target.static.llc` the `llc` if one is given), with the toolchain that links it (`target.static.toolchain`: the `lld` of Julia for Linux and WebAssembly, `clang` with the SDK for macOS). What is missing for the link (the SDK, the C library) is said when the program is linked, so `output = :llvmir` and `output = :object` need neither. A triple that is the architecture and the system of the host is the host's, and nothing is different.

## The CPU of a target

A program for another target is made for the generic CPU of its architecture, which every machine of it runs. To tune it, give the CPU with the triple, `compile_executable(...; target = "x86_64-unknown-linux-gnu", cpu = "skylake")`, or make the target with `cross_target(triple; cpu = "skylake", features = "+avx2")` (which also has the features) and pass that as `target`. A target that is made already (a `cross_target` or a `StaticTarget`) has its CPU, and `cpu` is an error with it (see [The CPU of a target](@ref)); `cpu = :native` is the CPU of the host, for a triple of the same architecture. The machine code is made for that CPU and the IR for the generic one, so the vector widths that the vectorizers choose are the generic ones. A program that is made for a CPU runs only on machines that have it.

## How it is made

Everything up to the last step is the host's: Julia's inference and code generation, the objects that the program has as constants, and the runtime of this package, which is linked in as LLVM IR. The layout of Julia's objects is the host's, so the target has to be 64-bit and little-endian (x86-64, AArch64, and  `wasm64`); `wasm32` is not feasible.
That IR is then made for the target, by [StaticCompiler.jl](https://github.com/tshort/StaticCompiler.jl) (the target is a `StaticTarget(triple; retarget = ...)`, see its documentation): the IR gets the triple of the target and no data layout (the code generator has the target's) and loses the host's CPU and features, and IR that has the intrinsics of another architecture is refused. The `main` that calls the entry point, and the builtins that the link has not (`__udivti3` and the other functions that a C runtime library has: `i128` division on Linux, the conversions of `Float16` on x86-64 and WebAssembly), are added to it. This package then changes what is the system's: the names of its C library, the standard streams, `setjmp` and the top of the stack on WebAssembly (`finalize_cross_module!`, with LLVM and not text). The machine code is made, and the program is linked by a toolchain of StaticCompiler: `LLDToolchain` with the `lld` that Julia has for Linux and WebAssembly, and the system's `clang` with the SDK for macOS (`StaticCompiler.link`).

The machine code is made as it is for the host: by the code generator alone, without optimizing the IR again, which Julia has done (making it with `clang -O2` changes what some programs do). It is made

* by Julia's own LLVM, in this process, if it has the code generator for the triple (Julia's has the host's architecture, and WebAssembly);
* otherwise by `llc` of an LLVM of **the same version as Julia's** (`Base.libllvm_version`), which has the code generator. Give it with `cross_target(triple; llc = ...)`, or with the environment variable `STATIC_RUNTIME_CROSS_LLC` (or `STATIC_RUNTIME_CROSS_CLANG`, whose neighbor `llc` is used).

On an Apple Silicon Mac, an `llc` for x86-64 can come from the `x86_64-apple-darwin` build of `LLVM_full_jll`, which runs with Rosetta (its artifact is about 2 GB):

```julia
using LLVM_full_jll, Pkg.Artifacts, Base.BinaryPlatforms
toml = joinpath(dirname(dirname(pathof(LLVM_full_jll))), "Artifacts.toml")
meta = artifact_meta("LLVM_full", toml; platform = Platform("x86_64", "macos"))
ensure_artifact_installed("LLVM_full", meta, toml; platform = Platform("x86_64", "macos"))
ENV["STATIC_RUNTIME_CROSS_CLANG"] = joinpath(artifact_path(Base.SHA1(meta["git-tree-sha1"])), "tools", "clang")
```

On an x86-64 Windows or Linux host there is no such `llc` from a JLL for AArch64: Julia's LLVM has the host's architecture (and WebAssembly), and every `LLVM_full_jll` build has only its own architecture as well, so a program for AArch64 needs an `llc` from elsewhere. The stock release of llvm-project of the same version as Julia's LLVM has all the targets in one file (the `llc` is about 66 MB), and accepts the IR of Julia's LLVM (reported to work with 23.1.4, which is Julia 1.14's): download that release for the host, and point the environment variable at it, with `STATIC_RUNTIME_CROSS_LLC` (the `llc` itself; a `clang` next to it is `STATIC_RUNTIME_CROSS_CLANG`):

```julia
ENV["STATIC_RUNTIME_CROSS_LLC"] = "/path/to/llvm-project-23.1.4/bin/llc"
```

It has to be of the same major version as Julia's LLVM (`Base.libllvm_version`), as the IR of another version is not read, and it has to have the code generator for the architecture (`llc --version` lists them): both are checked, and a message says which is wrong.

## Linux

A program for Linux needs the C library of the target to link against. `sysroot` is a directory with the `lib` of a glibc (`crt1.o`, `libc.so`, `libm.so`, ...), and the program is linked with the `lld` that Julia has, so nothing but the C library has to be found. The `Glibc_jll` artifact for the platform is one, and can be fetched for any host:

```julia
using StaticRuntime, Glibc_jll, Pkg # (the extension of StaticCompiler that fetches the glibc of the platform, for any host)
compile_executable(main, (Vector{String},), "build", "hello"; target = cross_target("aarch64-unknown-linux-gnu"; sysroot = :glibc))
```

`sysroot = :glibc` is the `Glibc_jll` artifact for the architecture of the triple (`StaticCompiler.glibc_sysroot(triple)` is the directory). Another glibc is given as the directory: `sysroot = "/path/to/root"`.

### Which glibc, and where the program runs

The glibc that a program is linked with is the **oldest that it runs on**, and it is the version of the `Glibc_jll` of the environment, which is 2.35 unless it is pinned: a program made with it needs glibc 2.34 or newer, and does not run on Ubuntu 20.04, Debian 11, RHEL 8 or Amazon Linux 2. To make programs that run on older systems, pin an older one, with `Pkg.add(name = "Glibc_jll", version = "2.17")` or in `[compat]`:

| `Glibc_jll` | architectures | programs need |
|:------------|:--------------|:--------------|
| 2.17.1 | x86_64, i686, powerpc64le | glibc 2.17 (CentOS 7, Ubuntu 14.04, ...) |
| 2.19.1 | also aarch64, armv7l, armv6l | glibc 2.17 |
| 2.35.0 (the default) | all of them | glibc 2.34 (Ubuntu 22.04, Debian 12, ...) |

`StaticCompiler.glibc_version(sysroot)` says which a directory has. What a newer glibc has cannot be linked with an older one: `Process` needs 2.29 (`posix_spawn_file_actions_addchdir_np`), so a program that uses it is made with 2.35 (the link fails with that function as an undefined symbol, and says so). The programs of `test/cross/programs.jl` but that one all link with 2.19.1 for aarch64, and then need only glibc 2.17.
The code of this package that differs between the systems (the flags of `open`, `struct stat`, `readdir`, the clock, the stack of the collector, the names of the standard streams and of `sigsetjmp`) is chosen by the target when the program is compiled, so a program that uses files, directories, processes, the collector and the clock is made for Linux as it is for macOS. The program links against glibc's own functions; a symbol that Linux does not have is refused when compiling (and `Mmap`, whose flags are chosen by the host's Julia, is not available for another system).

`output = :object` and `output = :llvmir` give the object file and the IR for the target instead of the executable, which is what to use to link somewhere else.

## macOS

On a Mac host, a program for macOS is linked by Apple's `clang` and linker, with the SDK of Xcode (`sysroot` gives another). On any other host it is linked by `lld` (`StaticCompiler.LLDToolchain(:darwin)`), which needs an SDK of macOS: the directory is `sysroot = "/path/MacOSX11.3.sdk"`, or the environment variable `SDKROOT`. An SDK is Apple's, and has to be provided (e.g. [phracker/MacOSX-SDKs](https://github.com/phracker/MacOSX-SDKs)). **What has been checked:** on a Mac, `lld` with the SDK of Xcode and with the downloaded 11.3 one: a program that `lld` links is signed (ad hoc) as the arm64 system asks, and behaves as the one that Apple's linker makes (a program of this package that prints, uses math and catches an exception was run both ways, with the same output and a size that differs by less than 1%). And **from Linux**, x86-64 and AArch64 hosts with the downloaded SDK (the workflow of `test/cross/matrix/matrix.jl`, in StaticCompiler.jl): the programs that were made there ran on macOS, on Apple Silicon (an x86-64 one with Rosetta) and on Intel. Those were programs of StaticCompiler.jl; programs of this package for macOS from Linux have not been tried. And **from Windows** (x86-64, the same workflow, which extracts the SDK with real symbolic links: `MSYS=winsymlinks:nativestrict`): the program for x86-64 macOS is made and linked there, the same as on Linux, and it ran on macOS, on Intel and on Apple Silicon (with Rosetta). Those too were programs of StaticCompiler.jl: programs of this package for macOS from Windows have not been tried.

The code generator for the architecture has to be there too: Julia's LLVM has the host's. A program for x86-64 macOS from an Apple Silicon Mac needs the `llc` above, and a program for AArch64 macOS from an x86-64 host needs an `llc` that has AArch64 (see `STATIC_RUNTIME_CROSS_LLC`).

## Windows

`target = "x86_64-w64-mingw32"` makes a program for 64-bit Windows, from any host, and on Windows itself (where the programs that are made without a `target` are made this way too). The program is linked by the `lld` that Julia has, with the libraries of
MinGW-w64 (`Mingw_jll`, fetched for any host, when the program is linked: IR and objects need none) and the C library of Windows that they link with, `msvcrt`; it is an `.exe` that needs no DLL but the system's. A program for the runtime of
MSVC (`x86_64-pc-windows-msvc`) is refused. The architecture is x86-64 (the code for the host has to be made by a code generator for it, as for any other target: see above).

**What it has, so far:** programs that print, that catch errors, that allocate and have the collector, that read the clock (`time_ns`, `time`), the arguments of the command line, **files, directories and the environment**, and that use the numbers of 128 bits and of
`Float16` that the C library of Windows has no functions for (the program has them). How it is different from the other systems:

* **Exceptions.** `try` and `throw` are LLVM's `llvm.eh.sjlj.setjmp` and `llvm.eh.sjlj.longjmp`, with a buffer of five words (the frame register, where to go, and the stack pointer), and not `sigsetjmp` and `siglongjmp`, which Windows has not (its `_setjmp`
  keeps 256 bytes, which the handler of a program is not, and its `longjmp` unwinds by the information of the frames).
* **The standard streams** are what `__iob_func()` of the C library has, and not the global variables that macOS and Linux have; and they are **binary** (`_setmode`) before the program starts, so that a line feed that a program writes is not turned into a
  carriage return and a line feed, as it is not in Julia.
* **The collector** asks the system for the stack of the thread (`GetCurrentThreadStackLimits`); the registers are saved by `_setjmp` of the C library. The stack of the main thread is 8 MiB, as it is on Linux and macOS (the linker's own is smaller).
* **The clock** is the performance counter (`QueryPerformanceCounter`) and the file time of the system (`GetSystemTimePreciseAsFileTime`); `sleep` is `Sleep`, and the entropy of the system is `SystemFunction036`.
* **Paths are UTF-8 in Julia**, and what the C library of Windows takes by default is the code page of the system: the functions that take a path are the wide ones (`_wfopen`, `_wopen`, `_wstat64`, `_wmkdir`, `_wunlink`, `_wgetcwd`, ...), given UTF-16 (`wide_cstring` in
  `src/overrides/windows.jl`), so a file can have any name.
* **Files** are streams of the C library, **binary** (the mode of `fopen` and the flags of `open` have `b` and `_O_BINARY`), with offsets of 64 bits (`_ftelli64`, `_fseeki64`: `ftell` and `fseek` take a `long`, which is 32 bits on Windows). **`rename`** (and so `mv`)
  replaces what is there, and works from one volume to another, as Julia's (`MoveFileExW`); **directories** are read with `FindFirstFileW`; **`stat`** is `_wstat64` (the blocks and the size of a block are made up as libuv makes them, the number of links and the
  times are the system's, and there are no links: `lstat` is `stat`); **`realpath`** is the full path of a file that is there (`GetFullPathNameW`); **temporary names** are made of the system's entropy and made new (`O_EXCL`); **`ENV`** is `_wgetenv` and `_wputenv_s`
  (a variable that is set to nothing is removed); and **`chmod`** is whether the file can be written, which is all that Windows has of a mode.
* **Small calls of the file system** are made for it as well: `touch` (`_wutime64`), `isreadable`, `iswritable` and `isexecutable` (`_waccess`; Windows has no mode for executing, so a file that is there is one, as libuv has it), `truncate` of a file (`_chsize_s`), `cd(f, dir)`, `gethostname` (`GetComputerNameW`), and going through `ENV` (the block of `GetEnvironmentStringsW`, with the names in upper case, as Julia has them on Windows).
* **Processes** (`run`, `success`, `read` of a command, with `pipeline(cmd; stdin, stdout, stderr)`, `setenv` and `dir`) are made with `_wspawnvp` of the C library: each argument is quoted as `CommandLineToArgvW` reads it back, the redirects are made on the program's own standard streams (`_dup2`) and put back after the start, what the command writes is read from a pipe (`_pipe`) while it runs, and the status is that of `_cwait`. A command is a program that Windows has: `echo` is a function of `cmd`, so it is `cmd /c echo`.
* **Libraries opened when the program runs** (`Libdl.dlopen`, `dlsym`, `dlclose`, and the functions of libraries that a program calls, which the loader of the runtime opens the first time that one is needed) are `LoadLibraryW`, `GetProcAddress` and `FreeLibrary` (the loader of the runtime opens with `LoadLibraryExA` and the altered search path that Julia's own `dlopen` has, so that what a library needs is found next to it). A library is looked for at the path that it had when the program was compiled (`libraries = :bundle`, which puts them next to the program, is not made for Windows yet). **Linear algebra**, made on a Windows host for Windows, calls BLAS and LAPACK as it does anywhere: it loads `libblastrampoline` (and, through it, OpenBLAS) from the paths that they had when compiling, by the same functions; one made on another system uses the Julia routines below, as for any other target. **The entropy of the system** (`rand()`, `RandomDevice`, `uuid4`) is `SystemFunction036`.
* **The numbers of `errno`** are those of the C library of Windows (`ENOTEMPTY` is 41, where Linux has 39 and macOS 66), and an error of one of Windows's own functions (`GetLastError()`) is turned into the `errno` that the C library would have (`windows_errno`).
* **The paths are POSIX ones**, whatever the host is: `joinpath("/tmp", "a")` is `/tmp/a` (Windows takes `/` as well as `\\`, and a path that starts with a drive letter and a separator is absolute). Base chooses the separator and the meaning of a drive when it is compiled, for the host's system; on a Windows host `src/overrides/paths.jl` gives a program the paths that Base has on the other hosts, so a program for Linux or WebAssembly that is made on Windows joins its paths as one made anywhere else does.

**What it has not, yet:** pipes between commands (`pipeline(a, b)`), links (`symlink` and `readlink` need a privilege), loading libraries when the program runs, `mmap`, locks, ownership and permissions other than whether a file can be written, and paths that are longer than 260
characters (they need the prefix `\\?\`). A program that uses them is refused when it is made, with the functions that it uses (`unavailable(::Windows)` in `src/cross.jl`). Shared libraries (`compile_shlib`) are made for Windows as well: a DLL that exports the functions that were asked for. The code page of the console is not
changed: text that is not ASCII is written as UTF-8, which a console shows as it is set to.

**What has been checked.** The programs are made, linked (against the libraries of MinGW-w64, so every function that they call is one that the libraries have) and, on a Mac, the IR and the code that LLVM makes for the exceptions are looked at; the tests
(`test/core/target.jl`, "A program for Windows", and the programs that use files, directories, the environment and processes in `test/cross/windows.jl`, a Cross test) check the IR on any host. That the programs run is checked in CI, on Windows (`.github/workflows/cross.yml`: the programs of `test/cross/programs.jl` that Windows is not refused for are made on every kind of host and
run on a Windows machine): that is the one thing here that has not been run by the person who wrote it, as there was no Windows machine to run it on.

### Which C library a program for Windows has

A program for Windows is linked with MinGW-w64's `msvcrt` (the `LLDToolchain(:mingw)` that `cross_target` makes, with the libraries of `Mingw_jll`), or with whatever C library a toolchain that is given has: the universal C library (`libucrt`) is found
in a C compiler driver by asking it (`clang -print-file-name=libucrt.a`), and an `LLDToolchain` has it if `"ucrt"` is in its `libs`. The two have the standard streams differently (`__iob_func()[i]` and `__acrt_iob_func(i)`) and `printf` is inline in the
headers of the universal one, so the program is given what its C library has not: the streams, and `printf` and `fprintf` over `__stdio_common_vfprintf`. The program for `msvcrt` is the one that is tested; the other is made the same way, and not run yet.

On a Windows host, the host's own target is made as a program for `x86_64-w64-mingw32` is on any host: the code is linked by `lld` with the libraries of `Mingw_jll` (`msvcrt`). It was linked by the host's `clang` (`Clang_jll`), which links MinGW's libgcc, whose `Float16` conversions pass the value in a register of another kind than the code generator does and gave wrong answers (the program defines its own, but as weak symbols). A `StaticTarget` that is given a toolchain is as it was given.

## Cosmopolitan

`target = cosmopolitan_targets()` (or `target = :cosmopolitan`) makes one file that runs on Linux, macOS, Windows and the BSDs, on x86-64 and AArch64: a program for each architecture, linked statically with the C library of
[cosmopolitan](https://justine.lol/cosmopolitan/) (which has the numbers and structures of Linux, and gives the system that it runs on what it needs), and merged by `apelink`. The tools are those of `cosmocc`, which StaticCompiler finds
(`COSMOCC`, or `cosmocc` on the `PATH`), or downloads the part of that is needed (`StaticCompiler.cosmocc_dir`).

```julia
julia> compile_executable(hello, (), "./", "hello"; target = cosmopolitan_targets(flags = `-mtiny -s`))
"/home/user/hello.com"

shell> ./hello.com
Hello, world!
```

`flags` are flags of `cosmocc`, of which what matters to a program that Julia's compiler makes is used (`StaticCompiler.cosmocc_flags` says which): `-mtiny` makes a program about half the size.
`cosmopolitan_target("aarch64")` is one architecture's target (an executable for AArch64 alone), and the targets are real targets (Linux, with the C library of cosmopolitan), which a vector of makes the executable of all of them.
The code of each architecture is a compilation of its own (what the program is made for decides what inference reads), so a program takes twice as long to make as one for a single architecture (`archs = ("aarch64",)`), and the other architecture than the host's needs an `llc` (see above).
The file is run by the shell where the system would not run it itself. Not made: a library (cosmopolitan has no shared libraries). The name of the program is the name of its entry point in the file, so it must not be that of a function of the C library (`chmod`, `write`, ...), or of the start of the program of cosmopolitan (`cosmo`): the program would call itself, or be started wrongly. The constants that cosmopolitan has as symbols, which are the numbers of the system that runs the program, are read from them (the clock); the sockets
of the standard library are not tried.

### An example: one file for every system

A sparse linear solve, made into one file. The target is another system than the host's, so `libraries` is `:replace` (there is no library to load): the sparse `\` is the factorization of PureKLU (it is a package: `using PureKLU` is what makes it the replacement, see [SparseArrays](@ref)),
and `MersenneTwister` has its numbers from Julia, so no library is in the file. The program solves the Poisson equation on a grid, the size of which is the first argument. The entry point is not called `main`: cosmopolitan makes its own, and the name of the file is that of the entry point.

```julia
# everywhere.jl
using StaticRuntime, SparseArrays, LinearAlgebra, Random
using PureKLU

function everywhere(argc::Int, argv::Ptr{Ptr{UInt8}})::Int
    # the size of the grid, from the command line
    n = argc > 1 ? parse(Int, unsafe_string(unsafe_load(argv, 2))) : 20
    # the Poisson equation on a grid of n by n, with a right side from a seeded Mersenne Twister
    T = spdiagm(-1 => fill(-1.0, n - 1), 0 => fill(2.0, n), 1 => fill(-1.0, n - 1))
    A = kron(sparse(I, n, n), T) + kron(T, sparse(I, n, n))
    b = rand(MersenneTwister(2024), n * n)
    x = A \ b
    println("a grid of ", n, " by ", n, ": ", nnz(A), " nonzeros")
    println("residual small: ", norm(A * x - b) < 1e-10, "   sum: ", round(sum(x); digits = 4))
    return 0
end

compile_executable(everywhere, (Int, Ptr{Ptr{UInt8}}), "build", "everywhere"; target = cosmopolitan_targets(flags = `-mtiny -s`))
```

```
shell> ./build/everywhere.com
a grid of 20 by 20: 1920 nonzeros
residual small: true   sum: 3226.7429

shell> ./build/everywhere.com 50
a grid of 50 by 50: 12300 nonzeros
residual small: true   sum: 118096.5103
```

That output is of the file made for AArch64 alone (`archs = ("aarch64",)`: the other architecture needs an `llc`, see above) and run on macOS; the file is about 390 kB. The sums are what Julia gives (the residual is not: the factorization is KLU's and not UMFPACK's,
so its last digits are others), and the same file is what runs on the other systems.

## WebAssembly

`target = "wasm64-unknown-unknown"` makes a program for WebAssembly with 64-bit memory (`memory64`), which is the only kind that is possible: the objects of Julia have 8-byte pointers in them, so `wasm32` is not. `compile_executable` writes `name.wasm` and, next to it, `name.mjs`, the host that runs it with Node.js 24 or later (where `memory64` is on by default): `node name.mjs arguments...`. The host is a file of JavaScript, `src/runtime/wasm/core.js` (with `node.mjs`), that has the functions of the C library that the runtime and the programs call (`write`, `fwrite`, `printf`, `calloc`, the `memcpy` family, the clock, `getentropy`, the system (process id, host name, time zone, `sysconf`, environment variables), libm (`erf`, `erfc`, `tgamma` and `lgamma` are series and continued fractions that are accurate to a unit or two of the last digit: not those of a C library), and the 128-bit integer arithmetic that WebAssembly has no instructions for). The string functions (`strlen`, `strcmp`, `memcmp`, ...), `qsort` and `bsearch` are not the host's: they are in the module (a call of the host costs a few hundred times a call of a function), and `qsort` is a shell sort, which is not stable.

For example, a sieve of Eratosthenes with the limit from the command line, run with Node.js:

```julia
function main(args::Vector{String})
    n = length(args) > 0 ? parse(Int, args[1]) : 50
    sieve = fill(true, n)
    sieve[1] = false
    for i in 2:isqrt(n), j in i*i:i:n
        sieve[j] = false
    end
    primes = findall(sieve)
    println("The $(length(primes)) primes up to $n: ", primes)
    return 0
end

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

* The program is made with the code generator for WebAssembly of Julia's LLVM and linked with the `lld` that Julia has. Exceptions are WebAssembly's own: `try` and `throw` of the runtime are `setjmp` and `longjmp`, which the code generator makes into them (with the three functions of the C library for that, in `src/wasm.jl`).
* **Memory.** The memory is the module's linear memory, which grows when the program needs it (4 MiB or more at a time) as far as the machine allows, or as far as `--max-memory` says: `cross_target("wasm64-unknown-unknown"; cflags = ``--max-memory=268435456``)` (the initial size is `--initial-memory`). When it can't grow, `malloc` and `calloc` give `NULL` and the program stops as a native one does: `Out of memory error` on the standard error, and status 1. The host has a `malloc`, `calloc`, `realloc` and `free` of the C library, with the blocks that are freed reused by size.
* **The collector** of the runtime is in a program for WebAssembly that needs it (one that allocates in a loop), as in a native one (`gc = :auto`; `gc = true`, or a number for stress mode, as for native programs). It looks for what is in use in the memory of the stack, but a WebAssembly function keeps pointers in locals, which are not in memory, where a call that collects could not see them. So before each call that can reach a collection, a pass (`spill_gc_roots!`) stores every pointer that is in use after the call to a slot in the frame: only the calls of functions that can allocate are given stores (a call graph says which), and only pointers that can point into the heap are stored (not those of the stack or of the data). The program has about 22 kB more for it. Stress mode (`gc = 3`: a collection every 3 allocations, what is freed overwritten) is how it is tested: the programs of `test/cross` do what the native ones do in it. Integers that hold addresses (`UInt(pointer(x))`) are not stored, as they are not pointers to the pass.
* **Files, directories and the environment** are those of the machine that Node.js runs on, through its `fs` module (`open`, `fopen` and the stdio functions, `stat`, `readdir`, `mkdir`, `rename`, `unlink`, `mkstemp`, `getenv`, ...): the position of a file is kept in the host (Node has no `lseek`), the layouts of `struct stat` and of the entries of a directory are Linux's, and the error numbers (`errno`, `strerror`) are Linux's whatever the system. In a browser there is no file system to give: the host has to be another.
* A program that needs what the host does not have (processes, `Mmap`, ...) is refused when it is made, with a list of what it needs. The host is where to add them.
* **Linear algebra** has no BLAS or LAPACK to load in a program for WebAssembly (or for another system or architecture than the host's), so `libraries` is `:replace` there, unless it is given, and the functions of them that programs use are replaced by Julia ones when `LinearAlgebra` is loaded (`ext/StaticRuntimeLinearAlgebraExt.jl`; `replace_on_target!`; the others are an error, when the program reaches them, that names the function): level 1 (`dot`, `nrm2`, `asum`, `axpy!`, `scal!`), `gemv!`, `ger!`, `symv!`, `hemv!`, `gemm!`, `symm!`, `hemm!`, `syrk!`, `herk!`, `trsv!`, `trsm!` and `trmm!`, and from LAPACK the LU factorization (`getrf!`, `getrs!`, `getri!`: `lu`, `\`, `det`, `inv`), Cholesky (`potrf!`, `potrs!`), the eigenproblems of symmetric and Hermitian matrices (`hetrd!`, `ormtr!`, `orgtr!`, `syevr!`, `syev!`, `syevd!`, `sygvd!`) and of symmetric tridiagonal ones (`stev!`, `stegr!`, `stebz!`, `stein!`), QR (`geqrf!`, `geqrt!`, `gemqrt!`, `orgqr!`, and pivoted: `geqp3!`, `ormqr!`, `laic1!`, the fallback of `\` for singular matrices), the singular value decomposition (`gesvd!`, `gesdd!`), the eigenproblems of other matrices (`gebal!`, `gebak!`, `gehrd!`, `orghr!`, `ormhr!`, `hseqr!`, `gees!`, `geev!`, `geevx!`, `trevc!`, `trexc!`, `trsen!`, `trsyl!`) and triangular solves. They are the algorithms that the libraries have, with their blocking (the product packs panels and multiplies them with a kernel of registers; the LU and Cholesky factorizations are recursive, so nearly all their work is in products), and the factors that LAPACK gives (the results are the same to rounding: the sums are in another order). On an M1, for one thread, a product of matrices is 1.1 times the time of OpenBLAS's (Float64; 1.5 for Float32), and the LU and Cholesky factorizations and triangular solves 1.3 to 2 times; the tiles of the kernel (`gemm_mr` and `gemm_nr` in the extension) were chosen on that machine. Not yet: generalized eigenproblems of matrices that are not symmetric, and what is in SuiteSparse (`SparseArrays` factorizations). `STATIC_RUNTIME_CROSS_WHY=1` says which functions of the program call what the host does not have.
* **Sparse matrices and random numbers** have no library to load either, and are written in Julia for the targets that cannot load one: `lu`, `cholesky`, `ldlt`, `\\`, `factorize`, `det` and `logdet` of a square sparse matrix (with `using PureKLU`, for the `lu`: its factorization, and the order of its AMD, for the others; [SparseArrays](@ref) has what is different from UMFPACK's and CHOLMOD's), and `MersenneTwister` (libdSFMT: the same numbers, bit for bit). **Unicode** is not a replacement of this kind: the properties of characters, the breaks between graphemes and `Unicode.normalize` and `isequal_normalized` (utf8proc: the same strings for every option) are `@override`s, written in Julia with tables of the compiling Julia's utf8proc for every target, the host's too. A replacement is registered with `replace_on_target!(where, f, g)`, and is for the calls of `f` that `g` has a method for, as an `@override` is for the calls that it has one for, and takes the call from the methods of `f`.
* **What works** was surveyed by running the cases of the test suite as programs for WebAssembly (`bench/wasm_survey.jl` for the files of `test/core`, and `STATIC_RUNTIME_SURVEY=report.tsv GROUP=Packages PACKAGES=dates,statistics julia --project -e 'using Pkg; Pkg.test()'` for the packages; `bench/wasm_survey.jl classify report.tsv` groups what fails by reason; `STATIC_RUNTIME_NODE` is the `node` that runs them). The cases that fail do so for one reason: the program needs a native library (`dlopen`: GMP and MPFR (`BigInt`, `BigFloat`), the QR of a sparse matrix and the LU of one that is not square (SPQR, UMFPACK), `Rmath` and other libraries of JLL packages, which have no WebAssembly build; the survey was made before the replacements of the sparse factorizations, `MersenneTwister` and `Unicode.normalize` above, which it had among them) or something of the system that has no equivalent (`/proc`, `wcsftime`, processes).
* **`optimize = true`** (or `optimize = :O2`, which is the same without the options that change the numbers (`reassoc`, `vector_math`, ...), and `optimize = :wasm`, which does only this, without the optimizer of LLVM that `true` also runs; `:llvm` is only that optimizer: see [Options that change speed and size](@ref)) has `wasm-opt` of [Binaryen](https://github.com/WebAssembly/binaryen) (`Binaryen_jll`; `STATIC_RUNTIME_WASM_OPT` is the path of another) optimize the module after it is linked (`-O1`, which makes the module a fifth smaller: `-O2` is no smaller, and makes loops of vectors slower; with the features that the module uses). It is not the default. If `wasm-opt` fails, the module is as it was linked, and a warning says so.
* Not yet: processes, and files in a browser.

### In a browser

`compile_executable` also writes `name.browser.mjs`, the host for a page (or Deno, Bun, a Web Worker), which has the same functions as the one for Node.js but keeps the files in memory:

```js
import { run } from './name.browser.mjs';
const result = await run('name.wasm', {
    args: ['--iterations', '100'],
    files: { '/data/input.csv': csvText },          // the files that the program can open (text or bytes)
    stdin: '',
    stdout: (text) => output.append(text),
    stderr: (text) => console.error(text),
});
result.exitCode; result.readFile('/out.csv');       // what the program wrote (bytes); result.list('/') lists a directory
```

The program runs to its end where `run` is called, so in a page it belongs in a Web Worker (`new Worker(url, { type: 'module' })`). `/tmp` is there for `tempname` and `mktempdir`; `env` and `cwd` are options. The browser needs `memory64` (Firefox 134 or later, Chrome 133 or later; not Safari yet), WebAssembly exceptions with `exnref` and SIMD. The 18 programs that `test/cross/programs.jl` had when this was last checked do what the native ones do in headless Firefox 162: `BROWSER=/Applications/Firefox.app/Contents/MacOS/firefox node test/cross/js/check_browser.mjs <outdir>` (without `BROWSER`, the same host runs in Node.js, which checks its logic). The layers of the host are `src/runtime/wasm/core.js` (the C library and the system, for all platforms), `node.mjs` (Node's `fs`, the clock and the streams) and `browser.mjs` (the in-memory file system, `run`); `cross_link` joins the core to each shell.

### A library for a page

A page that calls Julia more than once, with data of its own, needs a library and not a program. `compile_shlib` makes one for WebAssembly:

```julia
total(x::Ptr{Float64}, n::Int) = (s = 0.0; for i in 1:n; s += unsafe_load(x, i); end; s)
compile_shlib([(total, (Ptr{Float64}, Int))], "build", "stats"; target = "wasm64-unknown-unknown")
```

```js
import { load } from './stats.browser.mjs';            // (`stats.mjs` for Node.js, with `await load()`)
const stats = await load('stats.wasm', { stdout: (text) => log.append(text) });
stats.total(new Float64Array([1, 2, 3.5]), 3);          // 6.5
```

* **TypeScript and bundlers.** The library comes with the declarations of its functions (`stats.browser.d.mts`, `stats.worker.d.mts` and `stats.d.mts`, one for each module, which TypeScript and editors find next to it), with the types that Julia gave them (a `Ptr{Float64}` is `Float64Array | bigint | null`, a `Bool` is `boolean`, and a function of the worker gives a `Promise`), and with a `package.json` that names the files: `import { load } from "stats"` is the module for a browser, `stats/worker` the worker, and `stats/node` the module for Node.js. The arguments have the names that they have in Julia (`arg1`, `arg2`, ... for one that has none that JavaScript can have).
* **Names** are those that the symbols of a native library would have: that of the Julia function (`sorted!` is `sorted_`), or, with `demangle = false` or `:itanium`, one that also says the types of the arguments, so that a function can be there for several types.
* **Types.** A function takes `Bool`, integers up to 64 bits, `Float32`, `Float64` and pointers, and returns one of those or `nothing`. For a pointer to numbers, give a typed array of the same element type: it is copied into the library for the call and copied back after it, which is also how a function returns an array. A string can be given for a `Ptr{UInt8}`. The length of an array is not passed or checked: it is an argument of its own. A 64-bit result is a `BigInt` only where a `number` can't hold it.
* **State** stays between calls (global constants, the heap), and what a function prints goes to `stdout` or `stderr`: a way to report progress.
* **Errors.** An error that nothing catches stops the library, as it stops a program: the call throws, and so does every later one, until the library is loaded again. Catch what bad input can cause.
* **A call blocks** the thread that makes it: for a calculation that takes long, use a Web Worker. `compile_shlib` writes one with the library, `stats.worker.mjs`, which is also the client that the page has of it:

  ```js
  import { Julia } from './stats.worker.mjs';
  const julia = new Julia({ progress(step, total, loglik) { bar.value = step / total; } });   // the functions that Julia calls (`@jsimport`, below), by their names
  const { value, seconds } = await julia.total(new Float64Array([1, 2, 3.5]), 3);          // a function of the library by its name (or `julia.call('total', ...)`)
  await julia.sorted_(x, x.length);                                                           // a typed array that is given is written into, as where the library is loaded in the page: `x` is sorted now
  julia.terminate();                                                                          // stops what runs, and fails what waits
  ```
  The module is compiled once, and each call has a library of its own: `new Julia(handlers, { keep: true })` has one library that every call uses instead, so that what a call leaves in it (a global, the heap) is there for the next, which is how a page steps a model a few steps at a time (it is made again after an error). Integers that Julia gives the page are numbers, and arrays are typed arrays. The worker has a copy of an array that is given, and sends it back with the result (its memory is moved, not copied again), so the array is written when the promise is resolved, and not before: the page should not change it while the call runs. A `subarray` sends the whole buffer that it is a view of, so give a large buffer whole if its part is what the function writes. What Julia calls on the page has to return `Nothing`, because the
  page is not waiting: for one that answers (the `progress` below that says whether to go on, or one that returns an array), load the library with `load` in a worker of your own.
* **Functions of the page.** `@jsimport` declares a function that Julia calls and the page gives, to report progress, say, or to ask whether to go on:

  ```julia
  @jsimport function progress(step::Int, total::Int, loglik::Float64)::Bool
      return true      # what ordinary Julia does
  end
  ```
  ```js
  const chron = await load('chron.wasm', { imports: { progress: (step, total, loglik) => { postMessage({ step, total, loglik }); return !stop; } } });
  ```
  The types are `Bool`, integers up to 64 bits and floats, and the result may be `Nothing`. An argument can also be a `Vector` of numbers or a `String`: the page gets a typed array or a string that is a **copy**, which it can keep or send on (`postMessage`). So can the **result**: `@jsimport function samples(n::Int)::Vector{Float64}` is given a `Float64Array` (a `String` a string; a `Vector{Bool}` a `Uint8Array`; an array of another type of the same type of typed array: `BigInt64Array` for `Int64`), and Julia gets a copy of it, made in the heap of the program. The page has to return an array of exactly that type, or an error says so. The call is synchronous (the function can't await anything). It must not call the library again, which throws. What it returns has to be of the declared type, and an exception that it throws stops the library as an error of Julia does. Loading fails if a function is not given. A program takes them too (`run(source, { imports })`, in a browser).
* **Not yet:** a function of the page that takes a matrix (pass `vec(A)` and the size), and one that returns an array or a string (or anything else) in a worker that the library's `new Julia({ ... })` starts, where the page is not waiting: the function has to be one that the page that loads the library has (`load(..., { imports })`, in a worker of your own).
* **Speed.** WebAssembly has no scalar `fma`, so the `fma` that `log`, `exp` and `^` call is Julia's software one, which can be a quarter of the time of a calculation that uses them, so `fma` is the fused multiply-add of the relaxed SIMD of WebAssembly (`f64x2.relaxed_madd`), as it is natively: Manitoba of Thermochron runs 20% faster. The module then needs an engine that has relaxed SIMD (Chrome, Firefox and Safari do,
  and fuse it on the machines of today). The host checks this when it loads the module, and throws if the engine has none or does not fuse it, since `fma` would be only `x * y + z` there. `STATIC_RUNTIME_WASM_RELAXED_FMA=0` when compiling gives the software `fma` for such an engine.

A page made with [Bonito](https://github.com/SimonDanisch/Bonito.jl) can call such a library from its sliders and buttons, with no Julia behind the page. With Bonito loaded, a [`WasmLibrary`](@ref) (`WasmLibrary("wave.jl")` compiles a script that defines `SIGNATURES`, or `WasmLibrary(signatures, "name")` the functions of a list) can be interpolated in the JavaScript of the page, `const julia = await $(library)`, where it is the client of the worker: the three files of the library are assets of the page, which Bonito serves or writes next to it with `export_static(folder, Routes("/" => app))`, and the client is told where they are. `julia.latest("f", x)` is a call for a slider: one call runs at a time, and of the calls that come while it runs only the last is made. See the [worked examples](examples.md). In a static export only `Bonito.onload` runs JavaScript on the page, and what Bonito sends to Julia over its connection needs a server, so the handlers that call the library are written in JavaScript.

To check that a compiled library does what its Julia code does, [`compare_library`](@ref) calls each function with random arguments, in Julia and in the library, and lists the calls where the two differ (the value that it gives, and what it wrote in the arrays that it was given). It works the same for a library for WebAssembly, which Node runs, and for a [`NativeLibrary`](@ref), the counterpart of `WasmLibrary` for this machine, which a Julia process of its own runs (so that a library that crashes does not take yours with it):

```julia
library = WasmLibrary("wave.jl")
compare_library(library; trials = 50, rtol = 0)   # an empty list: the same, to the bit

native = NativeLibrary("wave.jl")                 # the same script, for this machine
compare_library(native; trials = 50, rtol = 0)
```

The arguments are small numbers and arrays of 32 elements, so that an integer that is the length of an array fits in it. A function that needs others is given its own in `inputs`. A library that is compiled with `optimize = true` does not give the same bits, and is compared with a tolerance (`rtol`).

## What works

| host | target | state |
|:-----|:-------|:------|
| macOS, AArch64 | `x86_64-apple-macosx...` | works, with the `llc` above; the programs run with Rosetta (all 23 programs of `test/cross/programs.jl`, files, directories, processes and the collector among them, in a local run of the tests) |
| macOS, AArch64 | `aarch64-apple-macosx...`, `aarch64-unknown-linux-gnu`, `x86_64-unknown-linux-gnu` | made and linked (23 programs) by `lld` with a glibc sysroot (Linux: with the `llc` above for x86-64), and by Apple's linker for macOS; the Linux ones are run in CI on a Linux machine of the architecture (`cross.yml`) |
| Linux, x86-64 and AArch64 | Linux and macOS of the architecture | made in CI (macOS with a downloaded SDK), and run on a machine of the target: Linux on both architectures, macOS on Apple Silicon (x86-64 macOS programs with Rosetta; no Intel Mac in CI) |
| any | `wasm64-unknown-unknown` | works, with Node.js 24 or later; 23 of the 24 programs of `test/cross/programs.jl` do what the native ones do, exceptions, files, the collector and `Float16` (vectors of it too) included (the other uses processes) |
| any | `x86_64-w64-mingw32` | made and linked (all 23 programs); run in CI on Windows (see above) |
| others | | not tried |

Code that Base chooses by the host's system when Base is compiled is the host's: what a program that uses it does on another system is not checked (the standard library functions that this package replaces are, see above). Libraries that are loaded when the program runs (BigInt, BLAS) are the host's, and are not for another system. The conversions between `Float16` and `Float32` on x86-64 use the instructions of F16C (a CPU of 2012 or later); on WebAssembly they are made by integer arithmetic.

## Testing

The cross-compilation tests are a group of their own, `GROUP=Cross` (`test/cross/runtests.jl`; `] test` runs it too, as part of `All`), and CI does not run it (the Core tests do run `test/core/cross.jl`, which needs no tool): the workflow `.github/workflows/cross.yml` does, in the form of a matrix. `test/cross/matrix/matrix.jl` makes every program of `test/cross/programs.jl` for every target that each kind of host can make (a table of what each made, in the summary of each job), and `test/cross/matrix/run.jl` runs them on a machine of the target (Linux and macOS on x86-64 and AArch64, and WebAssembly with Node.js) and compares them with the native ones. On a machine of your own the group makes programs for every target that the machine can make and run, and compares what they do with what the same programs do made for the host (`test/cross/here.jl`; the tests that make nothing to run, the targets and the IR, are in `test/core/cross.jl`, and run in CI with the Core tests): what is missing is fetched (the glibc, Node.js 24 for WebAssembly, and on an Apple Silicon Mac the `llc` for x86-64 that Rosetta runs: 2 GB, outside CI; `STATIC_RUNTIME_CROSS_FETCH=0` stops this, and `all` fetches it for any group), and a target that cannot be tried is skipped with the reason in the log. By hand, `test/cross/matrix/matrix.jl` does the same as in CI for one machine, and `test/cross/check.jl <outdir>` (which needs only Julia) runs programs on the machine of the target.
