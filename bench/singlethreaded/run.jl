# Single-threaded benchmarks: the same programs compiled by StaticRuntime, compiled by JuliaC, run by Julia, and in C or C++ (clang -O2), compared in time, and in the size of the file.
#
# Usage, from the root of the repository (see `bench/README.md` for what each program does):
#
#     julia +1.14 --project=. bench/singlethreaded/run.jl [options] [programs...]
#
#     programs  names of programs (`fib`, `sieve`, `matmul`, `mandel`, `nbody`, `collatz`, `math`, `trees`, `strings`, `sort`, `hash`). Default: all of them.
#     options   `small`         `small = true` (the smallest file: see `compile_executable`)
#               `optimize`      add a column `static+opt`, made with `optimize = true` (`:O2` and the options that change the digits; the default of the column `static` is `:auto`, which is `:O2`)
#               `O3`            `optimize = :O3` (the pipeline `O3` of the optimizer in place of `O2`)
#               `ffp_contract`  `ffp_contract = true` (fused multiplications and additions, as the C has them)
#               `update`        write the rows that were measured into the table of `bench/README.md` (with `optimize`, and no other option: every column of the table is of its own). The columns that are printed are in the order of that table.
#
# For example, `run.jl sort hash`, `run.jl small`, and `run.jl optimize ffp_contract nbody`.
#
# The time of the compiled program and of the C is the mean of thirty-two runs of the program as a process, after one that is not timed (so it includes the start of the process, a few milliseconds). The time of Julia is the mean of
# thirty-two calls of the same function in a Julia process that has called it once before: it does not include the start of Julia, or the compilation, so it is the time that favors Julia most. The two programs have to print the same
# answer, or the row is marked `!`. JuliaC (`--trim=safe`, with the environment of `bench/juliac/`) makes the same programs, from a copy of `programs.jl` in which `println(` is `Core.println(`: it cannot resolve
# `println` to `stdout`, which is `IO` to it, and with `--trim=unsafe-warn` what it makes crashes. A program that it does not make is left blank (the reason is on the standard error). Its size is that of the bundle with the
# Julia libraries that it needs. The C is compiled with the `clang` of the system (and `clang++` for the programs
# that use the library of C++: the C++ of `strings`, `sort` and `hash` is `std::string`, `std::sort` and `std::unordered_map`, and `trees` is `malloc` and `free`).

using StaticRuntime, Printf
include(joinpath(@__DIR__, "..", "tables.jl"))

include(joinpath(@__DIR__, "programs.jl"))

const OPTIONS = filter(a -> a in ("small", "optimize", "O3", "ffp_contract", "update"), ARGS)
const UPDATE = "update" in OPTIONS
const README = joinpath(@__DIR__, "..", "README.md")
# (the table of the page is written by the tool that measured it: of every column, so with `optimize` (a column of its own), and with the default keywords of the others)
UPDATE && !(issetequal(OPTIONS, ["optimize", "update"])) && error("`update` writes the table of reference results, which has the column of `optimize` and the default keywords of the others: `run.jl optimize update ...`")
const SELECTED = let asked = filter(a -> !(a in OPTIONS), ARGS), known = [p.name for p in PROGRAMS]
    for a in asked
        a in known || error("`$a` is not a program or an option: the programs are $(join(known, ", ")), and the options are small, optimize, O3, ffp_contract and update")
    end
    isempty(asked) ? PROGRAMS : [p for p in PROGRAMS if p.name in asked]
end

# the number of runs that a time is the mean of (each after one that is not timed)
const REPS = 32

# the size of a file, in kB
kilobytes(path) = filesize(path) / 1000

# the mean of `reps` runs of a program (after one that is not timed), in seconds, and what it printed
function mean_time(cmd::Cmd; reps::Int = REPS)
    output = strip(read(cmd, String))
    total = 0.0
    for _ in 1:reps
        out = IOBuffer()
        total += @elapsed run(pipeline(cmd; stdout = out))
        output = strip(String(take!(out)))
    end
    return total / reps, output
end

