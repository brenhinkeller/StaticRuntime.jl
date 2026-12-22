# Tuples of elements of different types, which are indexed and iterated with an index that is not known when compiling (`for x in t`, `iterate`, `collect`, and
# `Dict(:a => 1, :b => "x")`, which goes through the pairs as a tuple): the type of the element depends on the index.

tu_p(x) = (println(x); 0)
const TU_HET = (1, "ab", 2.5, :sym, 'c')
const TU_PAIRS = (:a => 1, :b => "x", :c => 2.5)

@testset "Tuples of different types" begin
    tu_for_print() = (for x in (1, "a", 2.5); println(x); end; 0)
    tu_for_lengths() = (n = 0; for x in ("ab", 'c', :sym); n += length(string(x)); end; n)
    tu_for_const() = (n = 0; for x in TU_HET; n += length(string(x)); end; n)
    tu_index_runtime() = (i = Base.inferencebarrier(2)::Int; length(string(TU_HET[i])) + length(string(TU_HET[Base.inferencebarrier(4)::Int])))
    tu_index_bounds() = @opaque((i = Base.inferencebarrier(9)::Int; try; TU_HET[i]; 0; catch e; e isa BoundsError ? 1 : 2; end))
    tu_index_zero() = @opaque((i = Base.inferencebarrier(0)::Int; try; TU_HET[i]; 0; catch e; e isa BoundsError ? 1 : 2; end))
    tu_collect() = length(collect((1, "a", 2.5)))
    tu_collect_values() = (v = collect(TU_HET); length(v) + length(string(v[2])))
    tu_homogeneous() = @opaque((s = 0; for x in (1, 2, 3); s += x; end; s))
    tu_union_field() = @opaque((s = 0; for x in (1, 2.5, 3); s += round(Int, x); end; s))
    tu_map() = sum(length, map(string, TU_HET))
    tu_reverse_first() = (t = (opaque(7), "str", opaque(2.5)); length(string(first(reverse(t)))) + length(t)) # (a tuple of values that are made when the program runs: a constant one is reversed by the compiler)
    tu_zip_same() = @opaque((s = 0; for (a, b) in zip((1, 2), ("x", "yy")); s += a + length(b); end; s))
    tu_in() = @opaque((1 in (1, "a")) + 2 * ("a" in (1, "a")) + 4 * (:q in (1, "a")))

    tuple_cases = [tu_for_print, tu_for_lengths, tu_for_const, tu_index_runtime, tu_index_bounds, tu_index_zero,
        tu_collect, tu_collect_values, tu_homogeneous, tu_union_field, tu_map, tu_reverse_first, tu_zip_same, tu_in,]

    check_cases(tuple_cases)
end

# what inference finds for them is what Julia finds (the type of the elements is not lost)
# `fieldtype(T, i)` of a type that is known by an index (or a name) that is not: Julia reads the field types of the type
# object, which a type in the binary does not have (it was `String` for every field, silently); and `show` of a
# `NamedTuple`, which compares the type of each field with it, and writes the names as Base does (`Meta.isidentifier`)
@noinline ft_index(i) = i + opaque(0)
@testset "Field types by an index that is not known" begin
    check_cases([
        "fieldtype by an index"     => () -> (T = typeof((opaque(1), "x", 2.0)); for i in 1:3; println(fieldtype(T, ft_index(i))); end; 0),
        "fieldtype by a name"       => () -> (T = typeof((a = opaque(1), b = "x")); for s in (:a, :b); println(fieldtype(T, Symbol(string(s, opaque(0) == 0 ? "" : "z")))); end; 0),
        "show of a NamedTuple"      => () -> (println((a = opaque(1), b = "x", c = 2.0)); 0),
        "show after merge"          => () -> (println(merge((a = opaque(1), b = "x"), (c = 2.0,))); 0),
        "names that are not plain"  => () -> (println((α = opaque(1), var"a b" = 2, var"true" = 3)); 0),
        "isidentifier"              => () -> (println(Base.isidentifier(string("x", opaque(1))), Base.isidentifier(string(opaque(1), "x")), Base.isidentifier(string("δ", opaque(1)))); 0),
    ])
end

