# Multithreaded benchmarks: the same kernels run four ways, and compared.
#
#   static   an executable compiled by StaticRuntime (`nthreads = N`, with the collector)
#   julia    the same Julia code, run by `julia -tN`
#   juliac   the same Julia code, made into an executable by JuliaC (`--trim=safe`), run with JULIA_NUM_THREADS=N
#   C        the same kernel written in C with OpenMP (OMP_NUM_THREADS=N)
#
# Usage, from the root of the repository (see `bench/README.md` for what each kernel does):
#
#     julia +1.14 --project=. bench/multithreaded/run.jl [optimize] [ffp_contract] [reassoc] [kernels...] [threads...]
#
#     kernels  names of kernels, or of the groups `runtime` (tasks, locks, allocation, atomics and simple loops) and `science`
#              (kernels shaped like simulations and models). Default: all of them.
#     threads  the thread counts to try (default: 1 2 4 8 10)
#
#     optimize      also compile the static executable with `optimize = true` (the optimizer of LLVM after the link, and `ffp_contract`), in an added column `static+opt`
#     reassoc       compile the static executable with `reassoc = true` (reordered floating-point operations: vectorized sums)
#     ffp_contract  compile the static executable with `ffp_contract = true` (fused multiplications and additions, which clang does by default)
#
# For example, `run.jl science 1 8`, `run.jl locked atomic 4` and `run.jl optimize science 1 4 8` and `run.jl ffp_contract lorenz md 1`.
#
# Each time is the mean of sixteen runs inside one process (after one that is not timed), so the start-up of the process, and the compilation (of Julia
# or of StaticRuntime), are not counted. Every kernel also prints a checksum, which this tool compares between the ways
# (a mismatch is marked `!`), so that a program that is fast because it does less work is noticed.
#
# JuliaC is given each kernel as a program of its own (a kernel that it does not make is left blank, and the reason is on the standard error), from a copy of `kernels.jl` that prints
# with `Core.print`, as it cannot resolve `println` to `stdout` (see `bench/singlethreaded/run.jl`). Its environment is `bench/juliac/`.
#
# The C is compiled with the `clang` of the system and the `libomp` of the artifacts of Julia (`LLVMOpenMP_jll`, which
# has to be installed in the depot: `using LLVMOpenMP_jll` once). The three programs are the same algorithm, but they
# are not the same code: C and OpenMP schedule loops in their own way, and the kernels that compare the runtimes
# (tasks, locks) are the ones where that matters most.

using StaticRuntime, Printf

const KERNELS_FILE = joinpath(@__DIR__, "kernels.jl")
include(KERNELS_FILE)

const GROUPS = Dict("runtime" => RUNTIME_KERNELS, "science" => SCIENCE_KERNELS)

# the kernels that were asked for, in the order of the file
const FFP_CONTRACT = "ffp_contract" in ARGS
const REASSOC = "reassoc" in ARGS
const OPTIMIZE = "optimize" in ARGS
const SELECTED = let words = filter(a -> tryparse(Int, a) === nothing && !(a in ("ffp_contract", "optimize", "reassoc")), ARGS)
    known = (RUNTIME_KERNELS..., SCIENCE_KERNELS...)
    asked = Symbol[]
    for w in words
        if haskey(GROUPS, w)
            append!(asked, GROUPS[w])
        elseif Symbol(w) in known
            push!(asked, Symbol(w))
        else
            error("`$w` is not a kernel or a group: the kernels are $(join(known, ", ")), and the groups are $(join(sort!(collect(keys(GROUPS))), ", "))")
        end
    end
    isempty(asked) ? known : Tuple(k for k in known if k in asked)
end
const KERNELS = String[string(k) for k in SELECTED]
# (a tuple of `Val`s of the types of its values: `run_kernel` has a method for each)
const VALS = Tuple(Val(k) for k in SELECTED)

# the lines `name seconds checksum` that a kernel file prints
function parse_report(text)
    d = Dict{String, Tuple{Float64, Float64}}()
    for line in split(text, '\n')
        f = split(line)
        length(f) == 3 && f[1] in KERNELS && (d[f[1]] = (parse(Float64, f[2]), parse(Float64, f[3])))
    end
    return d
end

function static_times(nt::Int, dir; optimize::Bool = false)
    main = StaticRuntime.make_main(() -> (run_all(nt, VALS); 0))
    exe = StaticRuntime.compile_executable(main, (Int, Ptr{Ptr{UInt8}}), dir, "bench_$(nt)$(optimize ? "_opt" : "")"; nthreads = nt, gc = true, ffp_contract = FFP_CONTRACT ? true : :auto, reassoc = REASSOC, optimize)
    return parse_report(read(`$exe`, String))
end

function julia_times(nt::Int)
    code = "include($(repr(KERNELS_FILE))); run_all($nt, Tuple(Val(k) for k in $(repr(SELECTED))))"
    return parse_report(read(`$(Base.julia_cmd()) -t$nt --startup-file=no -e $code`, String))
end

