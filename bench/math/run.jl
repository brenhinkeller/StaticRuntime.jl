# Scalar elementary functions: the time of one call (nanoseconds) of the executables (static, and static+opt with `optimize = true`), of Julia, and of the C library
# (clang -O3), and the checksums, which are compared. `julia +1.14 --project=. bench/math/run.jl [Float64 only]`
using StaticRuntime, Printf
include(joinpath(@__DIR__, "kernels.jl"))

main(argc::Int, argv::Ptr{Ptr{UInt8}}) = (run_math(zeros(N)); Int32(0))

function parse_report(text)
    d = Dict{String, Tuple{Float64, Float64}}()
    for line in split(text, '\n')
        f = split(line)
        length(f) == 3 && (d[f[1]] = (parse(Float64, f[2]), parse(Float64, f[3])))
    end
    return d
end

function main_run()
    dir = mktempdir()
    results = Dict{String, Dict{String, Tuple{Float64, Float64}}}()
    for (label, kw) in (("static", (;)), ("static+opt", (; optimize = true)))
        exe = StaticRuntime.compile_executable(main, (Int, Ptr{Ptr{UInt8}}), dir, "math_" * replace(label, "+" => "_"); nthreads = 0, gc = true, kw...)
        results[label] = parse_report(read(`$exe`, String))
    end
    io = IOBuffer()
    run_math_to_io(io) = redirect_stdout(() -> run_math(zeros(N)), io)
    # (Julia: in this process, with what it prints read back)
    pipe = Pipe()
    redirect_stdout(pipe) do
        run_math(zeros(N))
        close(pipe.in)
    end
    results["julia"] = parse_report(read(pipe, String))
    cexe = joinpath(dir, "kernels_c")
    run(`clang -O3 $(joinpath(@__DIR__, "kernels.c")) -o $cexe -lm`)
    results["C"] = parse_report(read(`$cexe`, String))
    @printf("%-8s %9s %11s %9s %9s\n", "ns/call", "static", "static+opt", "julia", "C")
    for (name, _...) in OPS
        t(l) = first(get(results[l], name, (NaN, NaN)))
        ref = last(get(results["julia"], name, (NaN, NaN)))
        same = all(l -> isapprox(last(get(results[l], name, (NaN, NaN))), ref; rtol = 1.0e-6), ("static", "static+opt", "C"))
        @printf("%-8s %9.3g %11.3g %9.3g %9.3g %s\n", name, t("static"), t("static+opt"), t("julia"), t("C"), same ? "" : "!")
    end
end
main_run()
