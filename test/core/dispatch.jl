# Dynamic dispatch on abstract types: resolved when compiling, by union splitting over the concrete subtypes (`src/dispatch.jl`)

abstract type DAnimal end
abstract type DPet <: DAnimal end
struct DDog <: DPet; age::Int; end
struct DCat <: DPet; age::Int; end
struct DCow <: DAnimal; weight::Float64; end
struct DFish <: DAnimal; n::Int; end
struct DHen <: DAnimal; eggs::Int; end
struct DBee <: DAnimal; hives::Int; end
dvalue(a::DDog) = a.age * 10
dvalue(a::DCat) = a.age * 20
dvalue(a::DCow) = round(Int, a.weight)
dvalue(a::DFish) = a.n
dvalue(a::DHen) = a.eggs + 1000
dvalue(a::DBee) = a.hives * 7
dkind(::DPet) = 1
dkind(::DAnimal) = 2
dname(a::DDog) = "dog"
dname(a::DCow) = "cow"
dname(a::DAnimal) = "other" # (the types without a method of their own)
dmix(a::DDog, b::DCat) = 1
dmix(a::DCat, b::DDog) = 2
dmix(a::DAnimal, b::DAnimal) = 3
dsize(a::DDog) = 1          # (results of different types)
dsize(a::DCow) = 2.5
dsize(a::DAnimal) = "big"
dany(x::Int) = 1
dany(x::Any) = 100
struct DUnregistered; v::Int; end
dnamed(x::Int) = x
dnamed(x::DUnregistered) = x.v
const DALL = DAnimal[DDog(3), DCat(2), DCow(450.5), DFish(12), DHen(5), DBee(2)]

abstract type DOpen end        # (a parametric subtype, whose instances can't be listed)
struct DOpenA{T} <: DOpen; x::T; end
struct DOpenB <: DOpen; x::Int; end
struct DOpenC <: DOpen; x::Int; end
struct DOpenD <: DOpen; x::Int; end
struct DOpenE <: DOpen; x::Int; end
dopen(a::DOpenA) = 1
dopen(a::DOpenB) = 2
dopen(a::DOpenC) = 3
dopen(a::DOpenD) = 4
dopen(a::DOpenE) = 5

