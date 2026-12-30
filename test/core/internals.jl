# Strict mode and method tables: code that can't work as a standalone binary is rejected when compiling, with a message that says why; the overrides of this package are used by its
# entry points and no others.

# The method table of this package does not contain StaticCompiler's overrides of the error
# helpers (which print and exit), so that errors can be caught; and StaticCompiler's does.
@testset "Method tables" begin
    SC = StaticRuntime.StaticCompiler
    domain_error(x::Int) = Base.Math.throw_complex_domainerror(:sqrt, x)
    function uses_quirk(table)
        ir = SC.GPUCompiler.JuliaContext() do ctx
            mod = static_llvm_module(domain_error, Tuple{Int}; method_table = table)
            try string(mod) finally SC.LLVM.dispose(mod) end
        end
        return occursin("requires a complex input", ir) # the message of the override in overrides.jl
    end
    @test !uses_quirk(StaticRuntime.method_table)
    @test uses_quirk(SC.method_table)
    # (Random is in the system image, and StaticTools depends on it: its extension is always loaded, which `rand` needs)
    @test Base.get_extension(StaticRuntime, :StaticRuntimeRandomExt) isa Module
end

# Code that can't work as a standalone binary is rejected when compiling, rather than crashing
# (or silently misbehaving) when it is run, unless that is asked for
@testset "Strict mode" begin
    # the type of the stream is not known when compiling (an abstract type that has too many subtypes, none of which is registered: dynamic dispatch)
    printing() = (io = Base.inferencebarrier(STDOUT)::IO; println(io, "a"); 1)
    main = StaticRuntime.make_main(printing)
    compile(; kwargs...) = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)); kwargs...)

    err = try compile(); nothing catch e; e end
    @test err isa UnsupportedCodeError
    @test !isempty(err.dynamic)
    @test occursin("ijl_apply_generic", sprint(showerror, err)) # says which, and what to do
    @test occursin("allow_unsafe = true", sprint(showerror, err))
    @test "ijl_apply_generic" in undefined_symbols(printing)    # reported by the diagnostics too

    # and where in the Julia code the call is: the function, the types of its arguments (`<unknown type>` for an argument that is not known), the source line, and the way from the entry point
    msg = sprint(showerror, err)
    @test occursin("Where in the code", msg)
    @test !isempty(err.sites) && any(((_, sites),) -> any(s -> !isempty(s.path) && !isempty(s.frames), sites), err.sites)
    @test occursin("reached through", msg) && occursin(".jl:", msg)

    # a global variable that is not a constant (`Base.PROGRAM_FILE`) is read by its address in this process: the message says so (the `stderr` of Base, which is a global of the abstract type `IO`, is `STDERR` in a program)
    uses_stderr() = (println(Base.PROGRAM_FILE); 1)
    stderr_main = StaticRuntime.make_main(uses_stderr)
    err2 = try compile_executable(stderr_main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(stderr_main))); nothing catch e; e end
    @test err2 isa UnsupportedCodeError
    @test occursin("by their address", sprint(showerror, err2))
    @test !isempty(err2.pointers) # references to Julia objects by their address are reported too

    # allow_unsafe = true compiles code that has dynamic dispatch anyway (and the call aborts the program if
    # it is reached); a collection of names accepts specific runtime functions, and keeps the check for the rest
    dynamic() = (io = Base.inferencebarrier(STDOUT)::IO; println(io, 3); 1)
    dyn_main = StaticRuntime.make_main(dynamic)
    compile_dynamic(; kwargs...) = compile_executable(dyn_main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(dyn_main)); kwargs...)
    @test_throws UnsupportedCodeError compile_dynamic()
    @test isfile(compile_dynamic(allow_unsafe = true))
    @test isfile(compile_dynamic(allow_unsafe = ("ijl_apply_generic",)))
    @test isfile(compile_dynamic(allow_unsafe = ["ijl_apply_generic"]))
    @test StaticRuntime.unsafe_options(nothing) == (; strict = true, allow = ())
    @test StaticRuntime.unsafe_options(true) == (; strict = false, allow = ())
    @test StaticRuntime.unsafe_options("x") == (; strict = true, allow = ("x",))
    # (the limits: the three are options, and no other is: see "CompilationOptions" below)
    @test (CompilationOptions().split_limit, CompilationOptions().dispatch_limit, CompilationOptions().slot_limit) == (64, 16, 64)
    @test CompilationOptions(; slot_limit = 8).slot_limit == 8
    @test_throws MethodError CompilationOptions(; split_limits = 8)
    @test_throws MethodError compile_dynamic(allow_unsafe = :yes) # (the type of the option says what it can be, when the options are made)
    @test_throws ArgumentError StaticRuntime.unsafe_options(:yes)
    @test_throws ArgumentError compile_dynamic(allow_unsafe = (:ijl_apply_generic,))
    # (not enough when there are other problems, here references to Julia objects by their address)
    @test_throws UnsupportedCodeError compile_executable(stderr_main, (Int, Ptr{Ptr{UInt8}}), mktempdir(),
                                                         string(nameof(stderr_main)); allow_unsafe = ("ijl_apply_generic",))
    # code that is supported is not affected
    ok() = 1
    ok_main = StaticRuntime.make_main(ok)
    @test isfile(compile_executable(ok_main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(ok_main))))
