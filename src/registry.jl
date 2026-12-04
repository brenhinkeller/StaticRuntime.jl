# What is registered: the one place that the packages that are compiled say things to the compiler in, with
# `add_dispatch_candidates!`, `@assume`, `@assume_field` and `register_regex!`.
#
# The registrations of a process are one value, `REGISTRY`, and they only grow: a type that is registered stays, and a
# statement of a type that is made again replaces the one before it. The `version` of the registry is a hash of what is
# in it (not a count of the changes): two states of the registry have the same version if what they have is the same, in
# whatever order it was registered, and in whatever process, which is what the key of what a compilation infers needs of
# it (see `inference_key`: what was inferred for a version is found by every session that has it, and a session that has
# another content has another version).
#
# A compilation does not read the registry as it goes (that is the way that what is registered between two compilations
# can change what the second one is, without the key of what it infers saying so): it takes a `Registered`, a copy of
# what is in the registry when it starts (see `Compilation`), and everything that it asks is asked of that. The
# functions that Julia generates the code of `show_element` and `deepcopy` with read the registry itself: they are made
# when the code that has them is inferred, and what they are made of is the state that the registry has then. They are
# made again when what they are made for is inferred again, which is whenever the version of the registry is another (it
# is in the key of what is inferred): what is registered after a program that has them was compiled is what the next one
# has (`test/core/state.jl` compiles one, registers a type, and compiles another).

const SlotKey = Tuple{Symbol,Any,Any} # (the memory of a type of elements, or a field of a struct: see slots.jl)

mutable struct Registry
    show::Vector{Type}                  # the types that `show` of an `Any` (and a call over the registered types) is made over, besides the usual ones
    family::Vector{Type}                # the types that a call is made over only for an argument of a type that they are instances of
    deepcopy::Vector{Any}               # the signatures of the methods of `deepcopy_internal` that are not Base's
    returns::Vector{Tuple{Any,Any}}     # `@assume`: (the signature that a call fits, the type that it gives)
    fields::Dict{SlotKey,Any}           # `@assume_field`: the slot => the type of what is read from it
    embedded::Set{SlotKey}              # `@assume_field_embedded`: the slots that hold only what the objects that are embedded hold
    replacements::Dict{Symbol,Dict{Any,Any}} # the functions that a target does not have, and what a program for it calls in their place (`replace_on_target!`): by where, a system (`:wasm`), `:cross` (any other target than the host's) or `:replace` (`libraries = :replace`)
    replacement_hash::UInt              # the sum of the hashes of the replacements, kept as they are added and taken away (the registry has hundreds, registered one at a time: its version is not made of all of them each time)
    regexes::Dict{Tuple{String,UInt32},Any} # `register_regex!`: (pattern, options) => the program of it (`RegexProgram`, in overrides/regex_replace.jl)
    noted::Dict{Any,Vector{Type}}       # the types that the program is said to have, by kind: `add_callback!` (the kind is the type of the value that is called with, the types those of the functions, see closures.jl) and `add_noted_types!` (a kind that is a `Symbol`, see noted.jl)
    version::Int                        # a hash of all of the above: see `registry_version`
end
Registry() = Registry(Type[], Type[], Any[], Tuple{Any,Any}[], Dict{SlotKey,Any}(), Set{SlotKey}(), Dict{Symbol,Dict{Any,Any}}(), UInt(0), Dict{Tuple{String,UInt32},Any}(), Dict{Any,Vector{Type}}(), 0)

const REGISTRY = Registry()

# The hash of what the registry has: the sum of the hashes of its parts, so that the order that they were registered in
# does not matter. (`type_hash`, in compilation.jl, is the same in every process.)
function registry_version(r::Registry)
    h = UInt(0)
    for T in r.show; h += hash(type_hash(T), UInt(1)); end
    for T in r.family; h += hash(type_hash(T), UInt(2)); end
    for sig in r.deepcopy; h += hash(type_hash(sig), UInt(3)); end
    for (sig, R) in r.returns; h += hash(type_hash(R), hash(type_hash(sig), UInt(4))); end
    for ((kind, S, name), T) in r.fields; h += hash(type_hash(T), hash(type_hash(S), hash(name, hash(kind, UInt(5))))); end
    for (kind, S, name) in r.embedded; h += hash(type_hash(S), hash(name, hash(kind, UInt(6)))); end
    for (kind, types) in r.noted, T in types; h += hash(type_hash(T), hash(kind_hash(kind), UInt(7))); end
    for (pattern, options) in keys(r.regexes); h += hash(pattern, hash(options, UInt(9))); end # (the program of a pattern is made of it)
    h += r.replacement_hash
    return hash(length(r.show) + length(r.family) + length(r.deepcopy) + length(r.returns) + length(r.fields) + length(r.embedded) + sum(length, values(r.noted); init = 0) + sum(length, values(r.replacements); init = 0) + length(r.regexes), h) % Int
