# Overrides for collections and tuples: vector literals, tuple indexing and iteration, `prod`, `splice!`, the element
# types of broadcasts and tuple types, fields of `nothing`, `unsafe_wrap`, `∘`, and `Dict` of pairs of different types.

# `[x, y, ...]` (`Base.vect`) fills the vector with a loop over its arguments, `X[i]`. For arguments of different
# types (an `Any[1, "a"]`) the type of that depends on `i`, which is not known when compiling, so it is a
# dynamic call. Recursing over the arguments gives each its own type.
@consistent_override function Base.vect(X...)
    isempty(X) && return Vector{Any}()
    a = Vector{Base.promote_typeof(X...)}(undef, length(X))
    vect_fill!(a, 1, X...)
    return a
end

# the same for `Any[x, y, ...]`, which is `getindex(Any, x, y, ...)` (only for `Any`, where the types of the
# elements differ; for the others, Base's method is the one that compiles well). It is a `@consistent_override` as `vect` is:
# the `NamedTuple` that code makes from the keywords that are left (`sort(::OrderedDict)`) is folded only through consistent methods
@consistent_override function Base.getindex(::Type{Any}, vals...)
    a = Vector{Any}(undef, length(vals))
    vect_fill!(a, 1, vals...)
    return a
end

vect_fill!(a, i) = a

function vect_fill!(a, i, x, xs...)
    @inbounds a[i] = x
    return vect_fill!(a, i + 1, xs...)
end

# `t[i]` of a tuple (and so a loop over one, `iterate`, `collect`, `enumerate`, `Dict(pairs...)`) with an `i` that is
# not known when compiling is `getfield(t, i)`, which for the elements of different types has a type that depends on
# `i`: Julia makes it a call of the runtime that looks the field up and boxes it. One comparison for each element gives
# each its own type, and the result is the union of them, which is split when it is used (as the value of a `Union` is);
# for a constant `i` the comparisons are folded, and for a tuple of one type they are selects. There is a method for
# each number of elements up to 32 (more are `getfield`), written out: a recursion over the tuple is not inlined, and
# then a constant `i` no longer finds the element without making the tuple, which for a type of element that is a
# `Union` is made by the runtime (the `iterate` of an array returns such a tuple, and the element is taken out of it by
# `y[1]`); nor is the method that calls these, unless it is `@inline`. Not a generated function: they can't be inferred
# for a tuple type that is not concrete, as `Tuple{Union{Int,String},Int}`, the type of what `iterate` returns, is not.
@inline tuple_pick(t::Tuple, i::Int) = getfield(t, i)

for n in 2:32
    pattern = Expr(:curly, :Tuple, ntuple(_ -> :Any, n)...)
    chain = :(throw(BoundsError(t, i)))
    for k in n:-1:1
        chain = :(i == $k ? getfield(t, $k) : $chain)
    end
    @eval @inline tuple_pick(t::$pattern, i::Int) = $chain
end

# (the call that the compiler looks at, to give a tuple of tuples the type of its elements: see below)
@inline tuple_getindex(t::Tuple, i::Int) = tuple_pick(t, i)

# `t[i]` of a tuple whose elements are tuples of different types (a table of `NTuple{n,Float64}` for n = 1 to 6, as `ntuple(n ->
# ntuple(..., n), 6)`), with an `i` that is not known: the chain above merges them, which Julia does for more than a few
# into `Tuple{Vararg{Float64}}`, a type that has no length, and so no element that can be read without the runtime. The result is
# the union of the types of the elements, and is split when it is used. (For a concrete type of the tuple: see
# `tuple_of_tuples` in inference/tuples.jl, which sends the calls here.)
@generated function tuple_of_tuples_getindex(t::Tuple, i::Int)
    U = Union{fieldtypes(t)...}
    return :(Core.typeassert(tuple_pick(t, i), $U))
end

# (`@consistent_override`, as for `vect` above and `prod` below: the only ones of this package that need it. They give what
# Base's methods give, and code that works on tuples and their types, as `diff_names` of `NamedTuple` (`ndigits` and every
# function with keywords call it), is folded by the compiler to a constant, which it does not do for a call that reaches a
# method that is only an overlay)
@consistent_override @inline Base.getindex(t::Tuple, i::Int) = tuple_getindex(t, i)