@testset "Dispatch on abstract types" begin
    zoo() = DALL # (types that are not known when compiling)
    @testset "six types, two levels of abstract types" begin
        @test static_result(() -> (s = 0; for a in zoo(); s += dvalue(a); end; s)) == sum(dvalue, DALL)
        @test static_result(() -> sum(dvalue, zoo())) == sum(dvalue, DALL)
    end
    @testset "fallbacks and specificity" begin
        @test static_result(() -> sum(dkind, zoo())) == sum(dkind, DALL)
        @test static_result(() -> sum(a -> length(dname(a)), zoo())) == sum(a -> length(dname(a)), DALL)
    end
    @testset "two arguments" begin
        f() = (z = zoo(); s = 0; for a in z, b in z; s += dmix(a, b); end; s)
        @test static_result(f) == f()
    end
    @testset "results of different types" begin
        f() = (s = 0.0; for a in zoo(); r = dsize(a); s += r isa Int ? r : r isa Float64 ? r : length(r); end; s)
        @test static_result(() -> round(Int, f())) == round(Int, f())
    end
    @testset "Union{Nothing,T}, and a Dict of them" begin
        f() = (d = Dict{Int, DAnimal}(); d[1] = DALL[1]; d[2] = DALL[3]; s = 0; for (k, a) in d; s += k * dvalue(a); end; s)
        @test static_result(f) == f()
        g() = (x::Union{Nothing, DAnimal} = DALL[2]; x === nothing ? 0 : dvalue(x))
        @test static_result(g) == g()
    end
    @testset "abstract types that can't be listed stay dynamic (and are rejected)" begin
        # (what is stored in the slot is not known: the type of it is only `DOpen`)
        f() = (v = DOpen[Base.inferencebarrier(DOpenB(1))::DOpen, DOpenB(2)]; sum(dopen, v))
        @test static_status(f)[1] == :compile_error
        # (what is stored is known: the types that the slot holds are what is dispatched on)
        f2() = (v = DOpen[DOpenB(1), DOpenC(2)]; sum(dopen, v))
        @test static_result(f2) == f2()
        h() = (v = Any[1, 2.5]; sum(x -> x isa Int ? 1 : 2, v))
        @test static_status(h)[1] == :ok # (the tests of a type are not dispatch)
    end
    @testset "Any, over the registered types" begin
        # (new closures for each, so that nothing is taken from what was inferred for another)
        sum_any() = (v = Any[1, 2.5, 3, Float32(0.5)]; s = 0.0; for x in v; s += x; end; s)
        @test static_result(() -> round(Int, 10 * sum_any())) == round(Int, 10 * sum_any())
        plus_one() = (v = Any[1, 2.5, UInt8(3)]; Float64(v[1] + 1) + Float64(v[2] + 1) + Float64(v[3] + 1))
        @test static_result(() -> round(Int, 10 * plus_one())) == round(Int, 10 * plus_one())
        two_any() = (a = Any[1, 2.5]; Float64(a[1] + a[2]))
        @test static_result(() -> round(Int, 10 * two_any())) == round(Int, 10 * two_any())
        sorted_any() = (v = Any[3, 1.5, 2]; sort!(v); Float64(v[1]) * 10 + Float64(v[3]))
        @test static_result(() -> round(Int, sorted_any())) == round(Int, sorted_any())
        # printing a value of `Any`, as `show` does
        @test static_status(() -> (for x in Any[1, "a", 2.5, :s, nothing, 'c']; println(x); end; 1))[1] == :ok
        # a method for `Any` is called for the types that are registered as well
        any_fallback() = (v = Any[1, "a", 2.5]; s = 0; for x in v; s += dany(x); end; s)
        @test static_result(any_fallback) == any_fallback()
    end

    @testset "a type that is not registered is an error when running, and registering it" begin
        exe_output(f; kwargs...) = begin
            main = StaticRuntime.make_main(f)
            exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)); kwargs...)
            out = IOBuffer()
            # (what the program says when it stops is on the standard error)
            p = run(ignorestatus(pipeline(`$exe`; stdout = devnull, stderr = out)))
            return p.exitcode, String(take!(out))
        end
        # (a type that the program stores in the slot is dispatched on as well, registered or not)
        @test static_result(() -> (v = Any[1, DUnregistered(7)]; s = 0; for x in v; s += dnamed(x); end; s)) == 1 + 7
        # (what is stored is not known here, so it is the registered types; and the types that the program makes, which is what is left out with `STATIC_RUNTIME_UNIVERSE=0`)
        unknown_store() = (v = Any[1, Base.inferencebarrier(DUnregistered(1))::Any]; s = 0; for x in v; s += dnamed(x); end; s)
        @test static_result(unknown_store) == 1 + 1
        withenv("STATIC_RUNTIME_UNIVERSE" => "0") do
            code, out = exe_output(unknown_store)
            @test code == 1
            @test occursin("MethodError", out) && occursin("dnamed", out)
        end
        add_dispatch_candidates!(DUnregistered)
        @test static_result(() -> (v = Any[1, DUnregistered(5)]; s = 0; for x in v; s += dnamed(x); end; s)) == 1 + 5
        reset_registrations!() # (what was registered here is for this test: the files after it are compiled with the types that the tests have in common)
    end

    @testset "compiling says what was resolved over the registered types" begin
        # the messages about the registered types that compiling `f` logs (at the debug level, which `JULIA_DEBUG` shows)
        function dispatch_messages(f)
            logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
            Base.CoreLogging.with_logger(() -> static_result(f), logger)
            return filter(r -> occursin("registered types", r.message), logger.logs)
        end
        warned() = (v = Any[1, 2.5]; Float64(v[2] * 3))
        msgs = dispatch_messages(() -> round(Int, warned()))
        @test length(msgs) == 1 && msgs[1].level == Base.CoreLogging.Debug
        @test occursin("*", string(msgs[1].kwargs[:calls]))
        # (not shown unless asked for: nothing is logged at the default level)
        quiet() = (v = Any[1, 2.5]; Float64(v[2] * 5))
        @test_logs static_result(() -> round(Int, quiet()))
        # (not for types that are all listed)
        listed() = (z = DALL; sum(dvalue, z))
        @test isempty(dispatch_messages(listed))
    end

    # LLVM turns tests of a tag against the addresses of several types into a `switch` on `(tag + C)` rotated, with the numbers of the
    # cases computed from the addresses of the types *in this process*, and so it is not right for the tags of the binary (which are
    # the addresses of the types that are in it): all of the tests then fail, and the last method is called, for every type. The types
    # must not be numbers while the code is optimized, so what LLVM would have to do that with is not there.
    @testset "the tests of the types are not arithmetic on addresses" begin
        SC = StaticRuntime.StaticCompiler
        # (what the code has of the types when it has been optimized, which is when the runtime is added to it)
        type_numbers = Ref(-1)
        check(mod) = (type_numbers[] = length(StaticRuntime.Runtime.type_number_constants(mod)) +
                                       count(a -> StaticRuntime.Runtime.object_type(a) === DataType, keys(StaticRuntime.Runtime.inttoptr_constants(mod)));
                      StaticRuntime.Runtime.link_runtime!(mod))
        main = StaticRuntime.make_main(() -> (s = 0; for a in DALL; s += dvalue(a); end; s))
        ir = SC.GPUCompiler.JuliaContext() do ctx
            mod = static_llvm_module(main, Tuple{Int, Ptr{Ptr{UInt8}}}; llvm_postprocess = check)
            try string(mod) finally SC.LLVM.dispose(mod) end
        end
        @test type_numbers[] == 0 # (no addresses of types in the code that was optimized: they were globals that stood for them)
        @test !occursin("static_type_", ir) # (and they are the types that are in the binary now)
        # and the right method is called for each type
        @test static_result(() -> dvalue(DALL[2])) == dvalue(DALL[2])
        @test static_result(() -> dvalue(DALL[3])) == dvalue(DALL[3])
    end

    @testset "with the collector in stress mode" begin
        @test static_result(() -> sum(dvalue, zoo()); gc = 2) == sum(dvalue, DALL)
    end
