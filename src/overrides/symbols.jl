# Symbols that are made when the program runs: `Symbol("abc")` of a `String` that is not known when compiling,
# `Symbol("x", 1)`, `Symbol(uppercase(string(s)))`, ...
#
# Julia keeps all symbols in a table (in libjulia), so that there is one object for each name and `===` of symbols is a
# comparison of addresses. A program has no such table. The symbols that it has when it is compiled are copied into it,
# as any constant, so here:
#
# * the symbols that are in the binary are found in a list of them that is made when linking (`define_symbol_table!` in
#   `runtime/constants.jl`), sorted by name, which is searched first (a symbol that is in the binary is that object, so
#   that `Symbol("abc") === :abc`);
# * a name that is not there is made into a symbol that is kept in a binary tree (as the table of Julia is, by the
#   `left` and `right` of the node, which the embedded symbols have as well), by its hash and then its name. Symbols are
#   never freed (they are not made by the collector's heap, and nothing in them refers to it). Memory: 40 bytes and the
#   name, for each different name.
#
# A symbol is `{ left, right, hash, name, NUL }` (the object is at `left`; a header of 16 bytes with the type tag is
# before it). The hash is what `objectid` and so `hash` of a symbol is, so a `Dict` of symbols that was made when
# compiling and one that is made by the program agree.

## The name of a `Symbol`, as a string
#
# `Symbol`s whose value is not known when compiling (the name of a function in a message, taken from a field). Base asks
# libjulia for the bytes of a `Symbol` (`jl_symbol_name`) and for how long they are (`sizeof`, a builtin that is a call
# into the runtime when it can't be folded). The name is stored right after the three pointers of the node of the symbol
# table (`jl_sym_t`), and ends with a NUL.
symbol_pointer(s::Symbol) = Ptr{UInt8}(Base.pointer_from_objref(s)) + 3 * sizeof(Ptr{Cvoid})

symbol_length(s::Symbol) = Int(@symbolcall strlen(symbol_pointer(s)::Ptr{UInt8})::Int64)

@override Base.unsafe_convert(::Type{Ptr{UInt8}}, s::Symbol) = symbol_pointer(s)

@override Base.unsafe_convert(::Type{Ptr{Int8}}, s::Symbol) = Ptr{Int8}(symbol_pointer(s))

@override Base._str_sizehint(s::Symbol) = symbol_length(s)

@override function Base.__unsafe_string!(out, s::Symbol, offs::Integer)
    n = symbol_length(s)
    GC.@preserve s out unsafe_copyto!(pointer(out, offs), symbol_pointer(s), n)
    return n
end

@override Base.print(io::IO, s::Symbol) = (unsafe_write(io, symbol_pointer(s), UInt(symbol_length(s))); nothing)

@override Base.write(io::IO, s::Symbol) = Int(unsafe_write(io, symbol_pointer(s), UInt(symbol_length(s))))

# the list of the symbols of the binary, as { count, address of each symbol (sorted by name)... }, or null (the linker
# makes it if the program calls `static_symbol`; a weak reference, so that this still links without)
@inline embedded_symbols() = Base.llvmcall(("""
    @_static_symbols = extern_weak global i64
    define i64 @symbols() alwaysinline {
      ret i64 ptrtoint (ptr @_static_symbols to i64)
    }""", "symbols"), UInt, Tuple{})

# the text that `show` writes for the symbols of the binary that it is not `:name` for, as { count, (symbol, text as a C
# string)... } sorted by name (made by the linker if `show` of a symbol is in the program)
@inline embedded_symbol_texts() = Base.llvmcall(("""
    @_static_symbol_texts = extern_weak global i64
    define i64 @texts() alwaysinline {
      ret i64 ptrtoint (ptr @_static_symbol_texts to i64)
    }""", "texts"), UInt, Tuple{})

