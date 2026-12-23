# The tests. `GROUP` (an environment variable) says which: `Core` (the compiler, the runtime and the language: `core/`), `Packages` (the standard libraries and the packages that programs use: `packages/`),
# `Cross` (programs for another system or architecture than the host's, made and run here where the machine can: `cross/`), or `All` (the default, so that `] test` runs the three; `Packages` has an environment of its own), and `Fuzzing` (random programs
# and values, each in a process of its own with a time limit: `fuzz/`; not in `All`). `PACKAGES` (see `packages/runtests.jl`) selects some of the files of `Packages`.
#
# Most of the tests compile a program to an executable and compare what it prints with what Julia prints for the same code (`check_cases`, in `helpers.jl`).


# The terminal that the tests are run in is `xterm-256color` (set before anything asks for the terminfo: it is read once), as what Julia writes in color depends on it (italics, reverse and strikethrough, if the
# terminal has them), and a program does not read it: see `ext/StaticRuntimeStyledStringsExt.jl`. Julia has the terminfo of it, so that this does not depend on the system.
ENV["TERM"] = "xterm-256color"

using Test, Random, Printf, LinearAlgebra, Libdl, Dates, SparseArrays, Base64, CRC32c, Logging, Statistics
using SHA, UUIDs, Sockets, Unicode, TOML, Markdown, Mmap
using LLVM
using Clang_jll
using LLVM: @dispose
if Base.find_package("StaticRuntime") === nothing
    include("../src/StaticRuntime.jl")
    using .StaticRuntime
else
    using StaticRuntime
end

const GROUP = get(ENV, "GROUP", "All")
GROUP in ("Core", "Packages", "Cross", "Fuzzing", "All") || throw(ArgumentError("GROUP is `Core`, `Packages`, `Cross`, `Fuzzing` or `All`, not `$GROUP`"))

include("helpers.jl")

# The tests of the standard libraries and the packages are in an environment of their own (`packages/Project.toml`), so that the other groups do not install and precompile what only they need: they run in a
# process of their own, which has the flags of this one.
function run_package_tests()
    cmd = `$(Base.julia_cmd()) --warn-overwrite=yes --depwarn=yes --project=$(joinpath(@__DIR__, "packages")) $(joinpath(@__DIR__, "packages", "main.jl"))`
    success(run(ignorestatus(addenv(cmd, "JULIA_LOAD_PATH" => nothing, "JULIA_PROJECT" => nothing)))) || error("The package tests failed (see above)")
    return nothing
end

# (the code that is compiled is for the CPU of the machine that compiles it: a failure that is seen on some of the machines that CI runs on and not on others is one of those that depend on it, so the log says what it was)
@info "Host CPU" cpu = LLVM.host_cpu_name() features = LLVM.host_cpu_features() threads = Threads.nthreads() julia = VERSION

GROUP in ("Core", "All") && @time "Core tests:" include("core/runtests.jl")
GROUP in ("Cross", "All") && @time "Cross-compilation tests:" include("cross/runtests.jl") # (in CI the workflow `cross.yml` does this: see `cross/runtests.jl`)
GROUP in ("Packages", "All") && @time "Package tests:" run_package_tests()
GROUP == "Fuzzing" && @time "Fuzzing tests:" include("fuzz/runtests.jl") # (not in `All`: see `fuzz/runtests.jl`)

print_file_times()