end

# GPUCompiler's functions are specialized for the parameters of this package only: what StaticCompiler compiles on its own is unchanged
@testset "Our compilations only" begin
    SC = StaticRuntime.StaticCompiler
    splitting(params; kwargs...) = SC.GPUCompiler.inference_params(SC.static_job(identity, (Int,); params, kwargs...)).max_union_splitting
    # (also with our method table: it is the parameters that tell)
    @test splitting(SC.StaticCompilerParams(); method_table = StaticRuntime.method_table) == Core.Compiler.InferenceParams().max_union_splitting
    @test splitting(SC.StaticCompilerParams()) == Core.Compiler.InferenceParams().max_union_splitting
    @test splitting(StaticRuntime.OverridesParams(); method_table = StaticRuntime.method_table) >= StaticRuntime.DEFAULT_SPLIT_LIMIT
    # the interpreter of our compilations is of a type of its own (so that the methods that change inference are for it only); StaticCompiler's own
    # compilations have GPUCompiler's interpreter, whatever is loaded
    interpreter(params; kwargs...) = SC.GPUCompiler.get_interpreter(SC.static_job(identity, (Int,); params, kwargs...))
    @test interpreter(StaticRuntime.OverridesParams(); method_table = StaticRuntime.method_table) isa StaticRuntime.OverridesInterpreter
    @test !(interpreter(SC.StaticCompilerParams()) isa StaticRuntime.OverridesInterpreter)
    @test !(interpreter(SC.StaticCompilerParams(); method_table = StaticRuntime.method_table) isa StaticRuntime.OverridesInterpreter)
    # and they infer as they did: what `invokelatest` calls is not known to them
    plain_invokelatest() = Base.invokelatest(+, Base.inferencebarrier(1)::Int, 2)
    @test first(SC.static_code_typed(plain_invokelatest, ())).second === Any
    @test first(static_code_typed(plain_invokelatest, ())).second === Int
end