end

# (adds `x` to the list, if it is not there: and says whether it was added)
function register_new!(r::Registry, list::Vector, x)
    any(y -> y === x || y == x, list) && return false
    push!(list, x)
    r.version = registry_version(r)
    return true
end

register_types!(types) = (for T in types; register_new!(REGISTRY, REGISTRY.show, T); end; nothing)
register_family!(types) = (for T in types; register_new!(REGISTRY, REGISTRY.family, T); end; nothing)
register_deepcopy!(sig) = register_new!(REGISTRY, REGISTRY.deepcopy, sig)

# Functions that a target does not have are replaced, in the programs for it, by others that are written in Julia: `replace_on_target!(where, f, g)` makes each call `f(args...)` in a program for
# `where` (a system, `:wasm`; or `:cross`, any target that is not the host's; or `:replace`, a program that is made with `libraries = :replace`) the call `g(args...)`, which has a method for each form of call of `f`.
# A package that gives them (`ext/StaticRuntimeLinearAlgebraExt.jl`: the functions of BLAS and LAPACK, and for a target that has no library to call, the error that says so) registers them when it is loaded.
function replace_on_target!(where::Symbol, f, g)
    table = get!(Dict{Any,Any}, REGISTRY.replacements, where)
    old = get(table, f, nothing)
    old === g && return nothing
    old === nothing || (REGISTRY.replacement_hash -= replacement_hash(where, f, old))
    table[f] = g
    REGISTRY.replacement_hash += replacement_hash(where, f, g)
    REGISTRY.version = registry_version(REGISTRY)
    return nothing
end

# (by the names of the functions: the same in every process)
replacement_hash(where::Symbol, f, g) = hash(string(f), hash(string(g), hash(where, UInt(8))))

# (for the tests: what a target was given for `f` is taken away again)
function remove_replacement!(where::Symbol, f)
    table = get(REGISTRY.replacements, where, nothing)
    (table === nothing || !haskey(table, f)) && return nothing
    REGISTRY.replacement_hash -= replacement_hash(where, f, table[f])
    delete!(table, f)
    REGISTRY.version = registry_version(REGISTRY)
    return nothing
end

# A statement of the type that a call gives replaces the one for the same signature
function register_return!(sig, T)
    for (i, (s, R)) in enumerate(REGISTRY.returns)
        s == sig || continue
        R == T && return false
        REGISTRY.returns[i] = (sig, T)
        REGISTRY.version = registry_version(REGISTRY)
        return true
    end
    push!(REGISTRY.returns, (sig, T))
    REGISTRY.version = registry_version(REGISTRY)
    return true
end

function register_field!(key::SlotKey, T)
    get(REGISTRY.fields, key, nothing) == T && return false
    REGISTRY.fields[key] = T
    REGISTRY.version = registry_version(REGISTRY)
    return true
end

# (what is the same in every process for a kind, which is a `Symbol` or a type: the `hash` of a symbol is not)
kind_hash(kind::Symbol) = hash(String(kind))
kind_hash(@nospecialize(kind)) = type_hash(kind)

# (a type that is said to be one that the program has, of a kind: a type that a `call_over_noted` of the kind is made over
# (see noted.jl), or a callback of the type `F` that is called with a value of the type `V`, that was made before the
# program: `note_callback(V, f)` is what the code of the program says for those that it makes)
function register_noted!(@nospecialize(kind), T::Type)
    list = get!(Vector{Type}, REGISTRY.noted, kind)
    any(y -> y === T || y == T, list) && return false
    push!(list, T)
    REGISTRY.version = registry_version(REGISTRY)
    return true
end
register_callback!(V::Type, F::Type) = register_noted!(V, F)

function register_regex_program!(key::Tuple{String,UInt32}, program)
    REGISTRY.regexes[key] = program
    REGISTRY.version = registry_version(REGISTRY)
    return nothing
