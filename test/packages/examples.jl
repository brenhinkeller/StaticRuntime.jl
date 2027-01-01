# The programs of `examples/` (which the manual explains): each is compiled from its source file, run, and has to print what Julia prints. The example for MPI runs on three processes
# with `mpiexec`; the ones for threads and for SciML with four threads. (The two examples for WebAssembly are built with the manual, see `docs/make.jl`.)
using MPI, SciMLBase, OrdinaryDiffEqTsit5, StaticArrays, UnicodePlots

const EXAMPLES_DIRECTORY = joinpath(dirname(dirname(@__DIR__)), "examples")

# the module of an example: its file, included as it is (the files define `main`; the one of SciML compiles only when it is the program that is run)
function example_module(directory::AbstractString, file::AbstractString)
    m = Module(:Example)
    Base.include(m, joinpath(EXAMPLES_DIRECTORY, directory, file))
    return m
end

# what `cmd` prints (standard output), lines, or "ERROR ..." if it fails
function example_lines(cmd)
    out = try
        read(pipeline(ignorestatus(cmd), stderr = devnull), String)
    catch err
        "ERROR " * string(err)
    end
    return split(out, '\n')
end

# the lines that Julia prints for `main` of a file of the examples, run with `threads` threads, under `launcher` (`mpiexec -n 3`, or nothing)
function julia_example_lines(directory::AbstractString, file::AbstractString, threads::Int, launcher::Cmd = ``)
    code = "include($(repr(joinpath(EXAMPLES_DIRECTORY, directory, file)))); main(String[])"
    return example_lines(`$launcher $(Base.julia_cmd()) --color=no --project=$(Base.active_project()) --threads=$threads -e $code`)
end

@testset "Examples" begin
    dir = mktempdir()

    @testset "threads: Mandelbrot" begin
        m = example_module("threads", "mandelbrot.jl")
        exe = compile_executable(m.main, (Vector{String},), dir, "mandelbrot"; nthreads = 4)
        compiled = example_lines(`$exe`)
        expected = julia_example_lines("threads", "mandelbrot.jl", 4)
        @test length(compiled) > 36
        # (the last line has the time)
        @test compiled[1:36] == expected[1:36]
        @test startswith(compiled[37], "threads: 4, rendered in ")
    end

    @testset "MPI: heat" begin
        m = example_module("mpi", "heat.jl")
        exe = compile_executable(m.main, (Vector{String},), dir, "heat")
        mpiexec = MPI.mpiexec()
        compiled = example_lines(`$mpiexec -n 3 $exe`)
        expected = julia_example_lines("mpi", "heat.jl", 1, `$mpiexec -n 3`)
        @test startswith(compiled[1], "processes: 3, heat: ")
        @test compiled == expected
    end

    @testset "SciML: the example of the README" begin
        m = example_module("sciml", "lorenz_plot.jl")
        exe = compile_executable(m.main, (Vector{String},), dir, "lorenz_plot")
        compiled = example_lines(`$exe 28`)
        code = "include($(repr(joinpath(EXAMPLES_DIRECTORY, "sciml", "lorenz_plot.jl")))); main([\"28\"])"
        expected = example_lines(`$(Base.julia_cmd()) --color=no --project=$(Base.active_project()) -e $code`)
        @test any(contains("Lorenz attractor, ρ = 28.0"), compiled)
        @test compiled == expected
    end

    @testset "SciML: the Lorenz system on four threads" begin
        m = example_module("sciml", "native.jl")
        exe = compile_executable(m.main, (Vector{String},), dir, "lorenz"; nthreads = 4)
        compiled = example_lines(`$exe`)
        expected = julia_example_lines("sciml", "native.jl", 4)
        @test any(startswith("   10.0 ┤"), compiled)
        @test compiled == expected
    end
end
