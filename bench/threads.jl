# Times of the same kernels (`bench/threads/kernels.jl`) in executables of StaticRuntime, in Julia, and in C with OpenMP, for several numbers of threads. A tool to run by hand:
#
#     julia +1.14 --project=. bench/threads.jl [threads...]        # default: 1 2 4 8 10
#
# The seconds are the best of 5 runs within the process (what it takes to start is not counted). The C is compiled with the clang of the system and the arm64 libomp of the artifacts of Julia (`LLVMOpenMP_jll`).

using StaticRuntime, Printf

include(joinpath(@__DIR__, "threads", "kernels.jl"))

const KERNELS = ["compute", "many_tasks", "allocating", "stream", "matmul", "pfib", "atomic", "locked", "monte_carlo"]

function parse_report(text)
    d = Dict{String, Float64}()
    for line in split(text, '\n')
        f = split(line)
        length(f) == 3 && f[1] in KERNELS && (d[f[1]] = parse(Float64, f[2]))
    end
    return d
end

function static_times(nt::Int, dir)
    f = nt == 1 ? () -> (run_all(1); 0) : () -> (run_all(nt); 0)
    main = StaticRuntime.make_main(f)
    exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), dir, "bench_$(nt)"; nthreads = nt, gc = true)
    return parse_report(read(`$exe`, String))
end

function julia_times(nt::Int)
    code = "include($(repr(joinpath(@__DIR__, "threads", "kernels.jl")))); run_all($nt)"
    return parse_report(read(`$(Base.julia_cmd()) -t$nt --startup-file=no -e $code`, String))
end

function c_times(nt::Int, dir)
    omp = first(filter(d -> isfile(joinpath(d, "lib", "libomp.dylib")), readdir(joinpath(DEPOT_PATH[1], "artifacts"); join = true)))
    exe = joinpath(dir, "bench_c")
    isfile(exe) || run(`clang -O3 -Xpreprocessor -fopenmp -I$(joinpath(omp, "include")) $(joinpath(@__DIR__, "threads", "bench.c")) -o $exe -L$(joinpath(omp, "lib")) -lomp -Wl,-rpath,$(joinpath(omp, "lib"))`)
    return parse_report(read(setenv(`$exe`, "OMP_NUM_THREADS" => string(nt)), String))
end

function main(args)
    counts = isempty(args) ? [1, 2, 4, 8, 10] : parse.(Int, args)
    dir = mktempdir()
    println("threads  kernel       static(s)   julia(s)    C+OpenMP(s)")
    for nt in counts
        s = static_times(nt, dir); j = julia_times(nt); c = c_times(nt, dir)
        for k in KERNELS
            @printf("%-8d %-12s %-11.4g %-11.4g %-11.4g\n", nt, k, s[k], j[k], c[k])
        end
    end
end

main(ARGS)