# The executables that JuliaC makes of the kernels (`nothing` for one that it does not make): they are the same for all the numbers of threads, which a run of one is given
function juliac_executables(dir)
    environment = joinpath(@__DIR__, "..", "juliac")
    source = replace(read(KERNELS_FILE, String), "println(name, \" \", t / 1.0e9, \" \", r)" => "Core.print(name); Core.print(\" \"); Core.print(t / 1.0e9); Core.print(\" \"); Core.println(r)")
    return Dict{String, Union{Nothing, String}}(map(KERNELS) do k
        file = joinpath(dir, "juliac_$k.jl")
        write(file, source, "\nfunction (@main)(args::Vector{String})\n    run_all(parse(Int, args[1]), (Val(:$k),))\n    return 0\nend\n")
        bundle = joinpath(dir, "juliac_$k")
        out = IOBuffer()
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$environment -e "using JuliaC; JuliaC.main(ARGS)" -- --output-exe $k --bundle $bundle --trim=safe --experimental --project $environment $file`
        ok = success(pipeline(ignorestatus(cmd); stdout = out, stderr = out)) && isfile(joinpath(bundle, "bin", k))
        if !ok
            lines = split(String(take!(out)), '\n')
            println(stderr, "JuliaC did not make `$k`: ", get(lines, something(findfirst(l -> startswith(l, "Error #"), lines), length(lines)), ""))
        end
        k => (ok ? joinpath(bundle, "bin", k) : nothing)
    end)
end

function juliac_times(nt::Int, executables)
    d = Dict{String, Tuple{Float64, Float64}}()
    for k in KERNELS
        exe = executables[k]
        exe === nothing && continue
        merge!(d, parse_report(read(setenv(`$exe $nt`, "JULIA_NUM_THREADS" => string(nt)), String)))
    end
    return d
end

function c_times(nt::Int, dir)
    artifacts = joinpath(DEPOT_PATH[1], "artifacts")
    omp = filter(d -> isfile(joinpath(d, "lib", "libomp.dylib")) || isfile(joinpath(d, "lib", "libomp.so")), isdir(artifacts) ? readdir(artifacts; join = true) : String[])
    isempty(omp) && error("no libomp in $artifacts: run `using LLVMOpenMP_jll` once to install it")
    omp = first(omp)
    exe = joinpath(dir, "bench_c")
    isfile(exe) || run(`clang -O3 -Xpreprocessor -fopenmp -I$(joinpath(omp, "include")) $(joinpath(@__DIR__, "kernels.c")) -o $exe -L$(joinpath(omp, "lib")) -lomp -lm -Wl,-rpath,$(joinpath(omp, "lib"))`)
    return parse_report(read(setenv(`$exe $KERNELS`, "OMP_NUM_THREADS" => string(nt)), String))
end

# How close the checksums of the three have to be (relative). The default is that of sums of floating point numbers that the threads add in different orders.
# The others differ for a reason that is not an error: the random numbers of each language are its own (an estimate, not an equal value), and
# the C that clang makes fuses multiplications and additions where Julia does not, which moves a few points of the boundary of the Mandelbrot set by one iteration.
const TOLERANCE = Dict("monte_carlo" => 1.0e-2, "ising" => 1.0e-1, "mandelbrot" => 1.0e-4)
agree(k::String, a, b) = isapprox(a, b; rtol = get(TOLERANCE, k, 1.0e-6))

function main()
    counts = [parse(Int, a) for a in ARGS if tryparse(Int, a) !== nothing]
    isempty(counts) && (counts = [1, 2, 4, 8, 10])
    dir = mktempdir()
    juliac = juliac_executables(dir)
    println("$(Sys.CPU_NAME), $(Sys.CPU_THREADS) hardware threads$(FFP_CONTRACT ? ", static with ffp_contract" : ""); seconds, mean of 16 runs")
    @printf("%-8s %-12s %10s %s%10s %10s %10s\n", "threads", "kernel", "static", OPTIMIZE ? @sprintf("%10s ", "static+opt") : "", "julia", "juliac", "C")
    for nt in counts
        s = static_times(nt, dir); o = OPTIMIZE ? static_times(nt, dir; optimize = true) : s
        j = julia_times(nt); jc = juliac_times(nt, juliac); c = c_times(nt, dir)
        for k in KERNELS
            ts, to, tj, tjc, tc = (first(get(x, k, (NaN, NaN))) for x in (s, o, j, jc, c))
            # (a kernel that JuliaC did not make has no checksum to compare)
            same(x) = haskey(x, k) && agree(k, x[k][2], s[k][2])
            ok = all(x -> haskey(x, k), (s, o, j, c)) && all(same, (o, j, c)) && (!haskey(jc, k) || same(jc))
            number(x) = isnan(x) ? " "^10 : @sprintf("%10.4g", x)
            @printf("%-8d %-12s %s %s%s %s %s %s\n", nt, k, number(ts), OPTIMIZE ? number(to) * " " : "", number(tj), number(tjc), number(tc), ok ? "" : "!")
        end
    end
end

main()
