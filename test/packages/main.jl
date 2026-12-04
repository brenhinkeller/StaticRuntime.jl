# The process of the group `Packages` (started by `../runtests.jl`, with the project of this directory). By itself:
# `julia --project=test/packages test/packages/main.jl`
using Pkg
Pkg.resolve(; io = devnull) # (a `Manifest.toml` that is here from before may not have what the project has now)
Pkg.instantiate()

ENV["TERM"] = "xterm-256color" # (see `../runtests.jl`)
using Test, Random, Printf, LinearAlgebra, Libdl, Dates, SparseArrays, Base64, CRC32c, Logging, Statistics
using SHA, UUIDs, Sockets, Unicode, TOML, Markdown, Mmap
using LLVM
using LLVM: @dispose
using StaticRuntime

include("../helpers.jl")
include("runtests.jl")
print_file_times()