@testset "Types of tuple elements" begin
    t_iter(i::Int) = iterate(TU_HET, i)
    ours = last(first(StaticRuntime.static_code_typed(t_iter, (Int,))))
    @test ours == only(Base.return_types(t_iter, (Int,)))
    @test ours != Any
end

@testset "Iterating a tuple of different types" begin
    check_cases([
        "iterating a mixed tuple" => () -> (s = 0; for x in (1, 2.5, 3); s += x; end; println(s); 0),
        "tuple/loop" => @opaque(() -> (s = 0; for x in (1, 2, 3); s += x; end; s)),
    ])
end

# `(; label, value)` with a `value` of the type `Any`: its type is made of the type of the tuple, which is the type of the values when the program runs (StyledStrings makes its annotations this way)
tu_any_value() = Base.inferencebarrier(time_ns() >> 63 == 0 ? :red : 1)
tu_make(label::Symbol, value) = (; label, value)
tu_make3(r, label::Symbol, value) = (; region = r, label, value)
@testset "NamedTuples made of a value of the type Any" begin
    check_cases([
        "two fields"      => () -> (a = tu_make(:face, tu_any_value()); a.label === :face && a.value === :red ? 1 : 0),
        "three fields"    => () -> (a = tu_make3(2:5, :face, tu_any_value()); first(a.region) + length(a.region) + (a.value === :red ? 10 : 0)),
        "in a Vector"     => () -> (v = Vector{@NamedTuple{label::Symbol, value::Any}}(); push!(v, tu_make(:a, tu_any_value())); push!(v, tu_make(:b, 3)); length(v) + (v[2].value === 3 ? 10 : 0)),
        "a mix"           => () -> (a = tu_make(:x, opaque("text")); b = tu_make(:y, opaque(2.5)); ncodeunits(a.value) + b.value),
    ])
end


@testset "Dicts of different value types" begin
    # `Dict` of pairs of different types
    di_mixed() = (d = Dict(:a => 1, :b => "x"); length(d))
    di_mixed_numbers() = (d = Dict(:a => 1, :b => 2.5); length(d))
    di_typed_any() = (d = Dict{String, Any}("a" => 1, "b" => "x"); length(d))
    di_any_any() = (d = Dict{Any, Any}(1 => "a", "b" => 2.0); length(d))
    di_many_types() = (d = Dict("a" => 1, "b" => "x", "c" => [1, 2], "d" => (1, 2)); length(d))
    di_lookup() = (d = Dict(:a => 1, :b => "x", :c => 2.5); d[:a] + 1 + length(d[:b]) + round(Int, d[:c]))
    di_haskey_get() = (d = Dict("a" => 1, "b" => "x"); haskey(d, "a") + 2 * haskey(d, "z") + 4 * (get(d, "z", 7) == 7))
    di_iterate() = (d = Dict(:a => 1, :b => "x"); n = 0; for (k, v) in d; n += length(string(k)) + length(string(v)); end; n)
    di_print() = (println(Dict(:a => 1, :b => "x")); 0)
    di_repr() = (println(repr(Dict(:a => 1, :b => "x", :c => 2.5))); 0)
    # (the order of iteration depends on the size of the table, which depends on how the Dict is made: with `sizehint!` for one type of pair, growing for the rest)
    di_order_same() = (println(Dict("a$i" => i for i in 1:3)); println(Dict("a1" => 1, "a2" => 2, "a3" => 3, "a4" => 4, "a5" => 5, "a6" => 6, "a7" => 7, "a8" => 8, "a9" => 9, "a10" => 10, "a11" => 11, "a12" => 12)); 0)
    di_order_mixed() = (println(Dict("a1" => 1, "a2" => "x", "a3" => 3, "a4" => "y", "a5" => 5, "a6" => "z", "a7" => 7, "a8" => "w", "a9" => 9, "a10" => "v", "a11" => 11, "a12" => "u")); 0)
    di_order_widening() = (println(Dict(:a => 1, :b => 2, :c => 3.5, :d => 4, :e => 5, :f => "s", :g => 7, :h => 8, :i => 9)); 0)
    di_types() = (println(typeof(Dict(:a => 1, :b => 2.5))); println(typeof(Dict(:a => 1, :b => "x"))); println(typeof(Dict(:a => 1, :b => "x", :c => 2.5)));
                  println(typeof(Dict(1 => 1, 2.0 => 2))); println(typeof(Dict("a" => 1, "b" => nothing))); println(typeof(Dict("a" => 1, "b" => missing))); 0)
    di_empty_and_single() = (println(typeof(Dict())); println(Dict(:a => 1)); println(typeof(Dict(1 => "a", 2 => "b"))); 0)
    di_merge() = (d = merge(Dict(:a => 1), Dict(:b => "x")); length(d))
    di_setindex_mixed() = @opaque((d = Dict{Symbol, Any}(); d[:a] = 1; d[:b] = "x"; d[:c] = 2.5; length(d)))
    di_from_pairs_const() = @opaque((d = Dict(TU_PAIRS...); length(d) + length(d[:b])))
    di_vector_of_tuples() = (d = Dict([(1, "a"), (2, "b")]); length(d))
    di_generator() = @opaque((d = Dict(i => i^2 for i in 1:5); length(d)))
    di_zip() = (d = Dict(zip([1, 2, 3], ["a", "b", "c"])); length(d))
    di_pairs_namedtuple() = @opaque((d = Dict(pairs((a = 1, b = 2))); length(d)))

    dict_cases = [di_mixed, di_mixed_numbers, di_typed_any, di_any_any, di_many_types, di_lookup, di_haskey_get, di_iterate, di_print, di_repr, di_order_same, di_order_mixed,
        di_order_widening, di_types, di_empty_and_single, di_merge, di_setindex_mixed, di_from_pairs_const, di_vector_of_tuples, di_generator, di_zip, di_pairs_namedtuple]

    check_cases(dict_cases)