# the same for `Base.show_sym` (see `define_symbol_names!`)
@inline embedded_symbol_names() = Base.llvmcall(("""
    @_static_symbol_names = extern_weak global i64
    define i64 @names() alwaysinline {
      ret i64 ptrtoint (ptr @_static_symbol_names to i64)
    }""", "names"), UInt, Tuple{})

# the type tag of a symbol, as the code that is compiled has it
@generated static_symbol_tag() = :($(UInt(Runtime.object_tag(:a))))

const SYMBOL_NAME = 24 # the offset of the name in a symbol (after left, right and hash)

# how the name of the symbol at `sym` compares to the `n` bytes at `q`: -1, 0 or 1 (by the bytes, and the shorter first)
function compare_symbol_name(sym::UInt, q::Ptr{UInt8}, n::Int)
    name = Ptr{UInt8}(sym + SYMBOL_NAME)
    i = 0
    while i < n
        a = unsafe_load(name, i + 1)
        a == 0x00 && return -1 # (the name of the symbol is the shorter)
        b = unsafe_load(q, i + 1)
        a != b && return a < b ? -1 : 1
        i += 1
    end
    return unsafe_load(name, n + 1) == 0x00 ? 0 : 1
end

# the symbol of the binary with this name, or 0
function find_embedded_symbol(q::Ptr{UInt8}, n::Int)
    table = embedded_symbols()
    table == 0 && return UInt(0)
    lo = 1
    hi = Int(unsafe_load(Ptr{UInt}(table)))
    while lo <= hi
        mid = (lo + hi) >> 1
        sym = unsafe_load(Ptr{UInt}(table), mid + 1)
        c = compare_symbol_name(sym, q, n)
        c == 0 && return sym
        if c < 0
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return UInt(0)
end

# the hash of a name that is made here (the symbols of the binary have what Julia made: the hashes only have to agree
# among those made here)
symbol_hash(q::Ptr{UInt8}, n::Int) = murmur(i -> unsafe_load(Ptr{UInt64}(q + i)), i -> unsafe_load(q + i), n, 0xdeadbeef)

# the root of the tree of the symbols made by the program (the address of the first symbol, or 0)
mutable struct SymbolTree
    root::UInt # (first: `dynamic_symbol` follows links from the address of the object)
    const lock::Memory{UInt} # (a word: with threads two that make a symbol of the same name would make two, which are not `===`)
end
SymbolTree() = SymbolTree(0, lock_words())
symbol_tree() = per_program(SymbolTree)

# a new symbol, outside of the heap that is collected (symbols are not freed), as { header (the type tag), left, right,
# hash, name, NUL }
function new_symbol(q::Ptr{UInt8}, n::Int, h::UInt64)
    mem = Ptr{UInt8}(calloc(1, 16 + SYMBOL_NAME + n + 1)) # (zero: no links, and the NUL)
    mem == C_NULL && throw(OutOfMemoryError())
    obj = UInt(mem) + 16
    unsafe_store!(Ptr{UInt}(obj - 8), static_symbol_tag())
    unsafe_store!(Ptr{UInt}(obj), h, 3)
    unsafe_copyto!(Ptr{UInt8}(obj + SYMBOL_NAME), q, n)
    return obj
end

# the symbol of the tree with this name, made if there is none
dynamic_symbol(q::Ptr{UInt8}, n::Int) = with_lock_word(() -> dynamic_symbol_unlocked(q, n), symbol_tree().lock)

function dynamic_symbol_unlocked(q::Ptr{UInt8}, n::Int)
    h = symbol_hash(q, n)
    slot = UInt(pointer_from_objref(symbol_tree())) # (where the link to the next is: the root, and then `left` or `right` of a node)
    while true
        node = unsafe_load(Ptr{UInt}(slot))
        if node == 0
            sym = new_symbol(q, n, h)
            unsafe_store!(Ptr{UInt}(slot), sym)
            return sym
        end
        nh = unsafe_load(Ptr{UInt}(node), 3)
        c = h < nh ? -1 : h > nh ? 1 : -compare_symbol_name(node, q, n)
        c == 0 && return node
        slot = c < 0 ? node : node + 8
    end
