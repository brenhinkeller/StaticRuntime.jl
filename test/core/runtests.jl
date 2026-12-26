# The tests of the compiler, the runtime and the language, in the order that things depend on each other.
println("\n")
@info "Core tests:"

# A group of tests that fails does not stop the ones after it
const FAILED_GROUPS = String[]
function run_group(f, name)
    try
        f()
    catch e
        e isa Test.TestSetException || rethrow()
        push!(FAILED_GROUPS, name)
    end
    return nothing
end

# Strict mode, method tables, and the entry points that are not accepted; the functions that test a program
run_group("Internals") do; @testset verbose=true "Internals" include_timed("internals.jl"); end

# What goes into the binary: constants, objects, types and their tags
run_group("Embedding") do; @testset verbose=true "Embedding" include_timed("embedding.jl"); end
run_group("Types and Tags") do
    @testset verbose=true "Types and Tags" begin
        include_timed("tags.jl")
        include_timed("subtype.jl")
        include_timed("objectid.jl")
    end
end

# The runtime: memory and the collector, exceptions, the executable, files and the operating system
run_group("Runtime") do
    @testset verbose=true "Runtime" begin
        # (the heap tests run the collector in this process, which asks the host's system where the stack is (`getrlimit`): a Windows host has not, and the stack functions that its programs have are those of the target, put in when they are
        # made. The programs that have the collector are in the other tests, and in the matrix.)
        Sys.iswindows() || (@testset verbose=true "Heap" include_timed("heap.jl"))
        @testset verbose=true "Finalizers" include_timed("finalizers.jl")
        @testset verbose=true "Exceptions" include_timed("exceptions.jl")
        @testset verbose=true "Default Entry" include_timed("executables.jl")
        @testset verbose=true "Scripts" include_timed("scripts.jl")
    end
end

# Dynamic dispatch, closures and C callbacks
run_group("Inference") do
    @testset verbose=true "Inference" begin
        @testset verbose=true "Dispatch" include_timed("dispatch.jl")
        @testset verbose=true "Slots" include_timed("slots.jl")
        @testset verbose=true "Noted types" include_timed("noted.jl")
        @testset verbose=true "@assume" include_timed("assume.jl")
        @testset verbose=true "Functions" include_timed("closures.jl")
    end
end

# The language and Base: values and globals, numbers (and random numbers), strings, collections, symbols, tasks
run_group("Language") do; @testset verbose=true "Language" include_timed("language.jl"); end
run_group("Numbers") do
    @testset verbose=true "Numbers" begin
        include_timed("numbers.jl")
        include_timed("ffp_contract.jl")
        include_timed("fuse_sincos.jl")
        include_timed("wide_rng.jl")
        include_timed("vector_math.jl")
    end
end
run_group("Strings") do; @testset verbose=true "Strings" include_timed("strings.jl"); end
run_group("Symbols") do; @testset verbose=true "Symbols" include_timed("symbols.jl"); end
run_group("Containers") do; @testset verbose=true "Containers" include_timed("containers.jl"); end
run_group("Tuples") do; @testset verbose=true "Tuples" include_timed("tuples.jl"); end
run_group("Tasks") do; @testset verbose=true "Tasks" include_timed("tasks.jl"); end
run_group("Threads") do; @testset verbose=true "Threads" include_timed("threads.jl"); end
run_group("Processes") do; @testset verbose=true "Processes" include_timed("process.jl"); end
run_group("Filesystem") do; @testset verbose=true "Filesystem" include_timed("files.jl"); end

# Printing
run_group("Print, show, and display") do; @testset verbose=true "Print, show, and display" include_timed("printing.jl"); end

# Libraries that the program calls
run_group("Libraries") do; @testset verbose=true "Libraries" include_timed("libraries.jl"); end
run_group("BLAS and LAPACK in Julia") do; @testset verbose=true "BLAS and LAPACK in Julia" include_timed("linalg_replace.jl"); end
run_group("Regex without PCRE2") do; @testset verbose=true "Regex without PCRE2" include_timed("regex_replace.jl"); end
run_group("MersenneTwister without libdSFMT") do; @testset verbose=true "MersenneTwister without libdSFMT" include_timed("random_replace.jl"); end

# Cross-compilation
@testset verbose=true "Targets for cross-compilation" include_timed("target.jl")

# What is not supported, and what happens then
run_group("Limitations") do; @testset verbose=true "Limitations" include_timed("limitations.jl"); end

# What the others left behind: the state of the process that compiles
run_group("State") do; @testset verbose=true "State" include_timed("state.jl"); end

# A compilation is made of the program, and of nothing that another one left
run_group("Determinism") do; @testset verbose=true "Determinism" include_timed("determinism.jl"); end

# End of Core tests
isempty(FAILED_GROUPS) || error("Core tests failed in: ", join(FAILED_GROUPS, ", "))
