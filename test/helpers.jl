# Helpers that the tests share: a program is compiled to an executable, and has to give what Julia gives for the same code.

using Test, Random, Printf, Libdl
using LLVM # (tests read modules: the helpers are also run in a module of their own, `test/packages/runtests.jl`, which has only what is here)
using StaticRuntime

# `include` of a file of the tests that is timed (`TEST_TIMING=1` prints the times at the end of `runtests.jl`; `TEST_PROGRESS=1` says to the error output which file is being run, which is what shows where a run
# that has no output yet is: the standard output is not flushed when it is a file)
const FILE_TIMES = Pair{String, Float64}[]
function include_timed(path::AbstractString)
    isempty(get(ENV, "TEST_PROGRESS", "")) || (println(stderr, "TEST_PROGRESS ", path); flush(stderr))
    t0 = time()
    include(path)
    push!(FILE_TIMES, path => time() - t0)
    return nothing
end

const ENTRY_TYPES = (Int, Ptr{Ptr{UInt8}})

"""
    compile_main(f; kwargs...) -> path

Compile the zero-argument `f` as the program that prints its result (see `make_main`), and return the path of the executable.
"""
function compile_main(f; kwargs...)
    main = StaticRuntime.make_main(f)
    return compile_executable(main, ENTRY_TYPES, mktempdir(), string(nameof(main)); kwargs...)
end

# what the program of `f` writes to its standard output (including the result, in the last line)
compiled_stdout(f; kwargs...) = read(`$(compile_main(f; kwargs...))`, String)

# what the program of `f` writes to its standard error
function stderr_of(f; kwargs...)
    err = IOBuffer()
    run(pipeline(`$(compile_main(f; kwargs...))`; stdout = devnull, stderr = err))
    return String(take!(err))
end

# compile `main(argc, argv)`, run it, and return what it prints
function run_main(main; dir = mktempdir(), kwargs...)
    exe = compile_executable(main, ENTRY_TYPES, dir, string(nameof(main)); kwargs...)
    return readchomp(`$exe`)
end

# The exit status and the standard error of a program that is expected to fail (what it says when it stops is not for the log of the tests)
function run_main_failing(main; dir = mktempdir())
    exe = compile_executable(main, ENTRY_TYPES, dir, string(nameof(main)))
    out, err = tempname(), tempname()
    p = run(ignorestatus(pipeline(`$exe`; stdout = out, stderr = err)))
    return p.exitcode, read(err, String)
end

# a value that the compiler does not know the type of
any_value(x) = Base.inferencebarrier(x)
# (a value that comes through `any_value` or `Base.inferencebarrier` has a type that the compiler is not told of: the types of such values in the
# tests are registered, as a program has to register what comes from where the compiler does not see)
const COMMON_CANDIDATES = (Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128, Float16, Float32, Float64, String, Char, Symbol, Bool, Nothing, Missing)
# What the tests register is for them: the types that calls are made over and what `@assume` states apply to every compilation after, so the tests of a package are not to see what the tests of
# another registered (the programs of one package were compiled over the types of the packages before it in the same process, which differs between the whole run and a run of one file). This sets what is registered to the
# types that the tests have in common, and to nothing else. (What packages register where they are loaded is not touched: the replacements and the types that are noted. The patterns of a `Regex` that a program makes are not registered: the compilation is given them with `regexes`.)
function reset_registrations!()
    StaticRuntime.clear_dispatch_candidates!(COMMON_CANDIDATES...)
    StaticRuntime.clear_assumptions!()
    return nothing
end
reset_registrations!()