end

# An entry point that does not infer to a concrete type says where in the program that comes from
inference_leaf(x::Int) = x > 0 ? x : error("negative")
inference_always() = inference_leaf(-1) + error("never")
@testset "Entry points that do not infer to a concrete type" begin
    function message(f)
        main = StaticRuntime.make_main(f)
        err = try
            compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)))
            nothing
        catch e
            e
        end
        return err, err === nothing ? "" : sprint(showerror, err)
    end
    err, text = message(inference_always)
    @test err isa InferenceError
    @test err.rt === Union{}
    @test occursin("inference_always()", text) && occursin("inference_leaf(::Int64)", text) && occursin("always throws", text)
    # (the types of a package are left out of the message past two levels, and the brief form that the test helpers use ends at the last call)
    @test StaticRuntime.abbreviate_types("f(::A{B{C{D}}, E})") == "f(::A{B{C{…}}, E})"
    @test StaticRuntime.abbreviate_types("f(::A{B{C{D{E}}}}, ::F)") == "f(::A{B{C{…}}}, ::F)"
    @test length(StaticRuntime.abbreviate_types("x" ^ 500; width = 50)) == 50
    brief = StaticRuntime.brief(err)
    @test startswith(brief, "InferenceError: ") && occursin("error(::String)", brief) && length(brief) < 1000
end

# A path of more than eight calls is followed to its end (a limit on the depth stopped it, at a call that the message then said always throws)
inference_deep_0(x::Int) = error("deep")
for i in 1:12
    @eval $(Symbol(:inference_deep_, i))(x::Int) = $(Symbol(:inference_deep_, i - 1))(x) + 1
end
inference_deep_main() = inference_deep_12(-1)
@testset "A deep path that does not infer" begin
    main = StaticRuntime.make_main(inference_deep_main)
    err = try; compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main))); nothing; catch e; e; end
    @test err isa InferenceError
    @test length(err.path) > 10 && occursin("inference_deep_0", err.path[end - 1])
end

# A call that was made over the types of the program (for a value that is not known to be one type) says so, when the case that only throws is where the program does not infer: here with the slots
# of the types that fields of the type `Any` hold off (`STATIC_RUNTIME_SLOTS`), which is how this was reached before they were used for a call on a type that is held in one
struct InfHeld; c::Any; n::Vector{Int}; end
struct InfMade; x::Int; end
InfMade() = InfMade(3)
inference_call(@nospecialize(c)) = c()
function inference_call(w::InfHeld)
    o = inference_call(w.c)
    for p in w.n
        println(p)
    end
    return o
end
inference_split() = (o = inference_call(InfHeld(InfMade, [opaque(1)])); o.x)
@testset "A call that is one case of a call over the types of the program" begin
    main = StaticRuntime.make_main(inference_split)
    build() = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)))
    withenv("STATIC_RUNTIME_SLOTS" => "0") do
        err = try; build(); nothing; catch e; e; end
        @test err isa InferenceError
        text = err === nothing ? "" : sprint(showerror, err)
        @test occursin("is one case of a call that was made for each of the types that its argument 1 can be", text)
        @test occursin("Base.getfield", text) && occursin("as `Any`", text)
    end
    @test isfile(build()) # (and with the slots it is compiled)
end