end

"""
The symbol of `n` bytes at `q` (what `jl_symbol_n` does): the one of the binary if it has the name, or one that is made.
"""
function static_symbol(q::Ptr{UInt8}, n::Int)::Symbol
    n >= 0 || throw(ArgumentError("a Symbol of a negative length"))
    for i in 1:n
        # (the name of a symbol is a C string: its length is where the NUL is)
        unsafe_load(q, i) == 0x00 && throw(ArgumentError("a Symbol whose name has a NUL in it is not supported in standalone binaries"))
    end
    sym = find_embedded_symbol(q, n)
    sym == 0 && (sym = dynamic_symbol(q, n))
    return Base.unsafe_pointer_to_objref(Ptr{Cvoid}(sym))::Symbol
end

# (`Symbol` of a constant is a constant, as it is in Julia: that is what `foldable` says; the compiler evaluates the
# method of Base for it, which this is a consistent replacement of, and not this one: so `@consistent_override`)
Base.@assume_effects :foldable @consistent_override function Core.Symbol(s::String)
    GC.@preserve s return static_symbol(Ptr{UInt8}(pointer(s)), sizeof(s))
end
@override function Core.Symbol(a::Vector{UInt8})
    GC.@preserve a return static_symbol(pointer(a), length(a))
end
@override function Base.Symbol(s::SubString{String})
    GC.@preserve s return static_symbol(Ptr{UInt8}(pointer(s)), sizeof(s))
end

# The C string that `show` writes for a symbol of the binary that is not `:name` (see `embedded_symbol_texts`), or 0;
# or of another table of the same kind (`embedded_symbol_names()`)
function symbol_text(s::Symbol, table::UInt = embedded_symbol_texts())
    table == 0 && return UInt(0)
    q = symbol_pointer(s)
    n = symbol_length(s)
    lo = 1
    hi = Int(unsafe_load(Ptr{UInt}(table)))
    while lo <= hi
        mid = (lo + hi) >> 1
        c = compare_symbol_name(unsafe_load(Ptr{UInt}(table), 2mid), q, n)
        c == 0 && return unsafe_load(Ptr{UInt}(table), 2mid + 1)
        if c < 0
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return UInt(0)
end

# whether the name of a symbol is a plain ASCII identifier (`Runtime.plain_symbol_name` is the same test, for the
# linker)
function symbol_is_plain(s::Symbol)
    p = symbol_pointer(s)
    n = symbol_length(s)
    n == 0 && return false
    for i in 1:n
        c = unsafe_load(p, i)
        isalpha = (UInt8('a') <= c <= UInt8('z')) || (UInt8('A') <= c <= UInt8('Z')) || c == UInt8('_')
        isother = (UInt8('0') <= c <= UInt8('9')) || c == UInt8('!')
        (isalpha || (i > 1 && isother)) || return false
    end
    return true
end

# A name that is certainly not an identifier or an operator, which `show` writes as `Symbol("...")`: it is empty, or has
# a space or a control character or a quote in it, or starts with a digit. (Of other names, whether they are operators
# is decided by the tables of the parser.)
function symbol_is_certainly_quoted(s::Symbol)
    p = symbol_pointer(s)
    n = symbol_length(s)
    n == 0 && return true
    c = unsafe_load(p, 1)
    (UInt8('0') <= c <= UInt8('9')) && return true
    for i in 1:n
        c = unsafe_load(p, i)
        (c <= 0x20 || c == 0x7f || c == UInt8('"')) && return true
    end
    return false
end

