# Single-threaded benchmarks: the same programs compiled by StaticRuntime, compiled by JuliaC, run by Julia, and in C or C++ (clang -O2), compared in time, and in the size of the file.
#
# Usage, from the root of the repository (see `bench/README.md` for what each program does):
#
#     julia +1.14 --project=. bench/singlethreaded/run.jl [options] [programs...]
#
#     programs  names of programs (`fib`, `sieve`, `matmul`, `mandel`, `nbody`, `collatz`, `math`, `trees`, `strings`, `sort`, `hash`). Default: all of them.
#     options   `small`         `small = true` (the smallest file: see `compile_executable`)
#               `optimize`      `optimize = true` (the optimizer of LLVM after the link)
#               `ffp_contract`  `ffp_contract = true` (fused multiplications and additions, as the C has them)
#
# For example, `run.jl sort hash`, `run.jl small`, and `run.jl optimize ffp_contract nbody`.
#
# The time of the compiled program and of the C is the best of five runs of the program as a process (so it includes the start of the process, a few milliseconds). The time of Julia is the best of
# five calls of the same function in a Julia process that has called it once before: it does not include the start of Julia, or the compilation, so it is the time that favors Julia most. The two programs have to print the same
# answer, or the row is marked `!`. JuliaC (`--trim=safe`, with the environment of `bench/juliac/`) makes the same programs, from a copy of `programs.jl` in which `println(` is `Core.println(`: it cannot resolve
# `println` to `stdout`, which is `IO` to it, and with `--trim=unsafe-warn` what it makes crashes. A program that it does not make is left blank (the reason is on the standard error). Its size is that of the bundle with the
# Julia libraries that it needs. The C is compiled with the `clang` of the system (and `clang++` for the programs
# that use the library of C++: the C++ of `strings`, `sort` and `hash` is `std::string`, `std::sort` and `std::unordered_map`, and `trees` is `malloc` and `free`).

using StaticRuntime, Printf

include(joinpath(@__DIR__, "programs.jl"))

const OPTIONS = filter(a -> a in ("small", "optimize", "ffp_contract"), ARGS)
const SELECTED = let asked = filter(a -> !(a in OPTIONS), ARGS), known = [p.name for p in PROGRAMS]
    for a in asked
        a in known || error("`$a` is not a program or an option: the programs are $(join(known, ", ")), and the options are small, optimize and ffp_contract")
    end
    isempty(asked) ? PROGRAMS : [p for p in PROGRAMS if p.name in asked]
end

# the size of a file, in kB
kilobytes(path) = filesize(path) / 1000

# the best of `reps` runs of a program, in seconds, and what it printed
function best_time(cmd::Cmd; reps::Int = 5)
    best = Inf
    output = ""
    for _ in 1:reps
        out = IOBuffer()
        t = @elapsed run(pipeline(cmd; stdout = out))
        best = min(best, t)
        output = strip(String(take!(out)))
    end
    return best, output
end