# The time of the program in Julia: the function `main` of the program, called in a process of Julia that has called it once (compiling it), for the mean of `reps` calls, and what it printed.
# (A program that reads `argv` is given one: the pointers of the strings of the arguments.)
function julia_time(p; reps::Int = REPS)
    arguments = p.args === C_ARGS ? "(2, pointer(ptrs))" : "([arg])"
    code = """
        include($(repr(joinpath(@__DIR__, "programs.jl"))))
        function measure(arg)
            strings = ["program", arg]
            ptrs = Ptr{UInt8}[pointer(s) for s in strings]
            GC.@preserve strings ptrs begin
                call() = $(nameof(p.main))$arguments
                call()
                total = 0
                for _ in 1:$reps
                    t0 = time_ns(); call(); total += Int(time_ns() - t0)
                end
                println(stderr, "TIME ", total / $reps / 1.0e9)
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

# The program of `p` made by StaticRuntime with the options that were asked for (`optimize = true` for the column `static+opt`, which is made by it and not by an option)
function build_static(p, dir; optimize = "O3" in OPTIONS ? :O3 : :auto)
    kw = (; small = "small" in OPTIONS, optimize, ffp_contract = "ffp_contract" in OPTIONS)
    return compile_executable(p.main, p.args, mkpath(joinpath(dir, "static_$(optimize)")), string(nameof(p.main)); kw...)
end

# The program that JuliaC makes of `p`: its executable, and the size of the bundle that it is in (all that the program needs), or `nothing` if it does not make it
# (the bundle is the executable and the libraries of Julia that it needs, which `--trim=safe` does not make smaller: it takes code out of the executable)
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
    # (a link to a library is not counted again: `filesize` of one is the size of the file that it is to, and the libraries of Julia have several each)
    bytes = sum(filesize(path) for (root, _, files) in walkdir(bundle) for f in files for path in (joinpath(root, f),) if !islink(path))
    return joinpath(bundle, "bin", p.name), bytes
end

# The C or C++ of `p`: with `clang -O2`, or with the flags that make it faster (`tuned`: the instructions of this machine, and `-ffast-math`, which may change the answers: a row ends in `~` if it does)
function build_c(p, dir; tuned::Bool = false)
    file, define = p.source
    cpp = endswith(file, ".cpp")
    exe = joinpath(dir, (tuned ? "ct_" : "c_") * p.name)
    flags = isempty(define) ? String[] : ["-D$define"]
    optimization = tuned ? ["-O2", "-march=native", "-ffast-math"] : ["-O2"]
    cmd = cpp ? `clang++ $optimization -std=c++11 $flags $(joinpath(@__DIR__, file)) -o $exe` : `clang $optimization $flags $(joinpath(@__DIR__, file)) -o $exe -lm`
    run(cmd)
    return exe
end

function main()
    dir = mktempdir()
    with_opt = "optimize" in OPTIONS
    shown = [k for k in keys(TIME_COLUMNS) if with_opt || !(k in (:opt,))]
    UPDATE && check_rows(README, [readme_prefix(p.name) for p in SELECTED])
    options = filter(!in(("update", "optimize")), OPTIONS)
    println("$(Sys.CPU_NAME)$(isempty(options) ? "" : "; static with " * join(options, ", ")); seconds, mean of $REPS")
    # (the columns are in the order of the tables: `TIME_COLUMNS` of `bench/tables.jl`, then the sizes of the files)
    labels = [k === :c ? "C/C++ (s)" : "$(TIME_COLUMNS[k].name) (s)" for k in shown]
    println(rpad("program", 8), " ", rpad("what it does", 38), " ", join((lpad(l, 14) for l in labels), " "), " ", lpad("C kB", 9), " ", lpad("static kB", 10), " ", lpad("juliac kB", 10), " ", lpad("bundle MB", 10))
    rows = Pair{String, String}[]
    for p in SELECTED
        static = build_static(p, dir)
        static_opt = with_opt ? build_static(p, dir; optimize = true) : nothing
        c = build_c(p, dir)
        ctuned = build_c(p, dir; tuned = true)
        arg = string(p.size)
        ts, os = mean_time(`$static $arg`)
        tso, oso = with_opt ? mean_time(`$static_opt $arg`) : (NaN, os)
        tc, oc = mean_time(`$c $arg`)
        tct, oct = mean_time(`$ctuned $arg`)
        tj, oj = julia_time(p)
        juliac = build_juliac(p, dir)
        tjc, ojc = juliac === nothing ? (NaN, oc) : mean_time(`$(first(juliac)) $arg`)
        # (what they print is compared without the spaces: `println` of a number and `printf` agree, but the C++ of `hash` prints with another separator in one place)
        normal(x) = replace(x, r"\s+" => " ")
        same = normal(os) == normal(oc) == normal(oj) == normal(ojc) && normal(oso) == normal(oc)
        # (what each column is, by its name: the numbers that are printed and written are from this)
        times = (c = tc, copt = tct, static = ts, opt = tso, julia = tj, juliac = tjc)
        sizes = (c = kilobytes(c), static = kilobytes(static), juliac_exe = juliac === nothing ? NaN : kilobytes(first(juliac)), juliac = juliac === nothing ? NaN : last(juliac) / 1e6)
        number(x, format = "%.4g") = isnan(x) ? "" : Printf.format(Printf.Format(format), x)
        cells = [lpad(number(getfield(times, k)), 14) for k in shown]
        println(rpad(p.name, 8), " ", rpad(p.description, 38), " ", join(cells, " "), " ", lpad(number(sizes.c, "%.1f"), 9), " ", lpad(number(sizes.static, "%.1f"), 10), " ", lpad(number(sizes.juliac_exe, "%.1f"), 10), " ", lpad(number(sizes.juliac, "%.1f"), 10), " ",
                (same ? "" : "!") * (normal(oct) == normal(oc) ? "" : "~"))
        if UPDATE
            any(isnan, values(sizes)) || any(isnan, values(times)) ? println(stderr, "not written: $(p.name) has a time or a size that is missing") : push!(rows, readme_prefix(p.name) => readme_row(p.name, times, sizes))
        end
    end
    UPDATE && (replace_rows!(README, rows); println(stderr, "wrote $(length(rows)) rows of $README"))
end

main()