end

function register_embedded!(key::SlotKey)
    key in REGISTRY.embedded && return false
    push!(REGISTRY.embedded, key)
    REGISTRY.version = registry_version(REGISTRY)
    return true
end

"""
    Registered

What was registered when a compilation started (a copy of the `REGISTRY`: see there), with the lists that the
compilation asks for already made: the types that a call over `Any` is made over, and the types that `show` is.
"""
struct Registered
    version::Int
    dispatch::Vector{Type}              # the types that a call of an `Any` is made over (not `Vector{Any}`, unless it was registered)
    show::Vector{Type}                  # those of `show`, and `Vector{Any}`
    family::Vector{Type}
    returns::Vector{Tuple{Any,Any}}
    fields::Dict{SlotKey,Any}
    embedded::Set{SlotKey}
    replacements::Dict{Symbol,Dict{Any,Any}}
    noted::Dict{Any,Vector{Type}}
    regexes::Dict{Tuple{String,UInt32},Any}
end

function Registered(r::Registry = REGISTRY)
    Registered(r.version,
        unique!(copy(r.show)),
        unique!(copy(r.show)),
        copy(r.family), copy(r.returns), copy(r.fields), copy(r.embedded),
        Dict{Symbol,Dict{Any,Any}}(k => copy(v) for (k, v) in r.replacements),
        Dict{Any,Vector{Type}}(k => copy(v) for (k, v) in r.noted),
        copy(r.regexes)
    )
end

## What package extensions add methods to

# Functions that package extensions add methods to: the interface of the Makie extension, declared here so that programs
# and other extensions can call them.

"""
    StaticRuntime.prepare!(x)

Make `x`, an object that is made before the program is compiled and is a constant of it (a `Makie.Scene`, a
`ComputeGraph`), ready for the program: what its package keeps where the types are lost is made again with the types
that it has now. The methods are in the extensions of the packages. Call it after the object is made and before
compiling, and once: the object is changed.
"""
function prepare! end

"""
    StaticRuntime.typed_node(graph, key; inputs = nothing)

A node of `graph` (a `ComputePipeline.ComputeGraph`, which `prepare!` was called on, and the graphs that it is connected
with) that the program reads as `node[]`, with the types of what it depends on: what the package reads to resolve it
(the edges and inputs that it comes from, and the references of their values) is of types that are not known where it is
read, those of all the nodes of all the graphs. Call it before compiling, and keep it as a constant (`const POSITIONS =
StaticRuntime.typed_node(plot.attributes, :positions)`). With `inputs`, the inputs that the program changes
(`typed_input`s), only what depends on them is resolved when the node is read, and only that is compiled; a change of
another input that the node depends on stops the program with an error that names it. The method is in the extension for
Makie.
"""
function typed_node end

"""
    StaticRuntime.typed_input(graph, key)

An input of `graph` (see `typed_node`) that the program sets as `input[] = value`, which is what
`ComputePipeline.update!(graph; key = value)` does, with what the change reaches (the graphs that depend on the input,
and the listeners of their changes) found before compiling. The value is of the type that the input has then. The method
is in the extension for Makie.
"""
function typed_input end

"""
    drawing = StaticRuntime.typed_drawing(scene; inputs = (), screen_config...)

A drawing of `scene` (a `Makie.Scene`, or a `Makie.Figure`, which is made ready as saving it does: the limits of its
axes are those of what they show) with CairoMakie, that the program makes as `drawing(path)` (an image of the size of
the scene, written to `path` as a PNG) or `drawing(screen)` (on a `CairoMakie.Screen` of the scene). The scene is drawn
once when this is called, which adds to the graphs of its plots what drawing them needs, and they are then prepared
(`prepare!`, which this calls: call it before this, or not at all); each plot is drawn with the types that it has. Call
it before compiling, after the plots are made, and keep it as a constant. `inputs` are the inputs of the plots that the
program changes (`typed_input`s, made before this): what is drawn is what the plots are when it is called, with those
changes (see `typed_node`). Plots that are added afterwards are not drawn. The method is in the extension for
CairoMakie.
"""
function typed_drawing end

"""
    add_deserialize_types!(types...)

Add types to those that `Serialization.deserialize` of a program can give, besides the types that the program serializes
(it finds those itself): for a stream that another program wrote, or a file. Call it before compiling. The method is in the
extension for Serialization.
"""
function add_deserialize_types! end