## `NamedTuple`s with a name that is not known when compiling
#
# `nt[name]`, `nt.name` and `get(nt, name, default)` with a `Symbol` that the program has when it runs (`FSCALES[scale]`
# of UnicodePlots: a table of the functions that a scale is made of, and a scale that a keyword says) is `getfield(nt,
# name)`, which for fields of different types has a type that depends on `name`, and is a call of the runtime that looks
# the field up and boxes it. One comparison of the name with each of the names gives each field its own type, and the
# result is the union of them, which is split when it is used (as the value of a `Union` is); for a name that is a
# constant the comparisons are folded, and for fields of one type they are selects. (Symbols are compared by address:
# one that was made by the program is the one that the binary has, see `static_symbol`.) The same is done for the
# `getfield` of a tuple with an index that is not known: `tuple_getindex`.
function field_chain(T::DataType, fallback)
    chain = fallback
    for k in fieldcount(T):-1:1
        chain = :(name === $(QuoteNode(fieldname(T, k))) ? getfield(x, $k) : $chain)
    end
    return chain
end

# `getfield(x, name)` of any struct (or `NamedTuple`) with a name that is not known when compiling is that chain over
# the fields of its type. Julia compiles it as `jl_f_getfield`; the compiler replaces that call with a call of this (see
# `dynamic_field_plan`), which is also what `nt[name]` and `nt.name` are.
@generated struct_field(x, name::Symbol) = field_chain(x, :(throw(FieldError($x, name))))

# `isdefined(x, name)` with a name that is not known when compiling (`get(f, nt, name)` and `haskey(nt, name)` of a
# `NamedTuple` are that) is a call of the runtime too: the same comparisons, each with the `isdefined` of its field
# (which is folded for a field that is always defined), and `false` for a name that is not a field. (See
# `abstract_call_known` for `isdefined` in tuples.jl.)
function isdefined_chain(T::DataType)
    chain = false
    for k in fieldcount(T):-1:1
        chain = :(name === $(QuoteNode(fieldname(T, k))) ? isdefined(x, $k) : $chain)
    end
    return chain
end
@generated struct_isdefined(x, name::Symbol) = isdefined_chain(x)

# A vector literal with a splat of something that is not a tuple (`[a, v...]`, `T[a, v..., b]`) is
# `Core._apply_iterate(iterate, Base.vect, (a,), v)`, or of `getindex` with the type first, a call of the runtime: the
# number of arguments is known when the program runs. It is made here with the parts of the splat (`parts`: the tuples,
# whose elements are pushed, and the collections, which are appended), with the conversion of each element to the
# element type that both do. For `T[...]` that is `T` (`skip`: the type is the first element of the first part). For
# `[...]`, `T === :promote`, it is what `vect` promotes the types of the elements that there are to (`Any` for none): it
# depends on which of the collections are empty, so there is one for each combination of them (`splat_types`), and the
# vector is made with the one that the program has. (The call is replaced with this in inference: see
# `abstract_call_known` for `Core._apply_iterate` in tuples.jl.)
const SPLAT_MAX_COLLECTIONS = 4

# (the element type of `[...]` for each combination of the collections that are empty: the `m`th has the collections
# whose bit is set in `m - 1`, in order. `nothing` if an element type is not concrete, for which the type of the vector
# depends on the values)
function splat_types(types, spread)
    collections = findall(spread)
    length(collections) <= SPLAT_MAX_COLLECTIONS || return nothing
    all(isconcretetype, types) || return nothing
    result = Any[]
    for m in 0:(2^length(collections) - 1)
        present = Any[types[i] for i in eachindex(types) if !spread[i] || (m >> (findfirst(==(i), collections) - 1)) & 1 == 1]
        push!(result, isempty(present) ? Any : Base.promote_type(present...))
    end
    return result
end

# (the elements and collections of the parts of a splat: their expressions, whether each is a collection, and the type
# of each element; a tuple of an unknown length is a collection)
function splat_items(parts, skip::Bool)
    items, spread, types = Any[], Bool[], Any[]
    for (k, P) in enumerate(parts)
        if P isa DataType && P <: Tuple && !any(Base.isvarargtype, P.parameters)
            for j in (k == 1 && skip ? 2 : 1):fieldcount(P)
                push!(items, :(getfield(getfield(parts, $k), $j))); push!(spread, false); push!(types, fieldtype(P, j))
            end
        else
            push!(items, :(getfield(parts, $k))); push!(spread, true); push!(types, eltype(P))
        end
    end
    return items, spread, types