# `STATIC_RUNTIME_PRECISION=file`: a line for each method instance that inference gave a type that is less precise than Julia's, and the number of those that were compared, when a compilation ends (also
# when it did not end well: it is for where to look)
@testset "The report of where inference is less precise than Julia's" begin
    main = StaticRuntime.make_main(inference_split)
    path = tempname()
    withenv("STATIC_RUNTIME_PRECISION" => path) do
        @test isfile(compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main))))
    end
    text = read(path, String)
    m = match(r"^# (\d+) method instances compared; (\d+) less precise than Julia's"m, text)
    @test m !== nothing && parse(Int, m.captures[1]) > 10
    path2 = tempname()
    withenv("STATIC_RUNTIME_PRECISION" => path2, "STATIC_RUNTIME_SLOTS" => "0") do
        @test_throws InferenceError compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)))
    end
    @test isfile(path2) && startswith(read(path2, String), "# ") # (written for a compilation that failed too)
end

# `STATIC_RUNTIME_TRACE=times`: the time of each kind of work of a compilation, when it ends; without the line for each pass that the other values write
@testset "The time of each kind of work of a compilation" begin
    main = StaticRuntime.make_main(inference_split)
    path = tempname()
    open(path, "w") do io
        redirect_stderr(io) do
            withenv("STATIC_RUNTIME_TRACE" => "times") do
                @test isfile(compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main))))
            end
        end
    end
    text = read(path, String)
    @test occursin(r"time of the compilation: [\d.]+ s, in \d+ passes?", text)
    for phase in ("entry_check", "link_runtime", "llvm_optimization", "other")
        @test occursin(phase, text)
    end
    @test !occursin("pass 1:", text) # (no line for a pass)
end

# `STATIC_RUNTIME_TRACE=objects`: where the bytes of the data of a program are, written when the objects are copied into it: what the code refers to, with what is reached from it and
# the functions that use it, and the types
const REPORT_DATA = collect(1.0:2000.0)
report_data_sum() = (s = 0.0; for i in 1:opaque(10); s += REPORT_DATA[i]; end; println(s); 0)

@testset "Where the data of a program is" begin
    main = StaticRuntime.make_main(report_data_sum)
    path = tempname()
    open(path, "w") do io
        redirect_stderr(io) do
            withenv("STATIC_RUNTIME_TRACE" => "objects") do
                @test isfile(compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main))))
            end
        end
    end
    text = read(path, String)
    # (the last of the reports is that of the program: the others are of the pieces of the runtime that are linked first)
    totals = [parse(Int, m[1]) for m in eachmatch(r"objects copied into the program: \d+, (\d+) bytes", text)]
    @test !isempty(totals) && last(totals) >= 16_000
    @test occursin("by what the code refers to", text)
    @test occursin("by type:", text)
    @test occursin(r"\d+ B in +\d+ objects +Vector\{Float64\}", text) # (the array that the program reads, which is the most of its data)
    @test occursin(r"\d+ B in +\d+ objects +Memory\{Float64\}", text)
end

# A call that needs the runtime and is only on the way to a `throw` (the message of an error, a method looked up to say which one) is not refused: it stops the program, with a message, if it is reached
# (src/runtime/strict.jl). The same call where the program goes on is.
cold_dynamic_only(x::Int) = x > 0 ? x * 2 : (io = Base.inferencebarrier(STDOUT)::IO; println(io, "bad value"); throw(ArgumentError("bad")))
cold_dynamic_hot(x::Int) = (io = Base.inferencebarrier(STDOUT)::IO; println(io, x); x)
cold_reflection(f, x::Int) = x > 0 ? x : error("no method like ", first(methods(f)), " for ", x)

@testset "Code that is only on the way to an error" begin
    # compiled, and the part that goes on is the same
    check_cases([
        "an unsupported call on the way to a throw"  => @opaque(() -> cold_dynamic_only(opaque(4))),
        "reflection in the message of an error"      => @opaque(() -> cold_reflection(sin, opaque(5))),
    ]; batch = false)
    # reaching it stops the program, and the message says why
    main = StaticRuntime.make_main(@opaque(() -> cold_dynamic_only(opaque(-1))))
    exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)))
    err_path = tempname()
    proc = run(pipeline(ignorestatus(`$exe`); stdout = devnull, stderr = err_path))
    @test proc.exitcode == 1
    hot = StaticRuntime.make_main(@opaque(() -> cold_dynamic_hot(opaque(3))))
    @test_throws UnsupportedCodeError compile_executable(hot, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(hot)))
end


## the functions that test a program (`src/testing.jl`)

# The functions that look at a program and test it (src/testing.jl, and the introspection functions of src/StaticRuntime.jl): `static_status` and how it classifies, running many cases as one program,
# `static_result`, `@static_test`, `undefined_symbols`, `allocation_sites`, `static_code_typed`, `static_code_llvm` and `static_code_native`.