# Base's `iterate` of a tuple is `@nospecialize`d, so it is compiled for any tuple, and its `t[i]` is a `getfield` with
# an index that is not known: for a tuple that has elements stored inline next to ones that are references
# (`Tuple{Int,Any}`, which `string(1, x)` is called with), that is not code that can be made without the runtime. This
# one is specialized for the tuple, and so uses the `getindex` above.
@consistent_override @inline Base.iterate(t::Tuple, i::Int = 1) = (1 <= i <= length(t)) ? (@inbounds(t[i]), i + 1) : nothing

# The product of a tuple of integers (`length` of an `Array` is `prod(size(a))`) as a loop, with the same result: Base's
# is `*(x...)` and a fold that is written out for up to 32 elements, which for a tuple whose length is not known when
# compiling (`length(::Array{Any})`, of the method of `setindex!` that Base has for an `Array{Any}`, where the code has
# an `Array` whose number of dimensions is not known) is code of 400 statements that Julia's optimizer took more than
# ten seconds over, for each of the two folds. The loop is made into the same code for a tuple whose length is known.
# (Not for the empty tuple, whose type has no `T`: Base's, `prod(()) = 1`.)
@consistent_override function Base.prod(t::Tuple{T, Vararg{T}}) where {T<:Base.BitInteger}
    p = t[1]
    for i in 2:length(t)
        p *= t[i]
    end
    return p
end

# `splice!` of a vector, written with `deleteat!` and `insert!` (Base's has a tuple of unknown type in it)
@override function Base.splice!(a::Vector, i::Integer, ins = Base._default_splice)
    v = a[i]
    deleteat!(a, i)
    k = 0
    for x in ins
        insert!(a, i + k, x)
        k += 1
    end
    return v
end

@override function Base.splice!(a::Vector, r::AbstractUnitRange{<:Integer}, ins = Base._default_splice)
    v = a[r]
    deleteat!(a, r)
    k = 0
    for x in ins
        insert!(a, first(r) + k, x)
        k += 1
    end
    return v
end

## The type of the result of a broadcast
#
# `broadcast` makes the array of the result with the type that `Broadcast._bc_eltype` is inferred to return, which Base
# gives as `_broadcast_getindex(inferencebarrier(x), i)::eltype(x)`: the barrier makes `x` a value of the type `Any`,
# and the type assertion is what says what it is. With our compiler an `Any` is closed over the registered types (see
# dispatch.jl), and the assertion keeps what of them is `eltype(x)`: that is `Float64`, `Int` or `Bool`, which are
# registered, but is nothing for `ComplexF64` or `Rational`, which are not, so that the result was inferred to be an
# array of `Union{}` (what `copy` makes when the type is not known) and what used it was a call without a method. The
# matrix is not hidden here: inference of `getindex` of the matrix gives the type itself, and the assertion says it as
# before.
@override Base.Broadcast._bc_eltype(x, i) = Base.Broadcast._broadcast_getindex(x, i)::eltype(x)

## `eltype` of a tuple type
#
# `eltype(Tuple{String,String,Int,Int})` (what `eltype` of a `NamedTuple`, and so of the `pairs` of one, is) is
# `Base._compute_eltype`: the join of the types that the tuple has, which Julia finds by running the loop when it is
# inferred (the function is marked as one that is always the same). With the number of types that we split a union in
# (see `split_limit`) inference does not run it, but follows it, and what it finds is not what the loop gives:
# `Union{Type{String},Type{Union{}}}` for `Tuple{String,String,Int,Int}`, where Julia has `Any`, so that a `Pairs` that
# was made with it had a type that no value has, and the code after it was taken to be unreachable. The answer is a fact
# about the type, so it is given as it is found when compiling, for the type that the tuple is of.
if isdefined(Base, :_compute_eltype)
    @override @generated function Base._compute_eltype(t)
        T = t isa DataType && t <: Type && length(t.parameters) == 1 && t.parameters[1] isa Type ? t.parameters[1] : nothing
        T === nothing && return :(Any) # (the type is not known when compiling: `Any` is every eltype's bound)
        return QuoteNode(Base._compute_eltype(T))
    end
end