# A call with an argument of the type `Any` that has no method for any of the registered types (the only method is for a `Vector`, which
# is not one of them) is left to Julia, which tests the type of the argument: closing it to the registered types would make the call an
# error, and what calls it infer as `Union{}`.
only_vector(v::Vector) = length(v)
call_only_vector(x) = only_vector(x)
@testset "Calls over the registered types that no method fits" begin
    @test static_result(() -> call_only_vector(Base.inferencebarrier([1, 2, 3]))) == 3
end

# `invokelatest(f, args...)` is the call `f(args...)` (inference takes it for that: there are no newer methods in a program)
invokelatest_square(x) = x * x
@testset "invokelatest" begin
    @test static_result(() -> Base.invokelatest(invokelatest_square, Base.inferencebarrier(7)::Int)) == 49
end

# A method that is `@nospecializeinfer` (`Makie`'s `node_pairs`) is inferred for the types that it is declared with, so what it does with the fields of a `NamedTuple` that has no fields known (`nfields`, `getfield(nt, i)`)
# is a call of the runtime. A compilation infers it for the types of the call (`Settings.precise_nospecializeinfer`), and puts the flag of the method back when it is done.
Base.@nospecializeinfer @noinline function nsi_total(@nospecialize(nt::NamedTuple))
    s = 0.0
    for i in 1:nfields(nt)
        s += Float64(getfield(nt, i))
    end
    return s
end
@testset "@nospecializeinfer methods are inferred for the types of the call" begin
    @test static_result(() -> round(Int, 10 * nsi_total((a = opaque(1), b = 2.5, c = 3)))) == 65
    @test only(methods(nsi_total)).nospecializeinfer # (as it was)
    # (and with the old behavior, which is asked for by `STATIC_RUNTIME_NOSPECIALIZEINFER=0`, the fields are not known)
    try
        ENV["STATIC_RUNTIME_NOSPECIALIZEINFER"] = "0"
        @test static_status(() -> round(Int, 10 * nsi_total((a = opaque(2), b = 2.5, c = 3))))[1] == :compile_error
        @test only(methods(nsi_total)).nospecializeinfer
    finally
        delete!(ENV, "STATIC_RUNTIME_NOSPECIALIZEINFER")
    end
end

# `getfield(x, i)` with an index that is not known, of a struct or a tuple that has fields of different types, is `jl_get_nth_field_checked`: a comparison with each index gives each field its own type (`index_field`)
@testset "getfield with an index that is not a constant" begin
    check_cases([
        "tuple"        => () -> (t = (opaque(1), 2.5, 3); s = 0.0; for i in 1:3; s += Float64(getfield(t, i)); end; round(Int, 10 * s)),
        "namedtuple"   => () -> (t = (a = opaque(1), b = 2.5f0, c = 0x03); s = 0.0; for i in 1:3; s += Float64(getfield(t, i)); end; round(Int, 10 * s)),
        "struct"       => () -> (b = DDog(opaque(3)); getfield(b, opaque(1))),
    ])
    @test static_status(() -> (t = (opaque(1), 2.5); getfield(t, opaque(5))))[1] in (:runtime_error, :mismatch)
end

# A call over the types of an argument is made over the ones that some method fits: the others are a `MethodError` whatever the program does, and each of them counts for the limit on the number of cases a call is split in
# (`with_methods`). A call of three values of the type `Any` to a function that has methods for three types is 27 cases, not the 12167 that the registered types make.
few_methods(a::Int, b::Int, c::Int) = a + b + c
few_methods(a::Float64, b::Float64, c::Float64) = round(Int, a + b + c)
few_methods(a::String, b::String, c::String) = length(a) + length(b) + length(c)
@testset "Calls over the types that a method fits" begin
    f() = few_methods(anyvalue(opaque(2)), anyvalue(opaque(3)), anyvalue(4)) + few_methods(anyvalue(2.5), anyvalue(1.5), anyvalue(1.0)) + few_methods(anyvalue("ab"), anyvalue("c"), anyvalue("de"))
    old = StaticRuntime.DISPATCH_STATS_ON[]
    try
        StaticRuntime.DISPATCH_STATS_ON[] = true
        empty!(StaticRuntime.DISPATCH_STATS)
        @test static_result(f) == f()
        @test !isempty(StaticRuntime.DISPATCH_STATS)
        @test maximum(s.cases for s in values(StaticRuntime.DISPATCH_STATS)) <= 27
    finally
        StaticRuntime.DISPATCH_STATS_ON[] = old
    end
    # (as it was, with `STATIC_RUNTIME_METHOD_FILTER=0`: the same answer, over all the registered types)
    withenv("STATIC_RUNTIME_METHOD_FILTER" => "0") do
        @test static_result(f) == f()
    end
    # a function with a method for every type, and a type that has a method only for the generic one
    @test static_result(() -> dkind(anyvalue(DDog(1))) + dkind(anyvalue(DCow(2.0)))) == 3