harness_add(n::Int) = n + 1
harness_alloc(n::Int) = sum(collect(1:n))
harness_dynamic() = (io = Base.inferencebarrier(STDOUT)::IO; println(io, 1); 1)
harness_throws() = (Base.inferencebarrier(1) > 0 ? throw(ArgumentError("it is not caught")) : 1)
@testset "Testing Harness" begin
    @testset "`static_status`" begin
        @test static_status(() -> harness_add(41)) == (:ok, "")
        @testset "what is written is compared too" begin
            @test static_status(() -> (println("a line"); 1)) == (:ok, "")
            @test static_status(() -> (println(stderr, "to the standard error"); 1)) == (:ok, "") # (`stderr` of Base is `STDERR` in a program)
            @test static_status(() -> (println(STDERR, "to the standard error"); 1)) == (:ok, "")
        end
        # (the generator of the program is not seeded as Julia's is; what is said of a program that fails is in the message, which the log of a test that fails has)
        let (status, detail) = static_status(() -> rand(Int))
            @test (status, status == :mismatch ? "" : first(string(detail), 600)) == (:mismatch, "")
        end
        @test static_status(harness_dynamic)[1] == :compile_error
        @test static_status(harness_throws)[1] == :runtime_error
        @test static_status(harness_dynamic; allow_unsafe = true)[1] == :runtime_error # (the dynamic call aborts the program)
    end

    @testset "`static_status_batch`" begin
        fs = Function[() -> 1 + 1, () -> rand(Int), () -> harness_add(1), harness_dynamic, () -> (println("hi"); 3)]
        batch = static_status_batch(fs)
        @test [s[1] for s in batch] == [:ok, :mismatch, :ok, :compile_error, :ok] || (@info "the second case" batch[2]; false) # (the cases that do not pass do not change those that do)
        @test [s[1] for s in batch] == [static_status(f)[1] for f in fs] # (the same as each on its own: the text of a mismatch has the numbers that were drawn)
        @test static_status_batch(Function[() -> 2]) == [(:ok, "")]
        @test isempty(static_status_batch(Function[]))
        # what each case writes is compared on its own: the standard output and the standard error of the others do not count
        @test all(s -> s == (:ok, ""), static_status_batch(Function[() -> (println("one"); 1), () -> (println(STDERR, "two"); 2), () -> (print("three"); 3)]))
    end

    @testset "`static_result` and `@static_test`" begin
        @test static_result(() -> 41 + 1) == 42
        @test static_result(() -> 2.5) == reinterpret(Int, 2.5)
        @static_test harness_add(1)
        @static_test sum(i -> i^2, 1:10)
    end

    @testset "`undefined_symbols` and `allocation_sites`" begin
        @test isempty(undefined_symbols(() -> harness_add(1)))
        @test "ijl_apply_generic" in undefined_symbols(harness_dynamic)
        @test allocation_sites(harness_add, Tuple{Int}) == 0
        @test allocation_sites(harness_alloc, Tuple{Int}) > 0
    end

    @testset "the code of a program" begin
        typed = static_code_typed(harness_add, Tuple{Int})
        @test only(typed).second == Int
        llvm = sprint(io -> static_code_llvm(harness_add, Tuple{Int}; io))
        @test occursin("define", llvm) && occursin("harness_add", llvm)
        native = sprint(io -> static_code_native(harness_add, Tuple{Int}; io))
        @test occursin("harness_add", native)
        @test occursin("ret", native)
    end
end
# What is tried fails with an answer, and is not given an interruption as one: Ctrl-C stops a compilation, and a test that tries programs
@testset "attempt and rethrow_interrupt" begin
    attempt = StaticRuntime.attempt
    @test attempt(() -> 7, 3) == 7
    @test attempt(() -> error("no")) === nothing
    @test attempt(() -> error("no"), 3) == 3
    @test attempt(() -> Core.sizeof(Vector{Int}), -1) == 24 # (a reflection that has an answer)
    @test attempt(() -> Core.sizeof(Integer), -1) == -1     # (and one that has none: an abstract type has no size)
    @test_throws InterruptException attempt(() -> throw(InterruptException()), 3)
    @test (try; error("no"); catch e; StaticRuntime.rethrow_interrupt(e); :caught; end) === :caught
    @test_throws InterruptException (try; throw(InterruptException()); catch e; StaticRuntime.rethrow_interrupt(e); :swallowed; end)