end

# `eltype` of a tuple type that has types that are not all one: it is the join of them (`Any` for `String` and `Int`), and so is that of the `pairs` of a `NamedTuple` (inference did not find that with the limit that we split a union in)
@testset "`eltype` of the types of a tuple" begin
    check_cases([
        "eltype of a mixed NamedTuple" => () -> length(string(eltype(typeof((; a = "x", b = "y", c = 1 + opaque(0), d = 2))))),
        "eltype of pairs, mixed"       => () -> length(string(eltype(pairs((; a = "x", b = "y", c = 1 + opaque(0)))))),
        "eltype of pairs, one type"    => () -> length(string(eltype(pairs((; a = 1 + opaque(0), b = 2))))),
        "pairs of mixed, iterated"     => () -> (s = 0; for (k, v) in pairs((; a = "xx", b = "y", c = 5 + opaque(0))); s += v isa String ? length(v) : v; end; s),
    ]; batch = false)
end
# `typejoin` of types that are known when compiling is found then (see `Base.typejoin` in src/overrides/collections.jl), so it does not store the types in a `Vector{Any}` that every other one reads: with
# types that are not known (`DataType`), it is Base's
tj_text(T) = (println(T); 0)
@testset "`typejoin` of known types" begin
    check_cases([
        "typejoin of two"             => () -> tj_text(typejoin(Int, Float64)),
        "typejoin of three"           => () -> tj_text(typejoin(Int, Float64, Bool)),
        "typejoin of tuples"          => () -> tj_text(typejoin(Tuple{Int, Float64}, Tuple{Int, Int})),
        "typejoin that is Any"        => () -> tj_text(typejoin(Int, String)),
        "typejoin of a Union"         => () -> tj_text(typejoin(Union{Int, Float64}, Float32)),
        "typejoin of the types of a Union" => () -> (x = opaque(1) > 0 ? 1 : 2.5; y = opaque(1) > 0 ? Float32(1) : 2; tj_text(typejoin(typeof(x), typeof(y)))),
        "promote_type of tuples"      => () -> tj_text(promote_type(Tuple{Int, Float32}, Tuple{Float64, Float64})),
        "eltype of a mixed vector"    => () -> (v = [opaque(1), 2.5, Float32(3)]; println(eltype(v), " ", sum(v)); 0),
        "typejoin stored in a Vector{Any}" => () -> (v = Any[typejoin(Int, Float64), Int]; push!(v, String); println(length(v)); 0), # (a type read back out of a `Vector{Any}` is not supported yet)
    ])
