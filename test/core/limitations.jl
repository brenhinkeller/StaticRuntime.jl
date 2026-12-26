# What the manual says does not work, and what happens then: the program is refused when compiling, with a message that says why; or it compiles, and says so when it is run; or it does
# not do what Julia does, in the way that the manual says. A test here fails when one of them changes, in either direction: if something starts to work, move its case to the tests of the
# part of the language or of the library that it belongs to, and change the manual (the section "Known limitations"); if something that was refused now compiles and does not work, that is
# worse than the refusal.

# (this file has a budget of two minutes. The two programs that reach so much of Base that they take about a minute to compile (`open` of a command, `Markdown.parse`) are compiled by processes of their own,
# which run while the rest of the file does; the last test says if the budget was not kept)
const LIMITATIONS_START = time()

# the refusal of the program `code` (the source of a function of no arguments) by a process of its own that is started now: `(process, file)`, to be read by `refusal_of`
function refusal_in_process(code::AbstractString)
    file = tempname()
    script = """
        using Test, Random, Printf, Libdl, Markdown
        include($(repr(joinpath(@__DIR__, "..", "helpers.jl"))))
        status, detail = static_status($code)
        write($(repr(file)), string(status, '\\n', detail))
        """
    cmd = `$(Base.julia_cmd()) --project=$(Base.active_project()) -e $script`
    return run(pipeline(ignorestatus(cmd); stdout = devnull, stderr = devnull); wait = false), file
end
# (it is waited for no longer than what is left of the budget: a process that does not end is a failure, and is stopped)
function refusal_of((proc, file))
    timedwait(() -> !process_running(proc), max(10.0, 550 - (time() - LIMITATIONS_START))) === :ok || (kill(proc); return :timeout, "the process did not end in time")
    isfile(file) || return :no_answer, "the process ended without an answer"
    status, detail = split(read(file, String), '\n'; limit = 2)
    return Symbol(status), String(detail)
end
const WORKERS = Dict(
    "starting another program" => refusal_in_process("() -> (io = open(`echo hi`); println(readline(io)); close(io); 0)"),
    "Markdown.parse"           => refusal_in_process("() -> length(string(Markdown.parse(opaque(\"# a\"))))"),
)

# (not `1 + ...`: the optimizer makes a loop of a sum that is added to a call of the function, and the stack is not used then)
@noinline recurse_forever(n::Int) = n == 0 ? 0 : n - recurse_forever(n - 1)
@noinline function nested_try(n::Int, v::Vector{Int}) # (the recursion is not a loop that the compiler can make: a value is kept after each call)
    n == 0 && return 0
    try
        r = nested_try(n - 1, v)
        push!(v, r)
        return r + 1
    catch
        return -1
    end
end

# what is said when a program is refused: it names the runtime that it needs, or the objects that it refers to by address, or the type that it does not infer
const REFUSAL = r"Julia runtime|by their address|does not infer to a concrete type"

@testset "Refused when compiling" begin
    cases = [
        # code that is made when the program runs
        "eval"                        => () -> Core.eval(Main, :(1 + 1)),
        # the system, and the state of the compiling Julia
        "@allocated"                  => () -> (@allocated zeros(opaque(100))) > 0 ? 1 : 0,
        "TOML.parse"                  => () -> length(TOML.parse(opaque("a = 1"))),
    ]
    for (name, f) in cases
        @testset "$name" begin
            status, detail = static_status(f)
            @test status == :compile_error
            @test occursin(REFUSAL, string(detail))
        end
    end
end

# `@time` and `@timed` measure the time, and not what the collector and the compiler of Julia count: the bytes, the time of the collector and of the compiler are zero
@testset "@time and @timed" begin
    out = compiled_stdout(() -> (x = @time opaque(3) * 2; y = @time "label" opaque(4) + 1; z = @timed opaque(5); println(z.value, " ", z.bytes, " ", z.gctime, " ", z.compile_time); x + y))
    lines = split(out, '\n')
    @test occursin(r"^ +\d+\.\d{6} seconds$", lines[1])
    @test occursin(r"^label: \d+\.\d{6} seconds$", lines[2])
    @test lines[3] == "5 0 0.0 0.0"
    @test lines[4] == "11"
    # (the number of allocations is -1, not 0: a program that asks whether a function does not allocate does not get a yes)
    @test compiled_stdout(() -> @allocations zeros(opaque(100))) == "-1\n"
end

# Starting another program: `run`, `success` and `read` of a command work (process.jl); `open(cmd)`, which needs the pipes and the processes of libuv, is refused when compiling (compiled by a process of its own: see above)
@testset "Starting another program" begin
    status, detail = refusal_of(WORKERS["starting another program"])
    @test status == :compile_error
    @test occursin(REFUSAL, detail)
end

# `Markdown.parse` is a parser that is a list of functions, for blocks and for text in a line, and the parser of the Julia language for the code and the `$` that it finds: the list of functions is not found by the registry of closures, and Julia's parser is in
# libjulia. It is refused when compiling, or (when what the slots hold lets the calls on it be compiled) the program stops when it gets there, with a message: either way it does not give a wrong answer
@testset "Markdown.parse" begin
    status, detail = refusal_of(WORKERS["Markdown.parse"])
    @test status in (:compile_error, :runtime_error)
end

# what a program does that is not what Julia does, as the manual says (the section "Differences from Julia when the program runs")
@testset "Differences from Julia" begin
    @testset "tasks share one random number generator: seeded numbers are not Julia's where tasks use it" begin
        f = () -> (Random.seed!(opaque(1)); a = fetch(@async rand(1:1000))::Int; a * 10000 + rand(1:1000))
        @test static_status(f; nthreads = 0)[1] == :mismatch # (with `nthreads = 1` each task has its own state, as in Julia)
    end
    @testset "no check of the size of the stack: infinite recursion is a crash, not a StackOverflowError" begin
        exe = compile_main(() -> recurse_forever(opaque(100_000_000)))
        p = run(pipeline(ignorestatus(`$exe`); stdout = devnull, stderr = devnull))
        @test !success(p)
        # (a segmentation fault, not an exit with a message: on Windows the status of an error of the system, which is 0xC0000000 or more: "stack overflow" is 0xC00000FD, and an access to the page beyond the guard is 0xC0000005)
        crashed = p.termsignal != 0 || (Sys.iswindows() && UInt32(p.exitcode & 0xffffffff) >= 0xC0000000)
        crashed || @info "infinite recursion ended with a status that is not a crash" exitcode = p.exitcode hex = string(UInt32(p.exitcode & 0xffffffff); base = 16)
        @test crashed
    end
    @testset "at most 256 `try` blocks are active at once" begin
        run_nested(n) = (exe = compile_main(() -> (v = Int[]; nested_try(opaque(n), v) + length(v)));
                         out = IOBuffer(); p = run(pipeline(ignorestatus(`$exe`); stdout = out, stderr = out)); (p.exitcode, String(take!(out))))
        code, output = run_nested(100)
        @test code == 0
        code, output = run_nested(300)
        @test code != 0
        @test occursin("exception handler stack overflow", output)
    end
end

@testset "The time that this file takes" begin
    @test time() - LIMITATIONS_START < 550
end