end

# The message of one of our errors is cut to a limit (a program of a package whose types are lines of a thousand characters, with a call that does not infer, gave messages of hundreds of kilobytes), and says so
@testset "The messages of errors are bounded" begin
    R = StaticRuntime.Runtime
    huge = ["a call of $i with a long type: " * repeat("Vector{Dict{Symbol,Tuple{Int,String}}}, ", 400) for i in 1:60]
    inference = StaticRuntime.InferenceError("main", Union{}, huge, huge[1:5])
    # (the lengths and the answers are made first: `@test` prints the arguments of a call that fails, and these texts are what this is about)
    shown(e) = sprint(showerror, e)
    text = shown(inference)
    n, cut, starts = length(text), occursin("more characters", text), startswith(text, "InferenceError: main")
    @test 8000 <= n < 8400 && cut && starts
    sites = [R.DynamicSite("jl_apply_generic", string("signature ", i, repeat("x", 3000)), [string("frame ", j, repeat("y", 500)) for j in 1:6], [string("step ", j, repeat("z", 500)) for j in 1:30]) for i in 1:40]
    unsupported = R.UnsupportedCodeError(Pair{String, Vector{String}}["call $i" => [repeat("c", 2000) for _ in 1:5] for i in 1:40], Tuple{String, String}[("f$i", repeat("p", 2000)) for i in 1:40], String[repeat("g", 2000) for _ in 1:40],
                                         Pair{String, Vector{R.DynamicSite}}["call $i" => sites for i in 1:3])
    u = shown(unsupported)
    n_u, cut_u = length(u), occursin("more characters", u)
    @test n_u < 8400 && cut_u
    # (a message that is short is as it was, and the limit is asked for in the environment: more of it, or all of it with `0`)
    short = shown(StaticRuntime.InferenceError("main", Union{}, ["f(::Int)"], String[]))
    short_cut = occursin("more characters", short)
    @test !short_cut
    more = withenv(() -> length(shown(inference)), "STATIC_RUNTIME_MESSAGE_LIMIT" => "20000")
    @test 20000 <= more < 20400
    all_of_it, all_cut = withenv(() -> (t = shown(inference); (length(t), occursin("more characters", t))), "STATIC_RUNTIME_MESSAGE_LIMIT" => "0")
    @test all_of_it > 30_000 && !all_cut
    bounded_short, bounded_long = R.bounded_message("abc", 10), R.bounded_message("abcdefghij", 4)
    @test bounded_short == "abc" && startswith(bounded_long, "abcd\n[… 6 more characters")
end