end
# A tuple that has an element of a few types (`Tuple{Union{Vector{Float64},Vector{ComplexF64}},Int}`) is made and read as one of the tuples that it is made of (see `split_tuple` in src/inference/dispatch.jl):
# returned by a function that is not inlined, stored in an array, and made by `enumerate` (Julia makes these with the types of the values, which an executable can't)
@noinline union_tuple(n::Int) = (n > 0 ? [1.0] : [1.0im], n)
const UNION_TUPLE_ANY = Any[1, 2.5]
@testset "Tuples that have an element of a few types" begin
    check_cases([
        "returned by a function that is not inlined" => () -> (p = union_tuple(opaque(1)); p[2] * 10 + length(p[1])),
        "stored in an array"                         => () -> (v = [union_tuple(opaque(1)), union_tuple(opaque(-1))]; length(v[1][1]) * 10 + v[2][2]),
        "made by enumerate"                          => () -> (s = 0.0; for (i, x) in enumerate(UNION_TUPLE_ANY[1:opaque(2)]); s += i * (x::Union{Int, Float64}); end; s),
        "a pair of values of two types"              => () -> (t = (opaque(1) > 1 ? 1 : 2.5, "s"); println(t[1] + 1, " ", t[2]); 0),
    ])
end

# A table of tuples of different lengths, read by an index that is not known (the nodes of the BDF methods of OrdinaryDiffEq): Julia merges the six into a `Tuple{Vararg{Float64}}`, which has no
# element that can be read without the runtime; the result is the union of them
const TUPLE_TABLE = ntuple(n -> ntuple(j -> (1 + cospi((2j - 1) / (2n))) / 2, n), 6)
tuple_table_sum(n) = (nodes = TUPLE_TABLE[n]; s = 0.0; for i in 1:n; s += nodes[i] * i; end; s)
@testset "A tuple of tuples of different lengths" begin
    check_cases([
        "a loop over one of them"       => () -> (println(tuple_table_sum(1 + Int(opaque(2)))); 0),
        "the longest"                   => () -> (println(tuple_table_sum(Int(opaque(5)) + 1)); 0),
        "an index that is out of range" => () -> (try; tuple_table_sum(Int(opaque(6)) + 1); catch e; println(e isa BoundsError); end; 0),
    ])
end

# A type that has a `Bool` in it that is only known when the program runs is one of two types
struct FlagBatch{B, A}; n::Int; end
struct FlagOnly{A}; n::Int; end
flag_batch(b, n) = FlagBatch{3, n % b == 0}(n)
flag_aligned(::FlagBatch{B, A}) where {B, A} = A
flag_only(n) = FlagOnly{iseven(n)}(n)
flag_value(::FlagOnly{A}) where {A} = A
@testset "A type with a Bool that is not known" begin
    check_cases([
        "a flag and a constant, true"  => () -> (println(flag_aligned(flag_batch(Int(opaque(3)), 6))); 0),
        "a flag and a constant, false" => () -> (println(flag_aligned(flag_batch(Int(opaque(4)), 6))); 0),
        "a flag alone, true"           => () -> (println(flag_value(flag_only(Int(opaque(2))))); 0),
        "a tuple type with a Vararg"   => () -> (println(string(typeof(Any[1 "a"; 2.5 :s])) == "Matrix{Any}"); 0),
        "a flag alone, false"          => () -> (println(flag_value(flag_only(Int(opaque(3))))); 0),
    ])
end

# `Val(mode)` where `mode` is a `Symbol` that the code picks from a few constants (a variable assigned them, or `ifelse` of two): the call is made over the symbols that it can be assigned
# (a `Symbol` that a function returns is not: what the code of the caller has is the call). The cases that the `Val` is then made of are the cases of what it is given to
val_mode_of(::Val{:big}) = 1
val_mode_of(::Val{:wide}) = 2
val_mode_of(::Val{:narrow}) = 3
val_mode_of(::Val{:even}) = 4
val_mode_of(::Val{:odd}) = 5
val_mode_of(::Val{:none}) = 6
function val_made(n)
    mode = if n > 10
        :big
    elseif n > 5
        ifelse(n > 7, :wide, :narrow)
    elseif n > 0
        ifelse(iseven(n), :even, :odd)
    else
        :none
    end
    return val_mode_of(Val(mode))