# The time of the program in Julia: the function `main` of the program, called in a process of Julia that has called it once (compiling it), for the best of `reps` calls, and what it printed.
# (A program that reads `argv` is given one: the pointers of the strings of the arguments.)
function julia_time(p; reps::Int = 5)
    arguments = p.args === C_ARGS ? "(2, pointer(ptrs))" : "([arg])"
    code = """
        include($(repr(joinpath(@__DIR__, "programs.jl"))))
        function measure(arg)
            strings = ["program", arg]
            ptrs = Ptr{UInt8}[pointer(s) for s in strings]
            GC.@preserve strings ptrs begin
                call() = $(nameof(p.main))$arguments
                call()
                best = typemax(Int)
                for _ in 1:$reps
                    t0 = time_ns(); call(); best = min(best, Int(time_ns() - t0))
                end
                println(stderr, "TIME ", best / 1.0e9)
            end
        end
        measure($(repr(string(p.size))))
        """
    out, err = IOBuffer(), IOBuffer()
    process = run(pipeline(ignorestatus(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $code`); stdout = out, stderr = err))
    success(process) || error("Julia failed on the program $(p.name):\n", String(take!(err)))
    time = parse(Float64, split(only(filter(l -> startswith(l, "TIME "), split(String(take!(err)), '\n'))))[2])
    return time, strip(first(split(String(take!(out)), '\n')))
end

function build_static(p, dir)
    kw = (; small = "small" in OPTIONS, optimize = "optimize" in OPTIONS, ffp_contract = "ffp_contract" in OPTIONS)
    return compile_executable(p.main, p.args, dir, string(nameof(p.main)); kw...)
end

# The program that JuliaC makes of `p`: its executable, and the size of the bundle that it is in (all that the program needs), or `nothing` if it does not make it
function build_juliac(p, dir)
    environment = joinpath(@__DIR__, "..", "juliac")
    source = replace(read(joinpath(@__DIR__, "programs.jl"), String), "println(" => "Core.println(")
    call = p.args === C_ARGS ? "strings = [\"program\", args[1]]; ptrs = Ptr{UInt8}[pointer(s) for s in strings]; GC.@preserve strings ptrs $(nameof(p.main))(2, pointer(ptrs))" : "$(nameof(p.main))(args)"
    file = joinpath(dir, "juliac_$(p.name).jl")
    write(file, source, "\nfunction (@main)(args::Vector{String})\n    $call\n    return 0\nend\n")
    bundle = joinpath(dir, "juliac_$(p.name)")
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$environment -e "using JuliaC; JuliaC.main(ARGS)" -- --output-exe $(p.name) --bundle $bundle --trim=safe --experimental --project $environment $file`
    out = IOBuffer()
    success(pipeline(ignorestatus(cmd); stdout = out, stderr = out)) && isfile(joinpath(bundle, "bin", p.name)) || begin
        lines = split(String(take!(out)), '\n')
        println(stderr, "JuliaC did not make `$(p.name)`: ", get(lines, something(findfirst(l -> startswith(l, "Error #"), lines), length(lines)), ""))
        return nothing
    end
    bytes = sum(filesize(joinpath(root, f)) for (root, _, files) in walkdir(bundle) for f in files)
    return joinpath(bundle, "bin", p.name), bytes
end

function build_c(p, dir)
    file, define = p.source
    cpp = endswith(file, ".cpp")
    exe = joinpath(dir, "c_" * p.name)
    flags = isempty(define) ? String[] : ["-D$define"]
    cmd = cpp ? `clang++ -O2 -std=c++11 $flags $(joinpath(@__DIR__, file)) -o $exe` : `clang -O2 $flags $(joinpath(@__DIR__, file)) -o $exe -lm`
    run(cmd)
    return exe
end

function main()
    dir = mktempdir()
    println("$(Sys.CPU_NAME)$(isempty(OPTIONS) ? "" : "; static with " * join(OPTIONS, ", ")); seconds, best of 5")
    @printf("%-8s %-38s %9s %9s %9s %10s %10s %9s %10s\n", "program", "what it does", "C/C++ (s)", "julia (s)", "juliac (s)", "static (s)", "static kB", "C kB", "juliac MB")
    for p in SELECTED
        static = build_static(p, dir)
        c = build_c(p, dir)
        arg = string(p.size)
        ts, os = best_time(`$static $arg`)
        tc, oc = best_time(`$c $arg`)
        tj, oj = julia_time(p)
        juliac = build_juliac(p, dir)
        tjc, ojc = juliac === nothing ? (NaN, oc) : best_time(`$(first(juliac)) $arg`)
        # (what they print is compared without the spaces: `println` of a number and `printf` agree, but the C++ of `hash` prints with another separator in one place)
        normal(x) = replace(x, r"\s+" => " ")
        same = normal(os) == normal(oc) == normal(oj) == normal(ojc)
        number(x, width, format = "%.4g") = isnan(x) ? " "^width : lpad(Printf.format(Printf.Format(format), x), width)
        @printf("%-8s %-38s %9.4g %9.4g %s %10.4g %10.1f %9.1f %s %s\n", p.name, p.description, tc, tj, number(tjc, 10), ts, kilobytes(static), kilobytes(c),
                number(juliac === nothing ? NaN : last(juliac) / 1e6, 10, "%.1f"), same ? "" : "!")
    end
end

main()