end

function splat_fill(T, items, spread)
    body = Any[:(v = Vector{$T}())]
    for i in eachindex(items)
        push!(body, spread[i] ? :(append!(v, $(items[i]))) : :(push!(v, $(items[i]))))
    end
    push!(body, :v)
    return Expr(:block, body...)
end

# (a method for each number of parts, up to `SPLAT_MAX_PARTS`, and not one with a varargs argument: Julia does not
# specialize those for arguments of different types, and calls them by the runtime's convention)
const SPLAT_MAX_PARTS = 8
function splat_vector_body(T, skip, parts)
    items, spread, types = splat_items(parts, skip)
    T isa Type && return splat_fill(T, items, spread)
    choices = splat_types(types, spread)
    choices === nothing && return :(error("a vector literal with a splat of elements whose types are not known"))
    allequal(choices) && return splat_fill(choices[1], items, spread)
    collections = findall(spread)
    m = foldl((acc, (j, i)) -> :($acc + ($(1 << (j - 1)) * !isempty($(items[i])))), enumerate(collections); init = 0)
    chain = splat_fill(choices[end], items, spread)
    for k in (length(choices) - 1):-1:1
        chain = :(m == $(k - 1) ? $(splat_fill(choices[k], items, spread)) : $chain)
    end
    return :(m = $m; $chain)
end
for n in 1:SPLAT_MAX_PARTS
    args = [Symbol(:p, k) for k in 1:n]
    @eval @generated function splat_vector(::Val{T}, ::Val{skip}, $(args...)) where {T, skip}
        # (`parts`, the tuple of the arguments, which the code that is made reads; the types of the arguments are what
        # it is made for)
        return Expr(:block, Expr(:(=), :parts, Expr(:tuple, $(QuoteNode.(args)...))), splat_vector_body(T, skip, ($(args...),)))
    end
end

# A splat of something that is not a tuple into a function that prints its arguments one after another, or that folds
# them from the left: a loop over the parts. Which functions fold is what Julia's methods say: Base's `+`, `*`, `&`,
# `|`, `xor`, `max`, `min` and `kron` of more than two arguments are one definition, `afoldl` of the two-argument
# function, so the loop does the same, to the same bits, for any types that have no method of their own for more
# arguments (`+` of arrays does, and `*` of strings, which is `string`).
const SPLAT_PRINTED = (print, println, string)

splat_prints(g, types) = any(f -> f === g, SPLAT_PRINTED) || (g === (*) && all(t -> t <: Union{AbstractString, AbstractChar}, types))

# whether every method that a call of `g` with three or more arguments of the types could be of is that definition
function folds_from_the_left(g, types)
    T = Union{types...}
    matches = Base._methods_by_ftype(Tuple{typeof(g), T, T, T, Vararg{T}}, -1, Base.get_world_counter())
    return matches !== nothing && !isempty(matches) &&
           all(m -> m.method.module === Base && m.method.sig === Tuple{typeof(g), Any, Any, Any, Vararg{Any}}, matches)
end

# `body(x)` for each element `x` of the parts, in order
function splat_each(body, parts)
    items, spread, _ = splat_items(parts, false)
    return Any[spread[i] ? :(for x in $(items[i]); $(body(:x)); end) : :(let x = $(items[i]); $(body(:x)); end) for i in eachindex(items)]
end