## `typejoin` of types that are known
#
# `typejoin(Int, Float64, Bool)`, `promote_type` of tuples, and the `Dict` and `Vector` of values of different types are
# `typejoin` of types, which Julia computes when the program runs: it stores the types in a `Vector{Any}` and reads them
# from a `svec`, and inference knows none of them (they are `Any`), so a slot that holds the elements of every
# `Vector{Any}` of the program was given up for it, and every read from one was a type that is not known. The types are
# known when compiling, so the answer is found then, as Julia does it. (A call with a type that is not known, `DataType`,
# is not covered by this: it is Base's.)
@override @generated Base.typejoin(::Type{A}, ::Type{B}) where {A, B} = QuoteNode(Base.typejoin(A, B))

# A field of `x::Union{Node,Nothing}` (`node.next.value`, `node.next.value = 1`) is an error where `x` is `nothing`.
# `setproperty!` has one method for all types, which finds the type of the field with `fieldtype(typeof(x), f)`: that is
# dynamic for a union, and so is `getfield(x, f)`, which Julia compiles as a call of the runtime. With a method for
# `Nothing` (and `Missing`) the call is split by the type, and each part has a type that is known: the error where it is
# `nothing`, the field where it is a `Node`.
for T in (Nothing, Missing)
    @eval @override Base.getproperty(x::$T, f::Symbol) = throw(Base.FieldError($T, f))
    @eval @override Base.setproperty!(x::$T, f::Symbol, v) = throw(Base.FieldError($T, f))
end

# `unsafe_wrap(Array, pointer, dims)`: an `Array` over data that the program does not own (what a C library gave), made
# of a `Memory` of that data (`jl_ptr_to_genericmemory`, in the runtime), as Julia's own is made of one in
# `jl_ptr_to_array`, which is not in the binary. The data is never freed with the array (`own = true` is not supported:
# the library that allocated it has the function that frees it).
@override function Base.unsafe_wrap(::Union{Type{Array}, Type{Array{T}}, Type{Array{T, N}}}, p::Ptr{T}, dims::NTuple{N, Int}; own::Bool = false) where {T, N}
    own && error("unsafe_wrap with `own = true` is not supported in compiled programs: free the data with the function of the library that allocated it")
    mem = Base.unsafe_wrap(Memory{T}, p, prod(dims))
    return Base.wrap(Array, mem, dims)
end

@override function Base.unsafe_wrap(::Union{Type{Array}, Type{Array{T}}, Type{Array{T, 1}}}, p::Ptr{T}, d::Integer; own::Bool = false) where {T}
    own && error("unsafe_wrap with `own = true` is not supported in compiled programs: free the data with the function of the library that allocated it")
    mem = Base.unsafe_wrap(Memory{T}, p, d)
    return Base.wrap(Array, mem, (Int(d),))
end

## `f ∘ g`
#
# Base calls a `ComposedFunction` through `call_composed(unwrap_composed(c), x...)`, which makes a tuple of the
# functions of a chain and reads them by an index that the compiler does not know (`getfield(fs, i)`, a runtime call).
# The call of the outer function on the result of the inner one is the same, and is what each `ComposedFunction` of a
# chain is.
@override (c::ComposedFunction)(x...; kw...) = c.outer(c.inner(x...; kw...))
# (a method for one argument and one for two, as for `sprint` (`overrides/printing.jl`): the argument of `!isempty` on the elements of a `Vector` of an abstract type is a value of the type `Any`, which as
# `x...` is a `Tuple{Any}`, whose layout is not known: the argument is taken out of it by a call of the runtime, which a call over the registered types does not make of it)
@override (c::ComposedFunction)(x; kw...) = c.outer(c.inner(x; kw...))
@override (c::ComposedFunction)(x, y; kw...) = c.outer(c.inner(x, y; kw...))

## `Dict` of pairs of different types
#
# `Dict(:a => 1, :b => "x")`: a `Dict` made of pairs of different types.
#
# Base makes it by going through the pairs as a tuple (`grow_to!`), starting with a `Dict` of the types of the first,
# and, when a pair does not fit, making a `Dict` of the types that are the `promote_typejoin` of those that it has and
# those of the pair, and moving what it has to it. That is a computation with types that Julia does when the program
# runs (`typejoin` of types that are not known when compiling, when the types of the values are a `Union`), which is not
# there. The types of the pairs are known when compiling, so here the same steps are followed with them, in a generated
# function, each one a statement with the types it has. What is made is the same as in Base: the same `Dict` type, and
# the same keys in the same table (the order of iteration depends on how large the table is, which depends on how it was
# made: `sizehint!` for pairs of one type, as `Dict{K,V}(ps)` does, and growing for the others, as `grow_to!` does).

