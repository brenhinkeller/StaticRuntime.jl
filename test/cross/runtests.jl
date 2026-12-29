# Cross-compilation: programs for another system or architecture than the host's, made and run here (`GROUP=Cross`, and `All`, which is what `] test` runs; not in CI, where the workflow `cross.yml` tests it).
#
# `targets.jl` makes programs for every target that this machine can make and run (Linux, macOS, WebAssembly), runs them, and compares what they do with what the same programs do made for the host. What a target
# needs is fetched where it can be, and a target that cannot be tried is skipped, with the reason in the log
println("\n")
@info "Cross-compilation tests:"

include("support.jl")
include("programs.jl")
include("check.jl") # (`run_program`: what a program prints and its exit status)

@testset verbose=true "Cross-compilation" begin
    include_timed("targets.jl")
    include_timed("cosmopolitan.jl")
    include_timed("wasm.jl")
    include_timed("vectorize.jl")
    include_timed("windows.jl")
    include_timed("library_tests.jl")
end
