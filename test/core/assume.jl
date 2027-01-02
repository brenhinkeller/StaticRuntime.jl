# Types that are stated (`@assume`, `@assume_field`: `src/inference/assume.jl`): the call or the field is the one of the code, inferred as it is, and what it gives is of the type that is stated, where inference
# finds a wider one; where the code gives another type, the program stops with a type error.

struct AInfo; x::Int; end
struct ABag; v::Any; end
@noinline ainfo(d::Dict{Symbol, Any}, k::Symbol) = d[k]
@noinline aliar(d::Dict{Symbol, Any}, k::Symbol) = d[k]
@noinline abag(x::Int) = ABag(AInfo(x))
@noinline abag_liar(x::Int) = ABag(Base.inferencebarrier(x + 0.5))

# (a package states these where it is initialized: `__init__`)
StaticRuntime.@assume ainfo(::Dict{Symbol, Any}, ::Symbol)::AInfo
StaticRuntime.@assume aliar(::Dict{Symbol, Any}, ::Symbol)::AInfo
StaticRuntime.@assume_field ABag.v::AInfo

# a field that holds what the objects that are made when compiling hold (`@assume_field_embedded`): a function that stores a value of a type that is not known in the field (a `@nospecialize` parameter) does not count
mutable struct EBox; v::Any; end
const EB = EBox(AInfo(7))
eget(x::AInfo) = x.x
eget(x::Int) = x
@noinline eset!(b::EBox, @nospecialize(x)) = (b.v = x; nothing)
StaticRuntime.@assume_field_embedded EBox.v

@testset "Types that are @assumed" begin
    @testset "the type of a call" begin
        check_cases(["a call of a method that gives Any" => () -> (d = Dict{Symbol, Any}(:a => AInfo(opaque(3))); ainfo(d, :a).x + opaque(0))]; batch = false)
    end
    @testset "the type of a field" begin
        check_cases(["a field of the type Any" => () -> (abag(opaque(4)).v.x)]; batch = false)
    end
    @testset "the type of what is embedded" begin
        check_cases(["a store of a value of a type that is not known" => () -> (eset!(EBox(AInfo(1)), Base.inferencebarrier(AInfo(opaque(2)))); eget(EB.v) + opaque(0))]; batch = false)
    end
    @testset "a macro with the wrong form is an error" begin
        @test_throws ArgumentError @macroexpand StaticRuntime.@assume_field_embedded EBox
        @test_throws ArgumentError StaticRuntime.assume_field_embedded!(EBox, :nothere)
        @test_throws ArgumentError @macroexpand StaticRuntime.@assume ainfo
        @test_throws ArgumentError @macroexpand StaticRuntime.@assume_field ABag::AInfo
        @test_throws ArgumentError StaticRuntime.assume_return!(Int, Int)
        @test_throws ArgumentError StaticRuntime.assume_field!(ABag, :nothere, Int)
    end
end

# what is stated is checked: a program in which the call, or the field, has another type stops with a type error, and does not go on as if it had the type
@eval assume_wrong_call(argc::Int, argv::Ptr{Ptr{UInt8}}) = (d = Dict{Symbol, Any}(:a => opaque(5) + 0.5); println(aliar(d, :a).x); 0)
@eval assume_wrong_field(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(abag_liar(opaque(1)).v.x); 0)
@eval assume_wrong_embedded(argc::Int, argv::Ptr{Ptr{UInt8}}) = (eset!(EB, Base.inferencebarrier(opaque(1) + 0.5)); println(eget(EB.v)); 0)
@testset "What is @assumed is checked" begin
    # (the program stops, and says which assertion it was: the type that was assumed, and where)
    for main in (assume_wrong_embedded, assume_wrong_call, assume_wrong_field)
        code, err = run_main_failing(main)
        @test code != 0
        @test occursin("TypeError: in typeassert, expected AInfo", err)
    end
end

# what a sample says (`record_types!`): a function that gives a `Vector{Any}` whose elements are stored where the compiler does not see their types. Their types are those of the sample, for what the function gives and for the places that hold them
@noinline recorded_vector(n::Int) = (v = Any[]; push!(v, Base.inferencebarrier(n)); push!(v, Base.inferencebarrier(n + 0.5)); v)
@testset "Types that are recorded" begin
    StaticRuntime.clear_assumptions!()
    sample = record_types!(recorded_vector, 3)
    @test sample == Any[3, 3.5]
    @test (Tuple{typeof(recorded_vector), Int}, Vector{Any}) in StaticRuntime.REGISTRY.returns
    @test StaticRuntime.REGISTRY.fields[(:elem, Any, nothing)] == Union{Int, Float64}
    # (a second sample adds to the first)
    record_types!(recorded_vector, 4)
    @test StaticRuntime.REGISTRY.fields[(:elem, Any, nothing)] == Union{Int, Float64}
    check_cases(["a sum over what a sample recorded"  => () -> (v = recorded_vector(opaque(3)); println(sum(v)); 0),
                 "a loop over what a sample recorded" => () -> (v = recorded_vector(opaque(3)); s = 0.0; for x in v; s += x; end; println(s); 0)]; batch = false)
    StaticRuntime.clear_assumptions!()
end