@generated function static_dict_pairs(ps::P) where {P<:Tuple}
    n = isconcretetype(P) ? fieldcount(P) : -1
    n == 0 && return :(Dict{Any, Any}())
    types = n > 0 ? Any[fieldtype(P, i) for i in 1:n] : Any[]
    # (pairs whose types of key and value are not concrete have the types of what they hold only when the program runs:
    # Base's way)
    ok = 1 <= n <= 64 && all(T -> T isa DataType && T <: Pair && isconcretetype(T), types)
    ok || return :(Dict(ps))
    keytypes = Any[T.parameters[1] for T in types]
    valuetypes = Any[T.parameters[2] for T in types]
    statements = Expr[]
    if all(T -> T === types[1], types)
        # `Dict{K,V}(ps)`: one table of the size that is for `n` pairs
        K, V = keytypes[1], valuetypes[1]
        push!(statements, :(d1 = Dict{$K, $V}()), :(sizehint!(d1, $n)))
        for i in 1:n
            push!(statements, :(d1[ps[$i].first] = ps[$i].second))
        end
        return Expr(:block, statements..., :d1)
    end
    # `grow_to!`: a `Dict` of the types of the first pair, which is widened when a pair does not fit
    current = 1
    K, V = keytypes[1], valuetypes[1]
    push!(statements, :(d1 = Dict{$K, $V}()), :(d1[ps[1].first] = ps[1].second))
    for i in 2:n
        dest, next = Symbol(:d, current), Symbol(:d, current + 1)
        if keytypes[i] <: K && valuetypes[i] <: V
            push!(statements, :($dest[ps[$i].first] = ps[$i].second))
        else
            K, V = Base.promote_typejoin(K, keytypes[i]), Base.promote_typejoin(V, valuetypes[i])
            push!(statements, :($next = Dict{$K, $V}()), :(merge!($next, $dest)), :($next[ps[$i].first] = ps[$i].second))
            current += 1
        end
    end
    return Expr(:block, statements..., Symbol(:d, current))
end

@override Base.Dict(ps::Pair...) = static_dict_pairs(ps)

# `mapslices(f, A; dims = 1)` with the dimensions constants: Base's is compiled for any number, where which dimensions are sliced is not known when it is compiled, the
# index of a slice is a tuple of `Colon`s and numbers of unknown positions, and what it makes of that needs the runtime. This is it with the dimensions in the type
# (`Val`), so that they are constants of the code (see `Core.kwcall` of `mapslices` in `inference/dispatch.jl`). It is Base's, as of Julia 1.14.
function mapslices_val(::Val{D}, f, A::AbstractArray) where {D}
    dims = D
    isempty(dims) && return map(f, A)
    for d in dims
        d isa Integer || throw(ArgumentError("mapslices: dimension must be an integer, got $d"))
        d >= 1 || throw(ArgumentError("mapslices: dimension must be ≥ 1, got $d"))
        d > ndims(A) && throw(ArgumentError("mapslices does not accept dimensions > ndims(A) = $(ndims(A)), got $d"))
    end
    dim_mask = ntuple(d -> d in dims, ndims(A))
    idx1 = ntuple(d -> d in dims ? (:) : firstindex(A, d), ndims(A))
    Aslice = A[idx1...]
    r1 = f(Aslice)
    res1 = if r1 isa AbstractArray && ndims(r1) > 0
        n = sum(dim_mask)
        if ndims(r1) > n && any(ntuple(d -> size(r1, d + n) > 1, ndims(r1) - n))
            s = size(r1)[1:n]
            throw(DimensionMismatch("mapslices cannot assign slice f(x) of size $(size(r1)) into output of size $s"))
        end
        r1
    else
        _res1 = similar(Aslice, typeof(r1), Base.reduced_indices(Aslice, 1:ndims(Aslice)))
        _res1[begin] = r1
        _res1
    end
    din = Ref(0)
    Rsize = ntuple(ndims(A)) do d
        if d in dims
            axes(res1, din[] += 1)
        else
            axes(A, d)
        end
    end
    R = similar(res1, Rsize)
    itershape = ntuple(d -> d in dims ? Base.OneTo(1) : axes(A, d), ndims(A))
    indices = Iterators.drop(CartesianIndices(itershape), 1)
    ridx = ntuple(d -> d in dims ? Base.Slice(axes(R, d)) : firstindex(A, d), ndims(A))
    Base.concatenate_setindex!(R, res1, ridx...)
    safe_for_reuse = isa(Aslice, StridedArray) &&
                     (isa(r1, Number) || (isa(r1, AbstractArray) && eltype(r1) <: Number))
    inner_mapslices_val!(Val(D), R, indices, f, A, Aslice, safe_for_reuse)
    return R