# The innermost loops are given the metadata `llvm.loop.align` (`align_loops`): one node for a loop, which keeps the properties that the loop had, and a loop with loops in it is not given it
@testset "the innermost loops are aligned" begin
    text = """
        define void @f(i64 %n) {
        entry:
          br label %outer
        outer:
          %i = phi i64 [ 0, %entry ], [ %i.next, %outer.latch ]
          br label %inner
        inner:
          %j = phi i64 [ 0, %outer ], [ %j.next, %inner ]
          %j.next = add i64 %j, 1
          %c = icmp ult i64 %j.next, %n
          br i1 %c, label %inner, label %outer.latch, !llvm.loop !0
        outer.latch:
          %i.next = add i64 %i, 1
          %d = icmp ult i64 %i.next, %n
          br i1 %d, label %outer, label %exit
        exit:
          ret void
        }
        !0 = distinct !{!0, !1}
        !1 = !{!"llvm.loop.mustprogress"}"""
    LLVM.@dispose ctx = LLVM.Context() begin
        mod = parse(LLVM.Module, text)
        StaticRuntime.Runtime.align_innermost_loops!(mod, 32)
        StaticRuntime.Runtime.align_innermost_loops!(mod, 64) # (again: the alignment is replaced, not added)
        ir = string(mod)
        @test count("llvm.loop.align", ir) == 1
        @test occursin("\"llvm.loop.align\", i32 64", ir)
        @test occursin("llvm.loop.mustprogress", ir)
        @test_throws ArgumentError StaticRuntime.Runtime.align_innermost_loops!(mod, 24)
        LLVM.dispose(mod)
    end
    stages(optimize) = StaticRuntime.optimize_stages(optimize)
    target = StaticRuntime.cross_target("aarch64-apple-darwin")
    wasm = StaticRuntime.cross_target("wasm32-unknown-unknown")
    resolve(align, optimize = true, for_target = target, small = false) = StaticRuntime.resolve_align_loops(align, stages(optimize), for_target, small)
    @test resolve(:auto, true) == 32 && resolve(:auto, false) == 0 && resolve(:auto, :wasm) == 0
    @test resolve(:auto, true, wasm) == 0 && resolve(true, true, wasm) == 0 # (WebAssembly is not run as it is)
    @test resolve(true, false) == 32 && resolve(false, true) == 0 && resolve(16, false) == 16
    # (not by default for a file that is made small, where the padding is size: it is made where it is asked for)
    @test resolve(:auto, true, target, true) == 0 && resolve(:auto, :O2, target, true) == 0 && resolve(true, true, target, true) == 32 && resolve(16, true, target, true) == 16 && resolve(:auto, true, target, false) == 32
    @test_throws ArgumentError resolve(24)
    @test_throws ArgumentError resolve(:sometimes)
    # (`:O2` and `:O3` are the stages of `true` and not the options that change the results, which are `true` alone; `:O3` has the other pipeline of the optimizer)
    @test stages(true) == (llvm = true, wasm = true, level = :O2, numerics = true)
    @test stages(:O2) == (llvm = true, wasm = true, level = :O2, numerics = false) && stages(:O3) == (llvm = true, wasm = true, level = :O3, numerics = false)
    @test stages(:llvm) == (llvm = true, wasm = false, level = :O2, numerics = false) && stages(:wasm) == (llvm = false, wasm = true, level = :O2, numerics = false)
    @test stages(false) == (llvm = false, wasm = false, level = :O2, numerics = false)
    @test resolve(:auto, :O3) == 32 && resolve(:auto, :O2) == 32
    @test_throws ArgumentError stages(:O1)
    # (`reassoc` is on with `optimize = true`, as `ffp_contract`, `vector_math` and `wide_rng` are: the others do not change what the program computes)
    reassoc(r, optimize = true, for_target = target) = StaticRuntime.resolve_reassoc(r, stages(optimize), for_target)
    @test reassoc(:auto, true) && !reassoc(:auto, false) && !reassoc(:auto, :wasm) && reassoc(:auto, true, wasm) && !reassoc(false, true, wasm)
    @test !any(o -> reassoc(:auto, o), (:O2, :O3, :llvm)) && all(o -> reassoc(true, o), (:O2, :O3, :llvm))
    # (and `ffp_contract` is never on by default for WebAssembly, and is on where it is asked for)
    ffp(f, optimize = true, for_target = target) = StaticRuntime.resolve_ffp_contract(f, stages(optimize), for_target)
    @test ffp(:auto, true) && !ffp(:auto, true, wasm) && ffp(true, true, wasm) && !ffp(false, true)
    @test !any(o -> ffp(:auto, o), (:O2, :O3, :llvm)) && ffp(true, :O2)
    @test StaticRuntime.resolve_wide_rng(:auto, stages(true), target) && !any(o -> StaticRuntime.resolve_wide_rng(:auto, stages(o), target), (:O2, :O3, :llvm, false))
    @test reassoc(true, false) && !reassoc(false, true)
    @test_throws ArgumentError reassoc(:sometimes)
end

# The address of a part of a global that the optimizer writes as `inttoptr (add (ptrtoint (getelementptr (i8, @g, 16)), 24))` is a `getelementptr` again (`restore_global_offsets!`): StaticCompiler warns of raw pointers in the code for the first
@testset "the address of a part of a global is not a raw pointer" begin
    text = """
        @g = internal global [64 x i8] zeroinitializer
        define i8 @f() {
          %v = load i8, ptr inttoptr (i64 add (i64 ptrtoint (ptr getelementptr inbounds nuw (i8, ptr @g, i64 16) to i64), i64 24) to ptr)
          ret i8 %v
        }
        define i8 @h() {
          %v = load i8, ptr inttoptr (i64 4096 to ptr)
          ret i8 %v
        }"""
    LLVM.@dispose ctx = LLVM.Context() begin
        mod = parse(LLVM.Module, text)
        StaticRuntime.Runtime.restore_global_offsets!(mod)
        ir = string(mod)
        @test !occursin("ptrtoint", ir)
        @test occursin("getelementptr (i8, ptr @g, i64 40)", ir)
        @test occursin("inttoptr (i64 4096 to ptr)", ir) # (a number that is an address is as it was)
        LLVM.dispose(mod)
    end
end