# A number that is `x`, and that neither Julia nor LLVM can know when compiling (it is added to the top bit of the clock, which is zero until the year 2262). A program whose values are
# constants is run by the compiler, and what is compiled is a print of the answer: so what a case has to run (an exception, an allocation, a loop) has to depend on a number like this.
opaque(x::Integer) = x + oftype(x, time_ns() >> 63)
opaque(x::AbstractFloat) = x + oftype(x, time_ns() >> 63)
# (a value that is chosen when the program runs, between `x` and another: the clock is not at 2262 yet)
opaque(x::Symbol) = time_ns() >> 63 == 0 ? x : :opaque_other
opaque(x::String) = time_ns() >> 63 == 0 ? x : "opaque_other"
# (a type that is chosen when the program runs, between `T` and another)
opaque(::Type{T}) where {T} = time_ns() >> 63 == 0 ? T : Nothing
# a value that the compiler does not know the type of (`Any`), for the calls over the types that a value of `Any` can have (core/dispatch.jl, core/slots.jl)
anyvalue(x) = Base.inferencebarrier(x)::Any

# The calls whose arguments stay as they are in `@opaque`: the ones that have to be constants for the types to be known (`Val(3)`, `ntuple(f, 3)`), the fields that are named, and the calls to C
const OPAQUE_KEEP = (:Val, :ntuple, :getfield, :setfield!, :getproperty, :setproperty!, :fieldtype, :hasfield, :NamedTuple, :ccall, :Symbol, :Tuple, :NTuple, :reshape, :zeros, :ones, :fill, :Matrix, :Vector, :Array, :ones, :rand, :randn)

"""
    @opaque expr

`expr` with the literal numbers, strings and symbols made `opaque`: values that are the same when the program runs, and that the compiler does not know. A function of constants is run by
the compiler, and the program is a print of its answer; with this, what the case does (an allocation, a lookup, a loop) is done by the program. The arguments of the calls that need a
constant (`Val`, `ntuple`, the name of a field, the dimensions of an array) and of `@`-macros are left as they are.
"""
macro opaque(ex)
    return esc(opaque_literals(ex))
end
function opaque_literals(ex)
    ex isa Union{Bool, Char} && return ex
    ex isa Number && return :($opaque($ex))
    ex isa String && return :($opaque($ex))
    ex isa QuoteNode && ex.value isa Symbol && return :($opaque($ex))
    ex isa Expr || return ex
    head, args = ex.head, ex.args
    head in (:quote, :macrocall, :curly, :ccall, :where, :local, :global, :import, :using, :meta, :inbounds, :loopinfo, :$) && return ex
    if head === :.  # `x.name` (the name stays), and `f.(args)`
        return args[2] isa QuoteNode ? Expr(:., opaque_literals(args[1]), args[2]) : Expr(:., args[1], opaque_literals(args[2]))
    end
    if head === :(::)
        return length(args) == 2 ? Expr(:(::), opaque_literals(args[1]), args[2]) : ex # (the type stays)
    elseif head === :string
        return Expr(:string, (a isa String ? a : opaque_literals(a) for a in args)...)
    elseif head === :call
        f = args[1]
        name = f isa Symbol ? f : (f isa Expr && f.head === :. && f.args[end] isa QuoteNode ? f.args[end].value : nothing)
        name in OPAQUE_KEEP && return ex
        return Expr(:call, f, (opaque_literals(a) for a in args[2:end])...)
    elseif head === :(->)
        return Expr(:(->), args[1], opaque_literals(args[2]))
    elseif head === :function || (head === :(=) && args[1] isa Expr && args[1].head === :call)
        return Expr(head, args[1], opaque_literals(args[2]))
    end
    return Expr(head, (opaque_literals(a) for a in args)...)
end

# (libm can differ from Julia's in the last bit: results of functions of it are compared to 6 digits)
r6(x) = round(Int, 1e6 * x)

# Whether the text of `x` (an LLVM module, a report) has `what` in it, and how many times. `@test` prints the arguments of a call that fails, and an LLVM module is hundreds of kilobytes: the answer is made
# first, and `@test` is given that (`found = mentions(mod, "umfpack"); @test !found`)
mentions(x, what) = occursin(what, string(x))
mentions_count(x, what) = count(what, string(x))