end
struct ValMode{M}; mode::M; end
val_two(n) = ValMode(Val(ifelse(n > 3, :wide, :narrow)))
@testset "A Val of a Symbol that is one of a few" begin
    check_cases([
        "a variable of constants" => () -> (println(sum(n -> val_made(Int(opaque(n))), (12, 8, 6, 4, 3, 0))); 0),
        "ifelse of two, in a field" => () -> (println(val_mode_of(val_two(Int(opaque(5))).mode)); 0),
    ])
end

# A `zip` of a `Vector` of an abstract type that the program makes more than three types of: Julia merges the types of the elements
# into the abstract type, and the tuple that `zip` makes of them is one of the types that the program makes
abstract type ZipShape end
struct ZipA <: ZipShape; x::Int; end
struct ZipB <: ZipShape; x::Int; end
struct ZipC <: ZipShape; x::Int; end
struct ZipD <: ZipShape; x::Int; end
struct ZipE <: ZipShape; x::Int; end
zip_size(s::ZipA) = s.x
zip_size(s::ZipB) = 2s.x
zip_size(s::ZipC) = 3s.x
zip_size(s::ZipD) = 4s.x
zip_size(s::ZipE) = 5s.x
zip_shapes(n) = ZipShape[ZipA(n), ZipB(n), ZipC(n), ZipD(n), ZipE(n)]
function zip_total(n)
    total = 0
    for (name, shape) in zip([:a, :b, :c, :d, :e], zip_shapes(n))
        total += zip_size(shape) + (name === :c ? 100 : 0)
    end
    return total
end
# (the pairs, collected, are not compiled yet: the tuple of `(shape, state)` has the abstract type in its type, which Julia builds with the runtime)
@testset "A zip of an abstract type of more than three types" begin
    check_cases([
        "a loop over the zip"  => () -> (println(zip_total(Int(opaque(2)))); 0),
        "the pairs, collected" => () -> (println(length(collect(zip([:a, :b, :c, :d, :e], zip_shapes(Int(opaque(1))))))); 0),
    ]; broken = ("the pairs, collected",))
end

# A splat of a tuple that has an element of a few types (`args...` in Base's broadcast of a `Vector{Union{Nothing,Int}}`) is unrolled for each of the cases
struct SplatCase{T, Ti}; dof::Ti; coefficient::T; end
@testset "Splats of tuples of a few cases" begin
    check_cases([
        "broadcast assignment of a Vector of a union"  => () -> (v = Union{Nothing, Int}[nothing, 2, nothing]; v .= v[sortperm([opaque(3), 1, 2])]; count(!isnothing, v) * 10 + something(v[2], 0)),
        "with a struct"                                => () -> (v = Union{Nothing, SplatCase{Float64, Int}}[nothing, SplatCase(1, 2.5), nothing]; v .= v[sortperm([opaque(3), 1, 2])]; count(!isnothing, v) * 10 + Int(something(v[2], SplatCase(0, 0.0)).coefficient)),
        "into a function of two tuples"                => () -> (f(a, b, c) = a + b + c; t = (opaque(1) > 1 ? (1, 2) : (3, opaque(4.5))); u = (opaque(1) > 1 ? (5,) : (opaque(6.5),)); f(t..., u...)),
    ])
end

# A splat of a vector into a function that folds its arguments, or prints them (`splat_call`)
sp_ints() = [opaque(3), 1, 4, 1, 5]
sp_words() = [opaque("ab"), "cd"]
sp_floats() = [0.1i for i in 1:opaque(10)]
function splat_folds()
    v, x = sp_ints(), sp_floats()
    println(max(v...), " ", min(v..., -2), " ", +(v...), " ", *(v...))
    println(+(x...), " ", max(0.5, x...), " ", +(v..., x...))
    return +([true, true]...) + (max(Int8.(v)...) isa Int8)
end
function splat_printed()
    v, w = sp_ints(), sp_words()
    println(string(w...), string("<", v..., ">"), *("x", w..., "y"))
    println(v...)
    print("a", w..., 1.5, "\n")
    println(stdout, w...)
    return length(string(sp_floats()...))
end
function splat_of_nothing()
    try
        return max(Int[]...)
    catch
        return opaque(-1)
    end
end