# The options of a compilation are one value (src/options.jl): the keywords that are options become it, the others are the entry point's, and an options value can be the first argument of an entry point
@testset "CompilationOptions" begin
    SR = StaticRuntime
    options = CompilationOptions(; optimize = :O3, small = true)
    @test options.optimize === :O3 && options.small && options.vector_math === :auto && options.merge_functions
    # (a copy with an option changed, and the value is not changed)
    copy = CompilationOptions(options; optimize = false)
    @test copy.optimize === false && copy.small && options.optimize === :O3
    @test_throws ErrorException (options.optimize = true) # (immutable)
    @test_throws MethodError CompilationOptions(; optimze = true) # (an option that there is not)
    # (the keywords that are options become the options of the call, with those of an `options` keyword under them, and what is left is the entry point's)
    opts, rest = SR.split_options(pairs((; optimize = true, output = :llvmir, nthreads = 1, llvm_to_clang = false)))
    @test opts.optimize === true && opts.nthreads == 1 && !opts.small && rest == (; output = :llvmir, llvm_to_clang = false)
    @test first(SR.split_options(pairs((;)))) == CompilationOptions() && last(SR.split_options(pairs((;)))) == (;)
    opts, rest = SR.split_options(pairs((; options, optimize = false, output = :llvmir)))
    @test opts.optimize === false && opts.small && rest == (; output = :llvmir)
    @test_throws ArgumentError SR.split_options(pairs((; options = 1)))
    # (the target that a call is for: the host's, that of the options, or that of the keyword)
    triple = "x86_64-unknown-linux-gnu"
    @test SR.target_of(CompilationOptions()) isa SR.Target && SR.target_of(CompilationOptions(; target = triple)) == triple
    replaced, _ = SR.parse_options(pairs((; options = CompilationOptions(; target = triple), target = "aarch64-unknown-linux-gnu")))
    @test SR.target_of(replaced) == "aarch64-unknown-linux-gnu"
    @test first(SR.parse_options(pairs((; options)))) === options # (no copy where there is nothing to replace)
    @test_throws ArgumentError SR.parse_options(pairs((; optmize = true)))
    # (a keyword that is a few letters from the name of an option is a misspelling of it, and any other is passed on: StaticCompiler and GPUCompiler have keywords that are not ours)
    @test SR.edit_distance("optmize", "optimize") == 1 && SR.edit_distance("kitten", "sitting") == 3
    @test SR.edit_distance("", "abc") == 3 && SR.edit_distance("same", "same") == 0
    @test_throws ArgumentError SR.check_keywords((; optmize = true))
    err = try; SR.check_keywords((; vector_wdith = 256)); catch e; e; end
    @test err isa ArgumentError && occursin("did you mean `vector_width`", err.msg)
    @test occursin("did you mean `llvm_to_clang`", try; SR.check_keywords((; llvm_to_clan = true)); catch e; e.msg; end)
    known = (; output = :llvmir, llvm_to_clang = true, optimize = true)
    @test SR.check_keywords(known) == known # (the ones that are known)
    @test SR.check_keywords((; some_new_keyword = 1, link_flags = 2)) == (; some_new_keyword = 1, link_flags = 2) # (nothing is near them: they are passed on)
    @test_throws ArgumentError compile_executable(SR.make_main(() -> 0), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; optmize = true)
    # (an entry point with an options value is the same as one with its keywords, and a keyword of the call replaces the option)
    main = SR.make_main(() -> (println("options"); 0))
    code(args...; kwargs...) = String(read(`$(compile_executable(args...; kwargs...))`))
    # (the IR of two compilations has the same size, but is not the same text: the order of the objects of this process in it is not. The lines of it say what the options were)
    ir(args...; kwargs...) = count('\n', read(compile_executable(args...; output = :llvmir, kwargs...), String))
    dir() = mktempdir()
    @test ir(options, main, (Int, Ptr{Ptr{UInt8}}), dir(), "p") == ir(main, (Int, Ptr{Ptr{UInt8}}), dir(), "p"; optimize = :O3, small = true)
    @test ir(options, main, (Int, Ptr{Ptr{UInt8}}), dir(), "p"; optimize = false) == ir(main, (Int, Ptr{Ptr{UInt8}}), dir(), "p"; optimize = false, small = true)
    @test ir(options, main, (Int, Ptr{Ptr{UInt8}}), dir(), "p") != ir(options, main, (Int, Ptr{Ptr{UInt8}}), dir(), "p"; optimize = false)
    @test code(CompilationOptions(; optimize = true), main, (Int, Ptr{Ptr{UInt8}}), dir(), "p") == "options\n0\n"
    # (what they come to for a target: `:auto` is decided by the target and the optimizer)
    # (the `Settings` that the options come to)
    resolved(options; kind = SR.EntryKind(; program = true, foreign = true, bounded = true)) =
        last(SR.resolve_options(options, :compile_executable, kind, nothing))
    fast = resolved(CompilationOptions(; optimize = true))
    @test fast.ffp_contract && fast.reassoc && fast.wide_rng && fast.vector_math !== false && fast.stages.numerics
    plain = resolved(CompilationOptions(; optimize = :O2))
    @test !plain.ffp_contract && !plain.reassoc && !plain.wide_rng && plain.vector_math === false && plain.stages.llvm
    @test resolved(CompilationOptions(; optimize = false)).align_loops == 0
    @test resolved(CompilationOptions(; optimize = :O2)).align_loops == StaticRuntime.LOOP_ALIGNMENT
    @test resolved(CompilationOptions(; allow_unsafe = true)).strict === false && resolved(CompilationOptions()).strict
    # (the limits of the expansion of calls on abstract types are options of their own)
    limits = resolved(CompilationOptions(; split_limit = 8, slot_limit = 2))
    @test (limits.split_limit, limits.dispatch_limit, limits.slot_limit) == (8, SR.DEFAULT_DISPATCH_LIMIT, 2)
    @test (resolved(CompilationOptions()).split_limit, resolved(CompilationOptions()).slot_limit) == (SR.DEFAULT_SPLIT_LIMIT, SR.DEFAULT_SLOT_LIMIT)
    # (the settings have all the options as they are for the target, the link step's too: they are all in the hash of the compilation)
    s = resolved(CompilationOptions(; allow_unsafe = ["ijl_apply_generic"], libraries = :bundle, optimize = :O3))
    @test s.allow == ("ijl_apply_generic",) && s.allow isa Tuple{Vararg{String}}
    @test s.libraries === :bundle && s.stages isa SR.Stages && s.stages.level === :O3 && !s.through_ir
    @test resolved(CompilationOptions(; libraries = :replace)).replace_libs && resolved(CompilationOptions(; libraries = :replace)).libraries !== :replace
    base = resolved(CompilationOptions())
    # (each is a change from what the options are by default, which `STATIC_RUNTIME_OPTIMIZE` can set: `ffp_contract` is the opposite of what it is then)
    for changed in (CompilationOptions(; allow_unsafe = ("a",)), CompilationOptions(; optimize = :O3),
                    CompilationOptions(; align_loops = 64), CompilationOptions(; ffp_contract = !base.ffp_contract),
                    CompilationOptions(; libraries = :error))
        @test hash(resolved(changed)) != hash(base)
    end
    @test hash(resolved(CompilationOptions())) == hash(base)
    # (and each is of the type that it can be: a wrong one is an error when the options are made)
    @test_throws MethodError CompilationOptions(; gc = "yes") # (the types of the fields say what they are: strings are for the keywords of a call, below)
    @test_throws MethodError CompilationOptions(; llvm_postprocess = 1)
    @test_throws MethodError CompilationOptions(; allow_unsafe = 1)
    @test CompilationOptions(; gc = 100, regexes = r"a+", allow_unsafe = "x", target = :cosmopolitan).gc == 100
    # (the options that are one of a few names can be given as strings to a call, and are symbols in the options that it makes of them; an unknown one is an error that says so)
    strings, _ = SR.parse_options(pairs((; optimize = "O3", libraries = "bundle", vector_math = "auto", align_loops = "auto", gc = "auto", cpu = "native")))
    @test strings.optimize === :O3 && strings.libraries === :bundle && strings.vector_math === :auto && strings.gc === :auto && strings.cpu === :native
    @test CompilationOptions(CompilationOptions(); cpu = "skylake").cpu == "skylake" && CompilationOptions(CompilationOptions(); target = "x86_64-unknown-linux-gnu").target isa String
    @test resolved(first(SR.parse_options(pairs((; optimize = "O3"))))).stages.level === :O3
    @test_throws ArgumentError resolved(first(SR.parse_options(pairs((; optimize = "O1")))))
    @test_throws ArgumentError resolved(first(SR.parse_options(pairs((; gc = "yes")))))
    @test_throws MethodError CompilationOptions(; limits = (; split = 8)) # (not an option any more)
end