end
# A call over the registered types and the universe is made over more types than the values can be, and for some the code can not be compiled (a `show` that needs the runtime of Julia,
# here). That is not an error of the program, which never has a value of it there: the type is left out of the call (`prune_unviable!`), and compiling says so. A value of it is a `MethodError`.
struct DUnviable; x::Int; end
Base.show(io::IO, ::DUnviable) = (Core.eval(Main, :(1 + 1)); print(io, "DUnviable"))
const D_UNVIABLE_HOLDER = Any[DUnviable(1), 2] # (the program has the type: it is in the universe)
@testset "A case of a call that can not be compiled is left out" begin
    f() = (println(D_UNVIABLE_HOLDER[2]); println(anyvalue(opaque(41))); 0)
    status, detail = @test_logs (:warn, r"not made over `DUnviable`") match_mode = :any static_status(f)
    @test status == :ok
    @test detail == ""
end

# An abstract type of the program (that can't be listed: it has a parametric subtype) of which the program makes no object has no objects at all: a call on one is a `MethodError`, as for
# a type that is not registered, and is not left to the runtime. (The `Vector{AlgebraicVariable}` of Ferrite's `DofHandler`, which nothing is ever added to.)
abstract type DNothing end
struct DNothingA{N} <: DNothing; xs::NTuple{N, Int}; end
mutable struct DNothingHolder; items::Vector{DNothing}; end
@noinline dnothing_holder(n) = DNothingHolder(Vector{DNothing}(undef, n))
dnothing_size(a::DNothing) = length(a.xs)
@testset "An abstract type that nothing makes an object of" begin
    check_cases([
        "a loop over a Vector of it that is empty"    => () -> (h = dnothing_holder(opaque(0)); s = 0; for a in h.items; s += dnothing_size(a); end; s + opaque(7)),
        "a field read of its elements that is empty"  => () -> (h = dnothing_holder(opaque(0)); length(h.items) + sum(a -> length(a.xs), h.items; init = 0) + opaque(2)),
    ])
end

# A method that is declared `Base.@constprop :aggressive` has code that depends on its constants: a type with a keyword as a parameter. It is called with them where it is inlined (Julia inlines only
# what is small), and not with the keyword as an argument, which makes the type when the program runs.
struct DConstant{F}; x::Int; end
Base.@constprop :aggressive function dconstant(x::Int, n::Int; flag::Bool = false)
    s = x
    for i in 1:n
        s = s * 31 + i
        s ⊻= s >> 7
        s += (i % 3 == 0 ? 11 : 5) * (s & 15)
        s -= (i % 5 == 0 ? 3 : 1) * (s & 7)
    end
    for i in 1:n
        s = s * 17 + i * x
        s ⊻= s >> 5
        s += (i % 7 == 0 ? 13 : 3) * (s & 31)
        s -= (i % 11 == 0 ? 5 : 2) * (s & 3)
        s = s % 1000003 + (flag ? 1 : 0)
    end
    for i in 1:n
        s = s * 19 + i * x
        s ⊻= s >> 3
        s += (i % 7 == 0 ? 13 : 3) * (s & 31)
        s -= (i % 11 == 0 ? 5 : 2) * (s & 3)
        s = s % 1000033
    end
    return DConstant{flag}(s)
end
dconstant_flag(::DConstant{F}) where {F} = F
@testset "A method that asks for constants gets them" begin
    check_cases([
        "a type made from a keyword"         => () -> (a = dconstant(opaque(3), 5); b = dconstant(opaque(3), 5; flag = true); Int(dconstant_flag(a)) * 100 + Int(dconstant_flag(b)) * 10 + (a.x == b.x)),
    ])
end
