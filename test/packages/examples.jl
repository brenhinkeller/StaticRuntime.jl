# The programs of `examples/` (which the manual explains): each is compiled from its source file, run, and has to print what Julia prints. The example for MPI runs on three processes
# with `mpiexec`; the ones for threads and for SciML with four threads. (The pages of the examples for WebAssembly are built with the manual, see `docs/make.jl`; here the library of the plain page is compared with its Julia code, and its TypeScript is run.)
using Libdl, MPI, SciMLBase, OrdinaryDiffEqTsit5, StaticArrays, UnicodePlots

# (`node_command`: the Node.js 24 or later that WebAssembly with 64-bit memory needs, which is `STATIC_RUNTIME_NODE`, or `node` if it is that new, or fetched: the `node` of a machine can be older)
include(joinpath(dirname(@__DIR__), "cross", "host.jl"))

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

    @testset "executable: counting words" begin
        m = example_module("executable", "words.jl")
        exe = compile_executable(m.main, (Vector{String},), dir, "words")
        text = "the cat and the dog and the bird\nA cat's tale: the end\n"
        julia_code = "include($(repr(joinpath(EXAMPLES_DIRECTORY, "executable", "words.jl")))); exit(main(ARGS))"
        expected = read(pipeline(IOBuffer(text), `$(Base.julia_cmd()) --startup-file=no --color=no --project=$(Base.active_project()) -e $julia_code 3`), String)
        @test startswith(expected, "the         4\n")
        @test read(pipeline(IOBuffer(text), `$exe 3`), String) == expected
    end

    @testset "library: statistics for C" begin
        m = example_module("library", "stats.jl")
        path = compile_shlib(
            [(m.mean_and_deviation, (Ptr{Float64}, Ptr{Float64}, Int)), (m.collatz, (Int,)), (m.smooth, (Ptr{Float64}, Ptr{Float64}, Int, Float64))],
            dir, "libstats",
        )
        lib = Libdl.dlopen(path)
        x = [2.0, 4.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0]
        out = zeros(2)
        ccall(Libdl.dlsym(lib, :mean_and_deviation), Cvoid, (Ptr{Float64}, Ptr{Float64}, Int), out, x, length(x))
        @test out == [sum(x) / length(x), sqrt(sum(v -> (v - 5.0)^2, x) / (length(x) - 1))]
        @test ccall(Libdl.dlsym(lib, :collatz), Int, (Int,), 27) == 111
        smoothed = zeros(length(x))
        ccall(Libdl.dlsym(lib, :smooth), Cvoid, (Ptr{Float64}, Ptr{Float64}, Int, Float64), smoothed, x, length(x), 0.5)
        expected = zeros(length(x))
        GC.@preserve expected x Base.invokelatest(m.smooth, pointer(expected), pointer(x), length(x), 0.5)
        @test smoothed == expected
        # a compiled program that is linked with it, by the folder and the name (on Windows by the file: the linker there looks for more names than this)
        user = example_module("library", "user.jl")
        exe = compile_executable(user.main, (Vector{String},), dir, "user"; cflags = Sys.iswindows() ? `$path` : `-L$dir -lstats`)
        @test read(`$exe 7`, String) == "collatz(7) = 16\n"
        # and Python, on NumPy arrays, where there is that
        python = Sys.which("python3")
        if python !== nothing && success(pipeline(`$python -c "import numpy"`; stderr = devnull))
            @test contains(read(`$python $(joinpath(EXAMPLES_DIRECTORY, "library", "use_stats.py")) $path`, String), "same: True")
        else
            @test_skip false
        end
    end

    @testset "threads: Mandelbrot" begin
        m = example_module("threads", "mandelbrot.jl")
        exe = compile_executable(m.main, (Vector{String},), dir, "mandelbrot"; nthreads = 4)
        compiled = example_lines(`$exe`)
        expected = julia_example_lines("threads", "mandelbrot.jl", 4)
        @test length(compiled) > 30
        # (the last line has the time)
        @test compiled[1:30] == expected[1:30]
        @test startswith(compiled[31], "threads: 4, rendered in ")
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

    @testset "web: the Game of Life, natively, and from TypeScript" begin
        script = joinpath(EXAMPLES_DIRECTORY, "web", "life.jl")
        # (the worlds that `step!` is given have to be as big as the sizes that say so: the default arguments are not)
        native = NativeLibrary(script)
        step = native.signatures[1][1]
        world(trial) = UInt8.(mod.((1:64) .* (trial + 1), 3) .== 0)
        differing = compare_library(native; trials = 8, rtol = 0, inputs = Dict(step => trial -> (zeros(UInt8, 64), world(trial), 8, 8)))
        @test isempty(differing)
        # the module for Node.js of the library that the page has, and the script that uses its types: a glider, for four generations
        node = node_command()
        if node === nothing
            @test_skip false
        else
            site = mkpath(joinpath(dir, "web", "site"))
            WasmLibrary(script; directory = site)
            check = joinpath(dir, "web", "check.ts")
            cp(joinpath(EXAMPLES_DIRECTORY, "web", "check.ts"), check)
            m = example_module("web", "life.jl")
            cells = zeros(UInt8, 64)
            for (x, y) in ((1, 0), (2, 1), (0, 2), (1, 2), (2, 2))
                cells[y * 8 + x + 1] = 1
            end
            expected = String[]
            for generation in 0:4
                push!(expected, "generation $generation: $(Int(sum(cells))) alive, $(join(cells))")
                next = zeros(UInt8, 64)
                GC.@preserve next cells Base.invokelatest(m.step!, pointer(next), pointer(cells), 8, 8)
                cells = next
            end
            @test split(readchomp(`$node $check`), '\n') == expected
        end
    end

    @testset "web_threads: Mandelbrot, natively, and as the library of the page" begin
        script = joinpath(EXAMPLES_DIRECTORY, "web_threads", "mandelbrot.jl")
        m = example_module("web_threads", "mandelbrot.jl")
        width, height = 24, 15
        view = (width, height, -0.65, 0.0, 3.6 / width, 200)
        expected = zeros(Float32, width * height)
        GC.@preserve expected Base.invokelatest(m.render!, pointer(expected), view...)
        @test count(==(-1), expected) > 50 && count(>(0), expected) > 200
        library = NativeLibrary(script)
        lib = Libdl.dlopen(StaticRuntime.files(library).library)
        draw(f, counts, w, h, cr, ci, step, maxit) = ccall(f, Cvoid, (Ptr{Float32}, Int, Int, Float64, Float64, Float64, Int), counts, w, h, cr, ci, step, maxit)
        for name in library.names
            counts = zeros(Float32, width * height)
            draw(Libdl.dlsym(lib, name), counts, view...)
            @test counts ≈ expected
        end
        # the module for Node.js of the library that the page has
        node = node_command()
        if node === nothing
            @test_skip false
        else
            site = mkpath(joinpath(dir, "web_threads"))
            WasmLibrary(script; directory = site, nthreads = 4)
            write(joinpath(site, "call.mjs"), """
                import { load } from './mandelbrot.mjs';
                const library = await load();
                for (const render of [library.render_, library.render_threads_]) {
                  const counts = new Float32Array($(width * height));
                  render(counts, $(join(view, ", ")));
                  console.log(counts.join(' '));
                }
                """)
            pictures = split(readchomp(`$node $(joinpath(site, "call.mjs"))`), '\n')
            @test length(pictures) == 2 && all(p -> parse.(Float32, split(p)) ≈ expected, pictures)
        end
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
