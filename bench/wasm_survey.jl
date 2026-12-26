# What of the tests works for WebAssembly: `julia bench/wasm_survey.jl <report.tsv> <file of test/core or test/packages>...` runs the cases of `check_cases` in those files as programs for
# `wasm64-unknown-unknown` (compiled here, run with Node.js 24 or later: `STATIC_RUNTIME_NODE`), and compares what they do with what they do in Julia, as the tests do for the host.
# A line is added to the report for each case: `file<TAB>case<TAB>status<TAB>detail`, with the status of `static_status` (`ok`, `compile_error`, `link_error`, `runtime_error`, `mismatch`).
# `julia bench/wasm_survey.jl classify <report.tsv>...` groups the reasons in a report. (The cases that are not made of `check_cases`, and the tests of the compiler itself, are not run.)

# Groups the reasons in a report (the cases that are not `ok`): the count of each status, and the cases of each reason
function classify(paths)
    rows = [split(l, '\t'; limit = 4) for p in paths for l in eachline(p) if count('\t', l) >= 3]
    counts = Dict{String, Int}()
    for r in rows; counts[r[3]] = get(counts, r[3], 0) + 1; end
    println(length(rows), " cases: ", join(("$k $v" for (k, v) in sort(collect(counts); by = last, rev = true)), ", "))
    reasons = Dict{String, Vector{String}}()
    for r in rows
        r[3] == "ok" && continue
        d = r[4]
        key = if (m = match(r"the program uses (`[^`]+`(?:, `[^`]+`)*)", d)) !== nothing
            "needs host function(s): " * m.captures[1]
        elseif occursin("Float16", d); "Float16 vectors"
        elseif (m = match(r"(LoadError|MethodError|ErrorException|ArgumentError|Dynamic behavior[^.]*|undefined symbol[^.]*|unsupported[^.]*)", d)) !== nothing
            string(r[3], ": ", first(m.match, 70))
        else
            string(r[3], ": ", first(d, 70))
        end
        push!(get!(reasons, key, String[]), r[1] * ":" * r[2])
    end
    for (k, v) in sort(collect(reasons); by = x -> -length(x[2]))
        println("\n", length(v), "  ", k)
        for c in first(v, 4); println("     ", c); end
    end
end

if first(ARGS) == "classify"
    classify(ARGS[2:end])
    exit()
end


using Test, Random, Printf, Libdl, Unicode, LLVM
using StaticRuntime
const ROOT = normpath(joinpath(@__DIR__, "..", "test"))
include(joinpath(ROOT, "helpers.jl"))

const REPORT = ARGS[1]
const FILES = ARGS[2:end]
const CURRENT = Ref("")
const SURVEY_OPTIONS = (; target = "wasm64-unknown-unknown", gc = true)

function check_cases(cases; broken = (), folded_ok = (), batch::Bool = true, chunk::Int = 24, kwargs...)
    named = [c isa Pair ? c : string(nameof(c)) => c for c in cases]
    todo = [i for i in eachindex(named) if !(named[i][1] in broken)]
    for group in Iterators.partition(todo, batch ? chunk : 1)
        fs = Function[named[i][2] for i in group]
        statuses = try
            StaticRuntime.static_status_batch(fs; merge(NamedTuple(kwargs), SURVEY_OPTIONS)...)
        catch e
            [(:survey_error, sprint(showerror, e)) for _ in fs]
        end
        open(REPORT, "a") do io
            for (i, (status, detail)) in zip(group, statuses)
                println(io, join((CURRENT[], named[i][1], status, first(replace(string(detail), r"\s+" => " "), 400)), '\t'))
            end
        end
    end
    return nothing
end

for file in FILES
    CURRENT[] = basename(file)
    @info "survey" file
    try
        @testset "$file" include(abspath(file))
    catch e
        open(REPORT, "a") do io
            println(io, join((CURRENT[], "(the file)", "survey_error", first(replace(sprint(showerror, e), r"\s+" => " "), 400)), '\t'))
        end
    end
end