# how much of the message of a case that is not compiled is shown (`TEST_DETAIL=4000` shows where the call that needs the runtime is, which the first 300 characters do not)
const DETAIL_CHARS = something(tryparse(Int, get(ENV, "TEST_DETAIL", "")), 300)
check_folded() = get(ENV, "TEST_FOLDED", "1") != "0" # (on unless `TEST_FOLDED=0`; `TEST_FOLDED=report` lists the cases instead of failing them)

"""
    check_cases(cases; broken = (), folded_ok = (), exact = (), batch = true, chunk = 24, kwargs...)

Each element of `cases` is a testset: the program of a zero-argument function has to compile, and give what the function gives in Julia (what it writes, and its result: see
`static_status`). An element is `name => f`, or a function (named by its name). The names in `broken` are the cases that don't work yet: when one does, it is an unexpected pass
that has to be taken off the list. A case fails if the compiler runs it (unless `TEST_FOLDED=0`) (its program computes nothing from a value that is only known when it runs, see `opaque` and
`StaticRuntime.input_dependent_cases`), unless it is in `folded_ok`.

The cases have to be independent of each other: they are compiled in groups of `chunk` (`batch = true`), each group as one program that runs them in turn, which is much faster than a
program for each; a group that does not pass is compiled again case by case, so that what is said of a case is what it would be on its own. `kwargs` are the options of the compilation.

The names in `exact` are cases whose output is made of every digit of a number (a checksum of the bits of a result, a count of the steps of a solver, a plot of a trajectory): they are compiled with
`optimize = false`, where the default is `optimize = true`, since that is not promised to give Julia's last digits (`reassoc`, `ffp_contract` and `vector_math` change them: `:O2` and `:O3` do not), where the others are compiled as the keywords say.
"""
function check_cases(cases; broken = (), folded_ok = (), exact = (), batch::Bool = true, chunk::Int = 24, kwargs...)
    named = [c isa Pair ? c : string(nameof(c)) => c for c in cases]
    if !isempty(exact) && !haskey(kwargs, :optimize) && StaticRuntime.default_optimize() === true
        pinned = filter(c -> first(c) in exact, named)
        rest = filter(c -> !(first(c) in exact), named)
        isempty(rest) || check_cases(rest; broken, folded_ok, batch, chunk, kwargs...)
        return check_cases(pinned; broken, folded_ok, batch, chunk, optimize = false, kwargs...)
    end
    # (`STATIC_RUNTIME_SURVEY=<report.tsv>`: not the tests, a survey of what the cases do as programs for WebAssembly (see `bench/wasm_survey.jl`), which needs Node.js 24: `STATIC_RUNTIME_NODE`)
    if !isempty(get(ENV, "STATIC_RUNTIME_SURVEY", ""))
        frames = [string(f.file) for f in stacktrace() if occursin(r"test[/\\](core|packages)[/\\]", string(f.file))]
        file = isempty(frames) ? "?" : basename(first(frames))
        todo = [i for i in eachindex(named) if !(named[i][1] in broken)]
        for group in Iterators.partition(todo, batch ? something(tryparse(Int, get(ENV, "STATIC_RUNTIME_SURVEY_CHUNK", "")), chunk) : 1) # (`STATIC_RUNTIME_SURVEY_CHUNK=1`: a program for each case, to find the one that crashes the compiler)
            fs = Function[named[i][2] for i in group]
            statuses = try
                StaticRuntime.static_status_batch(fs; merge(NamedTuple(kwargs), (; target = "wasm64-unknown-unknown", gc = true))...)
            catch e
                [(:survey_error, sprint(showerror, e)) for _ in fs]
            end
            open(ENV["STATIC_RUNTIME_SURVEY"], "a") do io
                for (i, (status, detail)) in zip(group, statuses)
                    println(io, join((file, named[i][1], status, first(replace(string(detail), r"\s+" => " "), 400)), '\t'))
                end
            end
        end
        return nothing
    end
    isbroken = [name in broken for (name, _) in named]
    statuses = Vector{Tuple{Symbol, String}}(undef, length(named))
    inputs = Vector{Union{Missing, Bool}}(missing, length(named)) # (with `TEST_FOLDED`: whether the program of each computes something when it runs, from the module that it was compiled in)
    todo = [i for i in eachindex(named) if !isbroken[i]]
    for group in Iterators.partition(todo, batch ? chunk : 1)
        fs = Function[named[i][2] for i in group]
        if check_folded()
            found = Vector{Union{Missing, Bool}}(missing, length(fs))
            statuses[group] = StaticRuntime.static_status_batch(fs; inputs = found, kwargs...)
            inputs[group] = found
        else
            statuses[group] = StaticRuntime.static_status_batch(fs; kwargs...)
        end
    end
    for (i, (name, f)) in enumerate(named)
        @testset "$name" begin
            if isbroken[i]
                # (compiled as the cases that are not broken are, with the check of what the program computes when it runs (`TEST_FOLDED`), which compiles it apart from the process that compiles it:
                # a program that works only where the objects that it refers to are in the process that made it is not one that works)
                found = Vector{Union{Missing, Bool}}(missing, 1)
                @test_broken StaticRuntime.static_status_batch(Function[f]; (check_folded() ? (; inputs = found) : (;))..., kwargs...)[1][1] == :ok
            else
                status, detail = statuses[i]
                @test (status, first(replace(string(detail), '\n' => ' '), DETAIL_CHARS)) == (:ok, "")
                # (with `TEST_FOLDED=1`) the program has to do what the case does: not print an answer that the compiler found, which `opaque` values are for
                if check_folded() && status == :ok && !(name in folded_ok)
                    if get(ENV, "TEST_FOLDED", "") == "report" # (lists them, and goes on)
                        inputs[i] === true || println("FOLDED ", name)
                    else
                        @test inputs[i] === true # the program of this case computes nothing when it runs: it is only the answer that the compiler found
                    end
                end
            end
        end
    end
    return nothing