@testset "Splats into folds and printing" begin
    check_cases([splat_folds, splat_printed, splat_of_nothing])
end

# which functions fold is what Julia's methods say: a type that has only the two-argument one folds too
struct SpMod5; x::Int; end
sp_chars() = [Char(opaque(97)), 'b']
Base.:+(a::SpMod5, b::SpMod5) = SpMod5(mod(a.x + b.x, 5))
function splat_other_folds()
    v = [opaque(12), 10, 6]
    println((&)(v...), " ", |(v...), " ", xor(v...), " ", *(sp_chars()...))
    println(+([1.5 + opaque(0)]...), " ", min([opaque(7)]...)) # (of one element)
    # (`+` of `Bool`s is an `Int`, of one of them too: the type is not that of the elements)
    println(+([opaque(1) == 1]...), " ", +([true, opaque(1) == 1, true]...))
    return +([SpMod5(opaque(3)), SpMod5(4), SpMod5(2)]...).x
end

@testset "Splats into other folds" begin
    check_cases([splat_other_folds])
end

# `t[i:j]` of a tuple by a range of a length that is not known (and so what a `Fix` that is called with arguments does, which is how a `ScopedValue` is read, and so what `@info` does) is not a call
# of `collect` over the types of the program (`STATIC_RUNTIME_CENSUS`: `typejoin` and `setindex!` of the `collect` that `ntuple` makes, of the elements of an `Any`)
fix_one(a) = a + 10
fix_sub(a, b, c) = a * 100 + b * 10 + c
fix_keyword(a, b; scale = 1) = (a - b) * scale
fix_too_few() = try; Base.Fix{3}(fix_sub, 1)(opaque(1)); 0; catch e; e isa ArgumentError ? 1 : 2; end
const FIX_SCOPED = Base.ScopedValues.ScopedValue(7)
const FIX_SCOPED_NONE = Base.ScopedValues.ScopedValue{Int}()
slice_unknown() = (t = (1, 2, 3, 4, 5); k = Int(opaque(3)); println(length(t[2:k]), " ", length(t[1:k]), " ", length(t[k:5]), " ", t[2:5], " ", t[1:4], " ", t[3:5]); 0) # (a length that is not known is only given as a length: a tuple of it is not one type)
slice_mixed() = (t = (opaque(1), 2.5, "a"); println(t[1:2], " ", t[2:3], " ", length(t[opaque(2):3])); 0)
slice_scoped() = (println(Base.ScopedValues.with(() -> FIX_SCOPED[] + 1, FIX_SCOPED => opaque(40)), " ", FIX_SCOPED[], " ", Base.ScopedValues.get(FIX_SCOPED_NONE)); 0)
@testset "A tuple indexed by a range, and a Fix called with arguments" begin
    check_cases([
        "a slice, not known"  => slice_unknown,
        "a mixed slice"       => slice_mixed,
        "Fix{1}, no more"     => () -> Base.Fix1(fix_one, opaque(3))(),
        "Fix{1}, two more"    => () -> Base.Fix{1}(fix_sub, opaque(1))(2, 3),
        "Fix{2}, two more"    => () -> Base.Fix{2}(fix_sub, opaque(2))(1, 3),
        "Fix{3}, two more"    => () -> Base.Fix{3}(fix_sub, opaque(3))(1, 2),
        "Fix{2}, one more"    => () -> Base.Fix{2}(fix_keyword, opaque(1))(5),
        "keywords"            => () -> Base.Fix{1}(fix_keyword, opaque(5))(2; scale = 10),
        "too few arguments"   => fix_too_few,
        "a ScopedValue"       => () -> FIX_SCOPED[] + opaque(1),
        "with, and no default" => slice_scoped,
    ])
    for (name, f) in ("a slice" => () -> (t = (1, 2, 3, 4, 5); k = Int(opaque(3)); length(t[2:k])), "a ScopedValue" => () -> FIX_SCOPED[] + opaque(1))
        main = StaticRuntime.make_main(f)
        census = tempname()
        withenv("STATIC_RUNTIME_CENSUS" => census) do
            @test isfile(compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main))))
        end
        @test !isfile(census) || !occursin(r"\btypejoin\b|\b_setindex!", read(census, String))
    end
end