end

# (Base's `_inner_mapslices!`, which has the mask of the dimensions as an argument: a tuple of `Bool`s that is not known when it is compiled, and what the indices that it makes of it
# are of types that are not either. Here it is made from the dimensions in the type)
function inner_mapslices_val!(::Val{D}, R, indices, f, A, Aslice, safe_for_reuse) where {D}
    dims = D
    dim_mask = ntuple(d -> d in dims, ndims(A))
    must_extend = any(dim_mask .& (size(R) .> 1))
    if safe_for_reuse
        for I in indices
            idx = ifelse.(dim_mask, Base.Slice.(axes(A)), Tuple(I))
            Base._unsafe_getindex!(Aslice, A, idx...)
            r = f(Aslice)
            if r isa AbstractArray || must_extend
                ridx = ifelse.(dim_mask, Base.Slice.(axes(R)), Tuple(I))
                Base.concatenate_setindex!(R, r, ridx...)
            else
                ridx = ifelse.(dim_mask, first.(axes(R)), Tuple(I))
                R[ridx...] = r
            end
        end
    else
        for I in indices
            idx = ifelse.(dim_mask, Base.Slice.(axes(A)), Tuple(I))
            ridx = ifelse.(dim_mask, Base.Slice.(axes(R)), Tuple(I))
            Base.concatenate_setindex!(R, f(A[idx...]), ridx...)
        end
    end
end

# `t[i:j]` of a tuple (Base's method has `@nospecialize` on the tuple, which makes the function that `ntuple` is given return an `Any`, and a length that is not known a call of `collect` of those, whose
# first element has a type that is all of those that the program has: about 30 calls over the types of it for each slice, 0.5 s). The same method, for the type of the tuple that it is given.
@override function Base.getindex(t::Tuple, r::AbstractUnitRange)
    @inline
    Base.require_one_based_indexing(r)
    if length(r) <= 10
        return ntuple(i -> t[i + first(r) - 1], length(r))
    elseif first(r) == 1
        last(r) == length(t)   && return t
        last(r) == length(t) - 1 && return Base.front(t)
        last(r) == length(t) - 2 && return Base.front(Base.front(t))
    elseif last(r) == length(t)
        first(r) == 2 && return Base.tail(t)
        first(r) == 3 && return Base.tail(Base.tail(t))
    end
    return (eltype(t)[t[ri] for ri in r]...,)
end

# Reading a `ScopedValue` (what `@info` and the logging of a program do) is `get(Fix1(getdefault, val), scope.values, val)`: a `Fix` that is called with no argument, which puts its own between the
# arguments that it is given by taking the tuple of them apart (`Base._split_tuple`), and that is a good deal of code for what is a lookup that has a default (0.4 s, for a program that reads one, even
# when the slices of the tuple are as above). The value that is looked up, or the default when there is none, is what it is.
@override function Base.ScopedValues.get(val::Base.ScopedValues.AbstractScopedValue{T}) where {T}
    scope = Core.current_scope()::Union{Base.ScopedValues.Scope, Nothing}
    if scope === nothing
        Base.ScopedValues.hasdefault(val) || return nothing
        return Some{T}(Base.ScopedValues.getdefault(val))
    end
    scope = scope::Base.ScopedValues.Scope
    v = Base.KeyValue.get(scope.values, val)
    if Base.ScopedValues.hasdefault(val)
        return Some{T}(v === nothing ? Base.ScopedValues.getdefault(val) : something(v)::T)
    end
    v === nothing && return nothing
    return Some{T}(something(v)::T)
end