end

# The cases of `Regex` that the programs with PCRE2 (core/libraries.jl) and the programs without it (`libraries = :replace`, core/regex_replace.jl) are both checked with: they have to do the same, which is what is
# compared with Julia. `s` makes a string that the compiler does not know.
common_regex_cases(s) = [
    "match" => () -> (m = match(r"b+", s("aabbb")); m === nothing ? 0 : length(m.match)),
    "no match" => () -> match(r"z", s("aabbb")) === nothing ? 1 : 0,
    "occursin" => () -> Int(occursin(r"^a+b", s("aabbb"))),
    "captures" => () -> (m = match(r"(\d+)-(\d+)", s("tel 555-1234 x")); m === nothing ? 0 : parse(Int, m[1]) + parse(Int, m[2])),
    "named, string" => () -> (m = match(r"(?<k>[a-z]+)=(?<v>\d+)", s("key=42")); m === nothing ? 0 : parse(Int, m["v"])),
    "named, symbol" => () -> (m = match(r"(?<k>[a-z]+)=(?<v>\d+)", s("key=42")); m === nothing ? 0 : parse(Int, m[:v])),
    "replace" => () -> length(replace(s("a1b22c333"), r"\d+" => "#")),
    "eachmatch" => () -> count(_ -> true, eachmatch(r"\w+", s("one two three"))),
    "split" => () -> length(split(s("a, b,c ,d"), r"\s*,\s*")),
    "startswith" => () -> Int(startswith(s("abc"), r"ab")),
    "unicode" => () -> (m = match(r"é+", s("caféé!")); m === nothing ? 0 : length(m.match)),
    "caseless" => () -> Int(occursin(r"HELLO"i, s("say hello"))),
]

# (with `TEST_TIMING`: how long each file of the tests took)
function print_file_times()
    isempty(get(ENV, "TEST_TIMING", "")) && return nothing
    println("\nSeconds for each file of the tests:")
    for (path, t) in sort(FILE_TIMES; by = last, rev = true)
        println(lpad(round(t; digits = 1), 8), "  ", path)
    end
    println(lpad(round(sum(last, FILE_TIMES); digits = 1), 8), "  total")
    return nothing
end