function splat_call_body(f, parts)
    if f <: Union{typeof(print), typeof(println)}
        # (the first argument is the stream, if it is one)
        first_part = parts[1]
        stream = first_part <: Tuple && fieldcount(first_part) >= 1 && fieldtype(first_part, 1) <: IO
        rest = splat_each(x -> stream ? :(print(io, $x)) : :(print($x)), parts)
        stream && (rest[1] = :(nothing)) # (the first item is the stream)
        newline = f === typeof(println) ? (stream ? :(print(io, '\n')) : :(print('\n'))) : :nothing
        return Expr(:block, stream ? :(io = getfield(getfield(parts, 1), 1)) : :nothing, rest..., newline, :nothing)
    elseif f === typeof(string) || splat_prints(f.instance, splat_items(parts, false)[3]) # (`*` of strings)
        return Expr(:block, :(io = IOBuffer()), splat_each(x -> :(print(io, $x)), parts)..., :(String(take!(io))))
    end
    # (the function of the first two elements, then of the result and each of the others; of one element alone, Julia's
    # is the method of one argument. The first element has its own variable, so that the type of the result is that of
    # `f` of two, which may not be the type of an element: `+` of `Bool`s)
    fold = splat_each(parts) do x
        quote
            if count == 0
                head = $x
            elseif count == 1
                result = f(head, $x)
            else
                result = f(result, $x)
            end
            count += 1
        end
    end
    return Expr(:block, :(local head, result), :(count = 0), fold...,
                :(count == 0 && error("a splat of no arguments into a function that needs some")),
                :(count == 1 ? f(head) : result))
end
for n in 1:SPLAT_MAX_PARTS
    args = [Symbol(:p, k) for k in 1:n]
    @eval @generated function splat_call(f, $(args...))
        return Expr(:block, Expr(:(=), :parts, Expr(:tuple, $(QuoteNode.(args)...))), splat_call_body(f, ($(args...),)))
    end
end

# A splat of a tuple that is one of a few (`f(t...)` where `t` is a `Union{Tuple{Nothing},Tuple{Int}}`, which is what a tuple with an
# element of a few types is when it is made in cases, see `split_tuple`) is a call of the runtime in Julia's code: its optimizer
# unrolls a splat of one tuple type. Here each case is a branch in which the tuple has its type. (`f(p1..., p2...)`, for the parts of
# which some are of a few cases: `abstract_call_known` for `Core._apply_iterate` in tuples.jl.)
const SPLAT_CASES_LIMIT = 16

function splat_cases_body(parts)
    n = length(parts)
    call = Expr(:call, :f, (Expr(:..., Symbol(:p, k)) for k in 1:n)...)
    function nest(k)
        k > n && return call
        cases = Base.uniontypes(parts[k])
        length(cases) == 1 && return nest(k + 1)
        chain = :(error("a splat of a tuple that is not one of the cases that were found"))
        for c in reverse(cases)
            chain = :($(Symbol(:p, k)) isa $c ? $(nest(k + 1)) : $chain)
        end
        return chain
    end
    return nest(1)
end
for n in 1:SPLAT_MAX_PARTS
    args = [Symbol(:p, k) for k in 1:n]
    @eval @generated function splat_cases(f, $(args...))
        return splat_cases_body(($(args...),))
    end
end

# `getfield(x, i)` with an `i::Int` that is not known when compiling (`getfield(nt, i)` in a loop over the fields of a
# `NamedTuple`, as `Makie`'s `node_pairs` does) is the same: a comparison with each index.
@generated function index_field(x, i::Int)
    chain = :(throw(BoundsError(x, i)))
    for k in fieldcount(x):-1:1
        chain = :(i === $k ? getfield(x, $k) : $chain)
    end
    return chain
end

# `values(nt)` is `Tuple(nt)`, a call that is made when the program runs for a `NamedTuple` whose field types are not
# all concrete (a value of the type `Any`, or a union, that was read from a `RefValue{Any}`: Makie's compute graph calls
# its functions with `values(inputs)...`). The fields are the elements of the tuple, one by one, with their types.
@override @inline Base.values(nt::NamedTuple{names}) where {names} = ntuple(i -> getfield(nt, i), Val(length(names)))

# `get(nt, name, default)` is the same chain that ends in the default.
@generated namedtuple_get(x::NamedTuple, name::Symbol, default) = field_chain(x, :default)
@override @inline Base.get(nt::NamedTuple, name::Symbol, default) = namedtuple_get(nt, name, default)
