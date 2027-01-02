# Calls on abstract types, resolved when compiling.
#
# A call whose argument has an abstract type (`area(x)` with `x::Shape`) is dispatched by the runtime
# (`ijl_apply_generic`), which a static binary does not have. Julia does resolve one kind of dynamic call itself: on an
# argument of a `Union` type it tests the type and calls the method for each member ("union splitting"). So such an
# argument is given the union of the types that it can have, and the call is inferred again with it:
#
# * an abstract type whose concrete subtypes can all be listed: those (`listed_union`);
# * `Any`, and abstract types with too many or unlisted subtypes: the registered types (`add_dispatch_candidates!`, and
#   those of `show`) and the types that the program makes (the universe, slots.jl). A value of another type is a
#   `MethodError` when the program runs, which compiling warns of.
#
# Only calls that dispatch (more than one method fits, or the one that does does not cover the argument types) are
# changed.

## The registered types:

"""
    add_dispatch_candidates!(types...)

Add concrete types to those that a call on a value of type `Any` (an element of a `Vector{Any}`, say), or of an abstract
type with too many subtypes to list (`Number`), dispatches over in compiled code. There are no types that are there to start
with: the types that the program itself makes, and the types stored in its containers of `Any`, are found without this. Use it for
a value that reaches such a call from where the compiler does not see (what a C function gives, `Base.inferencebarrier`, a global of
type `Any`): `add_dispatch_candidates!(Int, String)`. A value of a type that is not listed is an error when the program runs. 
It applies to every later compilation in the process: call it before compiling, not from a package for its own types.
"""
function add_dispatch_candidates!(types::Type...)
    for T in types
        isconcretetype(T) || throw(ArgumentError("$T is not a concrete type"))
    end
    register_types!(types)
    return nothing
end

"""
    record_types!(f, args...)

Run `f(args...)` now, and state what it gave, for the compilations that follow: the type of the value (as `@assume f(::A, ::B)::R`
does for the call that the arguments fit), and the types that the value holds in the places whose type is not concrete: the
elements of a `Vector{Any}`, a field of an abstract type, down through what they hold (as `@assume_field` does, and for the elements
of an array too). Calls on what the program reads from such a place are then made over the types that were seen there, and not over
all the types that fit, or only those that are registered (see [`add_dispatch_candidates!`](@ref)). Use it for a sample of what a
function that gives a value of type `Any` makes (`JSON.parse`); calling it again adds the types of the new sample to those of the
ones before. Returns the value that `f` gave.

What is seen is what the samples had: a value of another type in such a place stops the compiled program with a type error that says
what it was. Like the other statements, it applies to every later compilation in the process (see [`clear_assumptions!`](@ref)).

```julia
record_types!(JSON.parse, "[1.5, 2.5, 3]")
record_types!(JSON.parse, "{\\"a\\": [1, null]}")
```
"""
function record_types!(f, args...)
    value = f(args...)
    recorder = TypeRecorder(Base.IdSet{Any}(), Dict{SlotKey, Vector{Any}}(), 100_000)
    record_value!(recorder, value)
    signature = Tuple{Core.Typeof(f), map(Core.Typeof, args)...}
    merge_return!(signature, typeof(value))
    for (key, types) in recorder.slots
        merge_field!(key, Union{types...})
    end
    return value
end

# (the type that a call gives is the union of the types of the samples: the registry has one for each signature)
function merge_return!(@nospecialize(signature), @nospecialize(T))
    for (s, R) in REGISTRY.returns
        s == signature && return assume_return!(signature, Union{R, T})
    end
    return assume_return!(signature, T)
end
merge_field!(key::SlotKey, @nospecialize(T)) = register_field!(key, Union{get(REGISTRY.fields, key, Union{}), T})

# What is looked at by `record_types!`: the values that were seen (a value is looked at once, whatever points at it), the types that
# each place that is not of a concrete type had in it, and how many more values there are left to look at.
mutable struct TypeRecorder
    seen::Base.IdSet{Any}
    slots::Dict{SlotKey, Vector{Any}}
    budget::Int
end

function note_slot!(r::TypeRecorder, key::SlotKey, @nospecialize(x))
    types = get!(Vector{Any}, r.slots, key)
    T = typeof(x)
    T in types || push!(types, T)
    return
end

function record_value!(r::TypeRecorder, @nospecialize(x))
    T = typeof(x)
    (x isa Type || x isa Module || x isa Symbol || isbitstype(T) || x isa String) && return
    r.budget > 0 || return
    x in r.seen && return
    push!(r.seen, x)
    r.budget -= 1
    record_contents!(r, x)
end

function record_contents!(r::TypeRecorder, x::Union{Array, Memory})
    isbitstype(eltype(x)) && return
    key = needs_slot_type(eltype(x)) ? (:elem, eltype(x), nothing) : nothing
    for i in eachindex(x)
        isassigned(x, i) || continue
        key === nothing || note_slot!(r, key, x[i])
        record_value!(r, x[i])
    end
end
function record_contents!(r::TypeRecorder, @nospecialize(x))
    T = typeof(x)
    isstructtype(T) || return
    for i in 1:fieldcount(T)
        isdefined(x, i) || continue
        key = needs_slot_type(fieldtype(T, i)) ? (:field, T, fieldname(T, i)) : nothing
        key === nothing || note_slot!(r, key, getfield(x, i))
        record_value!(r, getfield(x, i))
    end
end

"""
    clear_dispatch_candidates!(types...)

Take away all the types that were added with [`add_dispatch_candidates!`](@ref), and add `types` (concrete, as there). Registered types apply to every later compilation in
the process, so a process that compiles programs that do not belong together (the tests of many packages, one after another) clears them between the programs, so that the types that one of them registered are not
what a call on an `Any` is made over in the next. What the packages register when they are loaded (the replacements) is not touched.
"""
function clear_dispatch_candidates!(types::Type...)
    for T in types
        isconcretetype(T) || throw(ArgumentError("$T is not a concrete type"))
    end
    unregister_types!()
    register_types!(types)
    return nothing
end

## The unions that an abstract type is made

# The union of the concrete subtypes of the abstract type `T`, or `nothing` if there are none, too many, or some that
# can not be listed (a subtype that is neither a concrete `DataType` nor abstract). The loaded types are the closed world
# of the program. (Cached for the compilation by type, world and limit: finding them is what takes the time.)
function listed_union(c::Compilation, @nospecialize(T))
    T isa DataType && isabstracttype(T) && T !== Any || return nothing
    # (the types of functions are not listed: there is one for each function and closure, and finding them all, which
    # `subtypes(Function)` does, takes more than a minute the first time in a process that has this package loaded. The
    # functions that a call can have are the ones of closures.jl.)
    T <: Function && return nothing
    limit = c.settings.dispatch_limit
    get!(c.closed_subtypes, (T, Base.get_world_counter(), limit)) do
        found = DataType[]
        function walk(S)
            for s in subtypes(S)
                s isa DataType || return false # (a parametric type, `UnionAll`: its instances can't be listed)
                if isabstracttype(s)
                    walk(s) || return false
                elseif isconcretetype(s)
                    push!(found, s)
                else
                    return false
                end
                length(found) <= limit || return false
            end
            return true
        end
        walk(T) && 2 <= length(found) <= limit ? Union{found...} : nothing
    end
end

# The union of the registered types that are subtypes of `T` (`Any`, or an abstract type that can't be listed), or
# `nothing`. For a call of `show`, which is also made for a `Vector{Any}` in a `Vector{Any}`, they are the types that
# `show` is registered for (see `add_dispatch_candidates!`): those of calls in general, and `Vector{Any}`.
function registered_union(c::Compilation, @nospecialize(T), show::Bool = false; universe::Bool = true)
    # (a `Union` is not looked up: `hash` of a union is the same for all unions, so a table with them for keys compares
    # each with the ones that it has, which for the unions of many types is a subtype check of each pair, and they are
    # not the types that there is a union of (the answer is quick))
    T isa Union && return nothing
    key = (T, show, universe) # (the union of a type is the same for a whole pass: what it is made of is what the compilation was at its start, and the universe, which changes between passes)
    cached = get(c.dispatch.unions, key, missing)
    cached === missing || return cached
    return c.dispatch.unions[key] = registered_union_(c, T, show, universe)
end
# (whether `registered_union(c, T, show)` reads the universe: the types that the program makes, which change between
# passes)
reads_universe(c::Compilation, @nospecialize(T), show::Bool) = c.settings.universe && T isa Type && !(T <: Type) && (T === Any || isabstracttype(Base.unwrap_unionall(T)) || T isa UnionAll)

# the exceptions of Base that a program is likely to catch and show (when it throws them: see `note_thrown!`)
const COMMON_EXCEPTIONS = (ErrorException, ArgumentError, OverflowError, AssertionError, EOFError, DivideError, StringIndexError,)

# the functions that a caught exception is given to to say what it is, or to look at it (`e.msg` is `getproperty(e, :msg)`), and not those that keep it, as the
# constructor of an exception that has it in a field, or `rethrow`, which a call over the types that it can be would only make more of
const EXCEPTION_SHOWERS = (Base.showerror, Base.show, Base.print, Base.println, Base.string, Base.repr, Base.sprint, Base.getproperty,)
function shows_exception(arginfo::CC.ArgInfo)
    f = CC.singleton_type(arginfo.argtypes[1])
    f === nothing && return false
    f === Core.kwcall && length(arginfo.argtypes) >= 4 && (f = CC.singleton_type(arginfo.argtypes[3])) # (`sprint(f, e; context = ...)`)
    return f !== nothing && any(g -> g === f, EXCEPTION_SHOWERS)
end

# the registered types that are subtypes of `T` (`Any`)
function registered_types(c::Compilation, @nospecialize(T), show::Bool)
    candidates = show ? c.registered.show : c.registered.dispatch
    return Type[C for C in candidates if C <: T]
end

function registered_union_(c::Compilation, @nospecialize(T), show::Bool, universe::Bool)
    # (a `UnionAll` that is not abstract is a type that has parameters that are not known, `Dates.DatePart`: its
    # instances are of the types of it that were registered)
    T isa Type && !(T <: Type) && (T === Any || isabstracttype(Base.unwrap_unionall(T)) || T isa UnionAll) || return nothing # (`Type{X}` is not an abstract type of objects)
    candidates = show ? c.registered.show : c.registered.dispatch
    found = Type[C for C in candidates if C <: T]
    if universe && c.settings.universe
        # (the types that the program makes, that are not Julia's own: see slots.jl. How many there are is the limit
        # that the call is split in, once the methods are looked at (`close_abstract_arguments`))
        for t in universe_extras(c, T)
            t in found || push!(found, t)
        end
        # (a type of the program's or of a package, none of whose objects the program makes, has no objects at all: a call on one
        # is a `MethodError`, as for a type that is not registered, and not a call that is left for the runtime to look up.
        # The `Vector{AlgebraicVariable}` of a package that nothing is ever added to is the case.)
        return isempty(found) ? (user_abstract_type(T) ? Union{} : nothing) : Union{found...}
    end
    1 <= length(found) <= c.settings.split_limit || return nothing
    return Union{found...}
end

# whether `T` is an abstract type (or a `UnionAll` of one) that is not one of Julia's own, so that its objects are all among the types that the program makes
user_abstract_type(@nospecialize(T)) = (U = Base.unwrap_unionall(T); U isa DataType && isabstracttype(U) && !julia_owned_module(U.name.module)) ||
                                       (T isa UnionAll && (U = Base.unwrap_unionall(T)) isa DataType && !julia_owned_module(U.name.module))

# (The calls that were made over the registered types, for the warning: function, and the types of its arguments:
# `DispatchState.registered_calls`.)

# whether what is being inferred depends on a type that inference widened to stop a recursion (`LimitedAccuracy`: what
# the statement uses of such types is noted in the frame, and what it infers is not kept for others)
limited_by_recursion(sv) = sv isa CC.InferenceState && !isempty(sv.pclimitations)

# The arguments of a call with the abstract types made unions, and the `Tuple` of their types (that of the function
# comes first, and is not changed), or `nothing` if there is none to change; and whether one of them was made of the
# registered types
# What a call on a value of the type `Any` was made over in this pass, kept for the message that says why a program needs the runtime (`unsplit_calls`): a call that is
# left to the runtime is the one that the message asks about, and how the others were split is what says why it was not. `how` is `:split` (over `n` types, the registered ones
# and those that the program makes), `:registered` (over the `n` registered types alone, as `fit` types fit, more than the limit) or `:none` (not split: `fit` is how many fit)
function note_decision!(c::Compilation, arginfo::CC.ArgInfo, i::Int, how::Symbol, @nospecialize(T), n::Int, fit::Int = n)
    c.dispatch.decisions[(CC.widenconst(arginfo.argtypes[1]), i - 1)] = (how, T, n, fit)
    return nothing
end

function close_abstract_arguments(c::Compilation, interp, arginfo::CC.ArgInfo, max_methods::Int, @nospecialize(sv) = nothing)
    argtypes = copy(arginfo.argtypes)
    changed = false
    registered = false
    isshow = CC.widenconst(argtypes[1]) === typeof(show)
    for i in 2:length(argtypes)
        argtypes[i] isa Core.TypeofVararg && continue # (a call with the arguments that are the rest of a splat: not known)
        T = CC.widenconst(argtypes[i]) # (a constant is of a concrete type; the rest of what is known of an argument is lost)
        # (a type that is not known (`Type`, `DataType`) in a program with slots of types: one of the types they hold, read
        # through something that loses its type, such as a tuple returned by `iterate`. The call is made over them; another type
        # is a `MethodError`)
        if (T === DataType || T === UnionAll || type_value_slot(T)) && (depends!(c, sv, (:type_values,)); c.slots.type_slots) # (see passes.jl)
            u = type_values_union(c, T)
            if u !== nothing
                argtypes[i] = with_methods(c, interp, arginfo, i, u, max_methods)
                registered = true
                changed = true
                continue
            end
        end
        u = listed_union(c, T)
        reg = false
        if u === nothing && T === Any && shows_exception(arginfo) && is_caught_exception(c, arginfo, i, sv)
            # (`catch e`: the registered types, the exceptions of the program's own that it makes, and the exceptions of Base that are
            # commonly caught, for those of them that the code throws. Not all of the exceptions that it throws: a call that is split over
            # more than a few dozen is not one that inference can do.)
            c.slots.catch_seen = true
            depends!(c, sv, (:universe,))
            found = Any[t for t in registered_types(c, T, isshow)]
            for t in universe_extras(c, Exception)
                t in found || push!(found, t)
            end
            for t in thrown_extras(c, Exception)
                (t in COMMON_EXCEPTIONS || user_relevant(t)) && !(t in found) && push!(found, t)
            end
            if !isempty(found) && length(found) <= c.settings.split_limit
                note_dispatch_used!(c, sv)
                u = Union{found...}
                reg = true
                depends!(c, sv, (:pruned,))
                u = without_pruned(c, arginfo, u)
                u === nothing && continue
                u = with_methods(c, interp, arginfo, i, u, max_methods)
                registered |= reg
                argtypes[i] = u
                changed = true
                continue
            end
        end
        if u === nothing
            # (an `Any` that is only what inference makes of a recursion that it does not follow is not a value of any
            # type: the types that are registered need not have its type among them, and the call over them then only
            # throws, which would be taken to be what the method does)
            limited_by_recursion(sv) && continue
            reads_universe(c, T, isshow) && depends!(c, sv, (:universe,)) # (see passes.jl)
            u = registered_union(c, T, isshow)
            if u === nothing
                # (a type that is not abstract is not split: only those that are one are said)
                (T === Any || T isa Type && !(T <: Type) && isabstracttype(Base.unwrap_unionall(T))) && # (as `registered_union_` asks: `isabstracttype` of a `Type{...}` is deprecated)
                note_decision!(c, arginfo, i, :none, T, length(isshow ? c.registered.show : c.registered.dispatch), 0)
                continue
            end
            if u === Union{} # (no object of the type: the call is not made, until the program is found to make one: another pass, as for the types of the universe)
                note_dispatch_used!(c, sv)
                argtypes[i] = Union{}
                changed = true
                continue
            end
            reg = true
            depends!(c, sv, (:pruned,)) # (the types that the call is not made over: see `prune_unviable!`)
            u = without_pruned(c, arginfo, u)
            u === nothing && continue
            # (only the types that some method fits are kept: the others are `MethodError`s whatever the program does,
            # and each of them counts for the limit on the number of cases that a call is split in)
            u = with_methods(c, interp, arginfo, i, u, max_methods)
            if Base.unionlen(u) > c.settings.split_limit
                # (too many with the types that the program makes: the registered ones only, as without them)
                n = Base.unionlen(u)
                u = registered_union(c, T, isshow; universe = false)
                if u === nothing
                    note_decision!(c, arginfo, i, :none, T, length(isshow ? c.registered.show : c.registered.dispatch), n)
                    continue
                end
                u = without_pruned(c, arginfo, u)
                u === nothing && continue
                u = with_methods(c, interp, arginfo, i, u, max_methods)
                note_decision!(c, arginfo, i, :registered, T, Base.unionlen(u), n)
            else
                note_decision!(c, arginfo, i, :split, T, Base.unionlen(u))
            end
        else
            u = with_methods(c, interp, arginfo, i, u, max_methods)
        end
        registered |= reg
        argtypes[i] = u
        changed = true
    end
    changed || return nothing
    return CC.ArgInfo(arginfo.fargs, argtypes), CC.argtypes_to_type(argtypes), registered
end

# The members of the union `u` (what argument `i` can be) that some method fits, with the other arguments as they are
# (their widest: a member no method fits then fits none for their narrower cases). A union with none is left to Julia;
# `u` itself if every member fits, a single type if one does. The function's methods are looked up once (not filtered
# beyond `METHOD_FILTER_LIMIT` methods), and a member fits a method if their types intersect, as Julia matches methods,
# without a lookup for each member (which cost more than it saved).
const METHOD_FILTER_LIMIT = 64

function method_signatures(c::Compilation, interp, @nospecialize(ft), n::Int)
    world = CC.get_inference_world(interp)
    return get!(c.dispatch.signatures, (world, ft, n)) do
        found = CC.findall(Tuple{ft, Vararg{Any, n}}, CC.method_table(interp); limit = METHOD_FILTER_LIMIT)
        found === nothing || length(found.matches) > METHOD_FILTER_LIMIT ? nothing : Any[m.method.sig for m in found.matches]
    end
end

# (a call that has a splat of a length that is not known: the signatures of the methods are looked up for a number of
# arguments, which is not the number that it has: the methods that have another number are not the ones that it can not
# be, and the types that only they fit would be left out)
has_unknown_length(arginfo::CC.ArgInfo) = any(a -> a isa Core.TypeofVararg, arginfo.argtypes)

function with_methods(c::Compilation, interp, arginfo::CC.ArgInfo, i::Int, u, max_methods::Int)
    (c.settings.filter_by_methods && Base.unionlen(u) > 1 && !has_unknown_length(arginfo)) || return u
    ft = CC.widenconst(arginfo.argtypes[1])
    sigs = method_signatures(c, interp, ft, length(arginfo.argtypes) - 1)
    (sigs === nothing || isempty(sigs)) && return u
    others = Any[a isa Core.TypeofVararg ? Any : CC.widenconst(a) for a in arginfo.argtypes]
    kept = Any[]
    members = Base.uniontypes(u)
    for M in members
        others[i] = M
        atype = Tuple{others...}
        meets_any(atype, sigs) && push!(kept, M)
    end
    (isempty(kept) || length(kept) == length(members)) && return u
    return Union{kept...}
end

# Whether the call dispatches on its argument types: more than one method fits, too many to count, or the one that fits
# does not cover the arguments. (Julia resolves a call of a few methods by testing their signature types and calls the
# method with the argument as that type: for an unlisted abstract type that dispatches again inside. So the types of the
# objects are tested here, and an unknown type is an error.)
function dispatch_needed(interp, arginfo::CC.ArgInfo, @nospecialize(atype), max_methods::Int)
    # (an argument of a type that has parameters that are not known (`Dates.DatePart`, a parametric struct that
    # inference has merged the instances of) is an object of one of the registered types of it, whatever the one method
    # is that fits all of them)
    for i in 2:length(arginfo.argtypes)
        arginfo.argtypes[i] isa Core.TypeofVararg && continue
        T = CC.widenconst(arginfo.argtypes[i])
        T isa UnionAll && !(T <: Type) && return true
    end
    matches = method_matches(interp, arginfo, atype, max_methods)
    matches isa CC.FailedMethodMatch && return true
    return length(matches.applicable) > 1 || !CC.fully_covering(matches)
end

# the methods that fit a call (what Julia's inference finds them with), or `FailedMethodMatch` if there are too many to
# count
method_matches(interp, arginfo::CC.ArgInfo, @nospecialize(atype), max_methods::Int) = arginfo.fargs === nothing ?
    CC.find_method_matches(interp, arginfo.argtypes, atype; max_methods) :
    CC.find_method_matches(interp, arginfo.argtypes, atype; max_methods, fargs = arginfo.fargs)

# whether some method fits a call with these argument types: by the signatures of the methods of the function (looked up
# once: see `method_signatures`) when it has few, and else as inference finds them
function some_method_fits(c::Compilation, interp, arginfo::CC.ArgInfo, @nospecialize(atype), max_methods::Int)
    sigs = c.settings.filter_by_methods && !has_unknown_length(arginfo) ? method_signatures(c, interp, CC.widenconst(arginfo.argtypes[1]), length(arginfo.argtypes) - 1) : nothing
    sigs === nothing || return meets_any(atype, sigs)
    matches = method_matches(interp, arginfo, atype, max_methods)
    return matches isa CC.FailedMethodMatch || !isempty(matches.applicable) # (too many to count: some fit)
end

# For calls over the registered types: the matches are marked as not covering the argument types (`fully_covers`, which
# Julia's union splitting looks at), so the call tests every type instead of all but the last; anything left over is a
# `MethodError`, since `Any` can be more than the registered types.
function uncovered(info::CC.MethodMatchInfo)
    matches = Core.MethodMatch[Core.MethodMatch(m.spec_types, m.sparams, m.method, false) for m in info.results.matches]
    results = CC.MethodLookupResult(matches, info.results.valid_worlds, info.results.ambig)
    new = CC.MethodMatchInfo(results, info.mt, info.atype, false)
    copyto!(new.edges, info.edges)
    copyto!(new.needs_mi_edges, info.needs_mi_edges)
    copyto!(new.call_results, info.call_results)
    return new
end
function uncovered(info::CC.UnionSplitInfo)
    split = copy(info.split)
    split[end] = uncovered(split[end])
    return CC.UnionSplitInfo(split)
end
uncovered(info) = info

function CC.abstract_call_gf_by_type(interp::OverridesInterpreter, @nospecialize(f), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                     @nospecialize(atype), vtypes::VTypes,
                                     sv::Union{CC.IRInterpretationState{I}, CC.InferenceState{I}} where I<:CC.AbstractInterpreter,
                                     max_methods::Int)
    c = compilation()
    if sv isa CC.InferenceState
        warn_unreplaced!(c, f)
        # (a function that the target does not have, replaced by one of Julia's: see `replace_on_target!`)
        replacement = target_replacement(f, @view arginfo.argtypes[2:end])
        replacement === nothing || return redirect(interp, replacement, Any[], 2, arginfo, si, vtypes, sv)
        # (a call with keywords is `Core.kwcall(keywords, f, args...)`: the same, with the function that is called replaced)
        if f === Core.kwcall && length(arginfo.argtypes) >= 3
            called = CC.singleton_type(arginfo.argtypes[3])
            called === nothing || warn_unreplaced!(c, called)
            replacement = called === nothing ? nothing : target_replacement(called, @view arginfo.argtypes[4:end])
            replacement === nothing || return redirect(interp, kwcall_with, Any[replacement], 2, arginfo, si, vtypes, sv; positions = Int[2; 4:length(arginfo.argtypes)])
        end
    end
    # (`cat(...; dims = 1)`, with the dimensions a number or numbers that are constants: Julia compiles `_cat(dims::Int, ...)` for any number, where the length of the
    # tuple of the shape is not known, and what it makes of it needs the runtime. `dims = Val(1)` has them in its type: it is what Julia's own `cat(...; dims = Val(1))` is)
    if sv isa CC.InferenceState && f === Core.kwcall && length(arginfo.argtypes) >= 4 && CC.singleton_type(arginfo.argtypes[3]) in (Base.cat, Base.mapslices)
        keywords = CC.singleton_type(arginfo.argtypes[2])
        if keywords isa NamedTuple{(:dims,)}
            d = keywords.dims
            if d isa Int || (d isa Tuple && !isempty(d) && all(x -> x isa Int, d))
                # (`mapslices` has no `Val` of its own: `mapslices_val`, in `overrides/collections.jl`, is it with the dimensions in the type)
                CC.singleton_type(arginfo.argtypes[3]) === Base.mapslices && length(arginfo.argtypes) == 5 &&
                    return redirect(interp, mapslices_val, Any[Val(d)], 2, arginfo, si, vtypes, sv; positions = [4, 5])
                CC.singleton_type(arginfo.argtypes[3]) === Base.cat &&
                    return redirect(interp, Core.kwcall, Any[(; dims = Val(d))], 2, arginfo, si, vtypes, sv; positions = collect(3:length(arginfo.argtypes)))
            end
        end
    end
    # (a call that is made for an object that is a constant: code of its own for the object, see "Any function, for each
    # object" in object_calls.jl)
    if sv isa CC.InferenceState
        plan = object_call_plan(c, interp, f, arginfo)
        plan === nothing || return redirect(interp, plan[1], plan[2], 0, arginfo, si, vtypes, sv; positions = plan[3])
        # (a call that is given the name of an entry of a table that is looked up: code of its own for the name, see "Any function, for each name of a table" in object_calls.jl)
        plan = symbol_call_plan(c, interp, f, arginfo, sv)
        plan === nothing || return redirect(interp, plan[1], plan[2], 0, arginfo, si, vtypes, sv; positions = plan[3])
    end
    registered = false
    slot_argtypes = arginfo.argtypes # (what the arguments were before they were closed: see below)
    closed = close_abstract_arguments(c, interp, arginfo, max_methods, sv)
    # (an argument that is an object of a type that the program makes none of, see `registered_union_`: the call is a `MethodError` that is not reached)
    closed !== nothing && any(a -> a === Union{}, closed[1].argtypes) &&
        return CC.Future(CC.CallMeta(Union{}, MethodError, CC.EFFECTS_THROWS, CC.NoCallInfo()))
    # (a call that none of the types that the arguments are closed to has a method for is left as it is: it is not known
    # what the arguments are, and the result of the call is not that it is an error, which would make what calls it one
    # too)
    closed === nothing || some_method_fits(c, interp, closed[1], closed[2], max_methods) || (closed = nothing)
    if closed !== nothing && dispatch_needed(interp, arginfo, atype, max_methods)
        original = arginfo.argtypes
        arginfo, atype, registered = closed
        note_dispatch_split!(c, f, original, arginfo.argtypes, registered)
        max_methods = max(max_methods, c.settings.split_limit) # (one method for each type, at most)
        if registered
            fname = f isa Function ? nameof(f) : f isa Type ? f : nameof(typeof(f))
            # (the function and the types: made into text only for the message, as this is each call that is made over
            # them)
            key = (fname, Any[T isa Core.TypeofVararg ? T : CC.widenconst(T) for T in original[2:end]])
            calls = c.dispatch.registered_calls
            calls[key] = get(calls, key, 0) + 1
            note_cases!(c, sv, original, arginfo)
            census_on() && note_census!(c, sv, original, arginfo)
            note_dispatch_used!(c, sv)
        end
    end
    # (an argument of an abstract type: slot types may make it narrower (slots.jl). The types are those before closing to
    # listed subtypes: `LinkedList{Int}` closed to `Cons{Int}` would read fields from what may be a `Nil`, which only slot
    # types rule out)
    if !registered && !c.dispatch.registered_used && c.slots.mode !== :off
        for T in slot_argtypes[2:end]
            T isa Core.TypeofVararg && continue
            T = CC.widenconst(T)
            # (a struct of the program with parameters that are not known, `Input` of `Input{T}`, is what is read from a
            # slot that is declared so: what the slots hold is its instances. Not Julia's own, a `Vector` or a `Dict` of
            # some type: most programs have those, and would be analyzed for them)
            if (((T isa DataType && isabstracttype(T)) || unknown_parameters_of_program(T)) && !(T <: Function) && !(T <: Type)) || type_value_slot(T)
                # (a type as a value that is not known, `Type`: it is what is read from a slot of types, see slots.jl)
                note_dispatch_used!(c, sv)
                break
            end
        end
    end
    # (a call on one of a few types is split in those cases, but Julia does not follow a call with more than `max_methods`
    # methods, as functions of types can have; only in programs with slots of types, since unions of a few types are common in
    # Base, `convert(::Union{Type{Bool},Type{Int}}, x)`)
    if any(a -> !(a isa Core.TypeofVararg) && (T = CC.widenconst(a); T isa Union && all(exact_type_value, Base.uniontypes(T))), arginfo.argtypes[2:end]) &&
            (depends!(c, sv, (:type_values,)); c.slots.type_slots) # (see passes.jl)
        max_methods = max(max_methods, c.settings.split_limit)
    end
    call = @invoke CC.abstract_call_gf_by_type(interp::CC.AbstractInterpreter, f::Any, arginfo::CC.ArgInfo, si::CC.StmtInfo, atype::Any,
                                               vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int)
    registered || return call
    return CC.Future{CC.CallMeta}(call, interp, sv) do result, interp, sv
        return CC.CallMeta(result.rt, result.exct, result.effects, uncovered(result.info), result.refinements)
    end
end

## `show` of an element whose types are known

# `show_element(io, x, T)` shows an element that is declared to be of the type `T` (`Any`, for the elements of a `Vector{Any}` or a
# field), which is made over the registered types. But the element has the types that inference found for it (the slots of
# containers of abstract elements, when slots.jl knows what is in them): a concrete type, or a few. When that is so the call is
# `show(io, x)`, made over them, and the registered types are not asked. Each is a case of a call (`note_cases!`), so one whose
# code can not be compiled is left out (`prune_unviable!`), and then the element is shown over the registered types, as it was.
function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(show_element), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    at = arginfo.argtypes
    if length(at) == 4
        T = callback_value_type(at[4])
        X = CC.widenconst(at[3])
        members = Base.uniontypes(X)
        if T !== nothing && !isconcretetype(T) && !isempty(members) && all(m -> m isa DataType && isconcretetype(m), members)
            c = compilation()
            depends!(c, sv, (:pruned,)) # (the types that the call is not made over: see `prune_unviable!`)
            pruned = get(c.closures.pruned, :show, nothing)
            if pruned === nothing || !any(m -> m in pruned, members)
                fi = frame_findings(sv)
                for m in members
                    push!(c.dispatch.cases, (:show, m))
                    fi === nothing || (:show, m) in fi.cases || push!(fi.cases, (:show, m))
                end
                return redirect(interp, show, Any[], 2, arginfo, si, vtypes, sv; positions = [2, 3], argtypes = Any[at[2], X],
                                then = (result, _) -> CC.CallMeta(Nothing, result.exct, result.effects, result.info, result.refinements))
            end
        end
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

## Calls over the registered types that can not be compiled
#
# A call on an `Any` is made over the registered types and the universe, which is more than what the values can be: a type that
# no value of reaches the call has code that is compiled for it all the same, and for some types (a struct that has a closure in
# a field, a `Module`) that code can not be compiled. That is not an error of the program: the value is never of that type.
# So when the code of a call over the registered types can not be compiled (the strict check says where, with the way from the
# entry point), the type is left out of that call, as the registered types that are not are: it is a `MethodError` if a value
# of it reaches the call, and compiling says so. The next pass is made without it. (`pruned` is of the compilation; the cases
# of each call, kept with the code of the method that makes it, are what a failure is attributed to.)

# the name of the function of a call, as the functions of the code that is compiled have it (`show`, `print`); `:unknown` for
# one that has no name that the code is known by
function callee_symbol(@nospecialize(ft))
    ft = CC.widenconst(ft)
    if ft isa DataType
        isdefined(ft, :instance) && ft.instance isa Function && return nameof(ft.instance)
        ft <: Type && length(ft.parameters) == 1 && ft.parameters[1] isa DataType && return nameof(ft.parameters[1])
    end
    return :unknown
end

# the members of `u` that the call is made over: those that were not left out of it
function without_pruned(c::Compilation, arginfo::CC.ArgInfo, @nospecialize(u))
    isempty(c.closures.pruned) && return u
    list = get(c.closures.pruned, callee_symbol(arginfo.argtypes[1]), nothing)
    list === nothing && return u
    kept = Any[M for M in Base.uniontypes(u) if !(M in list)]
    isempty(kept) && return nothing
    return Union{kept...}
end

# the types that the arguments of the call were closed to, for each function that is called: what a failure is attributed to
function note_cases!(c::Compilation, @nospecialize(sv), original, closed::CC.ArgInfo)
    name = callee_symbol(closed.argtypes[1])
    name === :unknown && return
    fi = frame_findings(sv)
    for i in 2:length(original)
        original[i] isa Core.TypeofVararg && continue
        CC.widenconst(original[i]) === CC.widenconst(closed.argtypes[i]) && continue
        for M in Base.uniontypes(CC.widenconst(closed.argtypes[i]))
            push!(c.dispatch.cases, (name, M))
            fi === nothing || (name, M) in fi.cases || push!(fi.cases, (name, M))
        end
    end
    return
end

# The methods (as `(name, file, line)` of their definitions: what the strict check has for the places that it names) that
# the code of `mi` reaches, through the methods that it calls and those that were inlined in it
function reached_methods(c::Compilation, mi::Core.MethodInstance, owner, cache::IdDict{Core.MethodInstance, Set{Tuple{String, String, Int}}})
    haskey(cache, mi) && return cache[mi]
    found = Set{Tuple{String, String, Int}}()
    seen = Base.IdSet{Core.MethodInstance}()
    stack = Core.MethodInstance[mi]
    while !isempty(stack)
        m = pop!(stack)
        m in seen && continue
        push!(seen, m)
        if m.def isa Method
            push!(found, (String(m.def.name), basename(String(m.def.file)), Int(m.def.line)))
        end
        ci = live_instance(m, owner)
        ci === nothing && continue
        for e in ci.edges
            callee = e isa Core.CodeInstance ? CC.get_ci_mi(e) : e isa Core.MethodInstance ? e : nothing
            callee isa Core.MethodInstance && push!(stack, callee)
        end
    end
    return cache[mi] = found
end

# A call over the registered types whose code can not be compiled, from the strict check that said so (`e`): for each place that
# it names, the cases of the calls over the registered types (the function, and a type that it was made over) whose code reaches
# the method that has the place, are left out. A case is attributed to a place by what its code reaches, since the compiled
# functions do not say what type they are for. Whether any was left out: another pass is made.
function prune_unviable!(c::Compilation, e)
    e isa UnsupportedCodeError || return false
    isempty(c.dispatch.cases) && return false
    isempty(c.inferred) && return false
    owner = c.inferred[1][2]
    # (what each specialization of a function of a case, for the type of the case, reaches)
    by_name = Dict{Symbol, Vector{Core.MethodInstance}}()
    for (mi, o) in c.inferred
        (o === owner && mi.def isa Method) || continue
        push!(get!(Vector{Core.MethodInstance}, by_name, mi.def.name), mi)
    end
    cache = IdDict{Core.MethodInstance, Set{Tuple{String, String, Int}}}()
    added = false
    for (_, sites) in e.sites, site in sites
        isempty(site.methods) && continue
        failing = site.methods[1] # (the method that has the call, from the debug information of the call: the innermost)
        for (name, M) in c.dispatch.cases
            list = get(c.closures.pruned, name, nothing)
            list !== nothing && M in list && continue
            # (a type that was registered is one that the user said values of are there: it is not left out for what other types
            # need. A place in a function that every case reaches (`print`, `getindex`) is the same for all of them, and the code of
            # the case that does not compile is not told apart from the others that reach it by the functions, only by what they do)
            (M in c.registered.dispatch || M in c.registered.show) && continue
            implicated = false
            for mi in get(by_name, name, Core.MethodInstance[])
                sig = Base.unwrap_unionall(mi.specTypes)
                sig isa DataType && any(p -> p === M, sig.parameters) || continue
                failing in reached_methods(c, mi, owner, cache) && (implicated = true; break)
            end
            implicated || continue
            push!(get!(Vector{Any}, c.closures.pruned, name), M)
            added = true
            message = string("a call of `", name, "` over the registered types and the universe is not made over `", M,
                             "`: the code for it can not be compiled (", site.function_name, " in `", failing[1], "`, ", failing[2], ":", failing[3], "). A value of that type that reaches the call is a `MethodError`.")
            # (a type of Julia's own that the program found for itself (a `Vector{TypeVar}` that something of Base holds) is one that the
            # program has no value of that the user could say: a warning is for a type that the user made or registered)
            if user_relevant(M) || M in c.registered.dispatch || M in c.registered.show
                compile_warning!((:unviable, name, M), message)
            else
                @debug message _id = :static_pruned
            end
        end
    end
    return added
end

function unknown_parameters_of_program(@nospecialize(T))
    T isa UnionAll || return false
    u = Base.unwrap_unionall(T)
    return u isa DataType && !isabstracttype(u) && !julia_owned_module(u.name.module)
end

# What the compile that has just been done did over the registered types, as a debug message (shown with
# `JULIA_DEBUG=StaticRuntime`): a program that has a value of a type that is not one of them aborts when it
# reaches such a call (and says which one)
function report_registered_dispatch(c::Compilation)
    registered = c.dispatch.registered_calls
    isempty(registered) && return
    calls = sort!(unique!([string(f, "(", join(("::" * string(T) for T in types), ", "), ")") for (f, types) in keys(registered)]))
    empty!(registered)
    shown = join(("`$c`" for c in first(calls, 5)), ", ") * (length(calls) > 5 ? ", and $(length(calls) - 5) more" : "")
    @debug "Dispatch on `Any` or on an abstract type with unlisted subtypes was resolved over registered types: a value of another type that reaches such a call aborts the program with a MethodError. Add types with `add_dispatch_candidates!`." calls = shown candidates = join(string.(c.registered.dispatch), ", ") _id = :static_dispatch_candidates
end

# Whether the type `atype` meets one of `sigs`. (A loop, and not `any` with a closure: in the closures here a type that
# a closure takes makes it a method of its own, which Julia compiles for each type, when the program is compiled: here,
# and in the others of the package that take a type, as `holds_object_slots` does.)
function meets_any(@nospecialize(atype), sigs)
    for sig in sigs
        typeintersect(atype, sig) !== Union{} && return true
    end
    return false
end

# `show(io, T)` of a type that is a value (`DataType`) on one of the program's streams: the call of `show_type_value`,
# which prints the type's text from the table that the linker makes. (`show` for any `T` finds `T` at run time, and Julia
# can not choose a method for a `DataType`.)
function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(Base.show), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    argtypes = arginfo.argtypes
    if length(argtypes) == 3 && !(argtypes[3] isa Core.Const) && CC.widenconst(argtypes[3]) === DataType
        IOT = CC.widenconst(argtypes[2])
        (IOT <: ShowStream || IOT <: Base.GenericIOBuffer) && return redirect(interp, show_type_value, Any[], 2, arginfo, si, vtypes, sv)
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

## Calls that are other calls on a target

# What a target does not have is replaced by what is written in Julia (`replace_on_target!`, registry.jl): the table that a program for the target is given, from what the compilation took of the registry when it started.
kwcall_with(g, keywords, args...) = Core.kwcall(keywords, g, args...)
function target_replacement(@nospecialize(f), @nospecialize(argtypes) = nothing)
    c = current_compilation()
    c === nothing && return target_replacement(REGISTRY.replacements, default_target(), false, f, argtypes)
    return target_replacement(c.registered.replacements, c.target, c.settings.replace_libs, f, argtypes; vector_math = c.settings.vector_math)
end
function target_replacement(replacements, target::Target, replace_libs::Bool, @nospecialize(f), @nospecialize(argtypes) = nothing; vector_math::VectorMath = false)
    isempty(replacements) && return nothing
    g = covering_replacement(get(replacements, system_symbol(system_of(target)), nothing), f, argtypes)
    g === nothing || return g
    # (`libraries = :replace`: what is written in Julia for a function of a library: the functions of `Base.PCRE`, in `overrides/regex_replace.jl`, those of BLAS and LAPACK, in `ext/StaticRuntimeLinearAlgebraExt.jl`)
    g = covering_replacement(replace_libs ? get(replacements, :replace, nothing) : nothing, f, argtypes)
    g === nothing || return g
    # (`:vector_math`, with `vector_math` on: what is made of polynomials that the vectorizer can use, in the place of Julia's, in `overrides/vector_math.jl`)
    g = covering_replacement(vector_math_selected(vector_math, f) ? get(replacements, :vector_math, nothing) : nothing, f, argtypes; splats = false)
    g === nothing || return g
    # (`:cross`: for every program that is made for another target than the host's: what a function of a library is, where there is no library to call)
    return covering_replacement(is_cross(target) ? get(replacements, :cross, nothing) : nothing, f, argtypes)
end

# The replacement of `f` in a table, if it covers the call: it has a method for the types of the arguments. A call that it has none for is the call of `f` as it is (`lu` of a sparse matrix is replaced, and `lu`
# of a dense one is not, by a `g` that has methods for the sparse ones). As for an `@override`, what has a method for the call is called, and not one of `f`'s that is more specific; unlike an override it is for
# the target that the table is for, and a call is not split over the members of a `Union` of the types of its arguments (a `g` with no method for the union as a whole does not cover it). A call that has arguments
# that are not known in number (a splat) is replaced, and so is any call when the types are not given. (Not for `:vector_math`, whose functions are the numbers' own: the call of the specialization that has them is replaced.)
function covering_replacement(table, @nospecialize(f), @nospecialize(argtypes); splats::Bool = true)
    table === nothing && return nothing
    g = get(table, f, nothing)
    (g === nothing || argtypes === nothing) && return g
    any(t -> t isa Core.TypeofVararg, argtypes) && return splats ? g : nothing
    return hasmethod(g, Tuple{Any[CC.widenconst(t) for t in argtypes]...}) ? g : nothing
end

# `libraries = :replace` and a function of a library that has no replacement written in Julia (what a package registers in the table `:unreplaced`, with the function that says so): the program is told, once for each
# function, as what it does is not what `:replace` is for: it calls the library where the target can load one (and so needs it when it is run), or stops with an error where it cannot
function warn_unreplaced!(c::Compilation, @nospecialize(f))
    c.settings.replace_libs || return nothing
    table = get(c.registered.replacements, :unreplaced, nothing)
    (table === nothing || !haskey(table, f) || f in c.unreplaced) && return nothing
    push!(c.unreplaced, f)
    what = is_cross(c.target) ? "the program stops with an error if it reaches the call: a program for this target cannot load a library" :
                                "the program calls the library, which has to be there when it is run (as without `libraries = :replace`)"
    @warn "`libraries = :replace` has no replacement written in Julia for `$(nameof(parentmodule(f))).$(nameof(f))`: $what"
    return nothing
end

## The target of the program, a constant

# `program_system()`, `program_arch()`, `program_nthreads()`, and `program_wide_rng()` (see targets.jl): those of the compilation, as constants. They are not `:consistent`: a function that calls them must not be run by the compiler to find its value,
# as what it would find is the host's.
const TARGET_EFFECTS = CC.Effects(CC.EFFECTS_TOTAL; consistent = CC.ALWAYS_FALSE)
program_constant(::typeof(program_system), target::Target, settings::Settings) = system_of(target)
program_constant(::typeof(program_arch), target::Target, settings::Settings) = target.arch
program_constant(::typeof(program_nthreads), target::Target, settings::Settings) = settings.nthreads
program_constant(::typeof(program_wide_rng), target::Target, settings::Settings) = settings.wide_rng
function CC.abstract_call_known(interp::OverridesInterpreter, f::Union{typeof(program_system), typeof(program_arch), typeof(program_nthreads), typeof(program_wide_rng)}, arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    if length(arginfo.argtypes) == 1
        c = current_compilation()
        value = c === nothing ? program_constant(f, default_target(), Settings()) : program_constant(f, c.target, c.settings)
        return CC.Future(CC.CallMeta(CC.Const(value), Union{}, TARGET_EFFECTS, CC.NoCallInfo()))
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

## The objects of the program

# `per_program(T, key)` (see method_table.jl): the object of the compilation, as a constant (`const_call`, object_calls.jl: not `:consistent`, as it belongs to the compilation)
function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(per_program), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    if length(arginfo.argtypes) == 3
        T, key = CC.instanceof_tfunc(arginfo.argtypes[2])[1], CC.instanceof_tfunc(arginfo.argtypes[3])[1]
        c = current_compilation()
        c !== nothing && isconcretetype(T) && return const_call(program_object(c, T, key))
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

## `pkgversion` of a module, made when compiling

# `pkgversion(m)` reads the `Project.toml` of the package from its path (`ijl_module_uuid`, the file system): a program has the version that
# the package had when it was compiled, for a module that is known. (Where it is not a constant, the call is Base's, which a program can not have.)
function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(Base.pkgversion), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    argtypes = arginfo.argtypes
    if length(argtypes) == 2
        m = CC.singleton_type(argtypes[2])
        if m isa Module
            v = try
                Base.invokelatest(Base.pkgversion, m)
            catch e
                rethrow_interrupt(e)
                missing
            end
            v === missing || return CC.Future(CC.CallMeta(CC.Const(v), Union{}, CC.EFFECTS_TOTAL, CC.NoCallInfo()))
        end
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

## `nameof` and `parentmodule` of a module, made when compiling

# What a module is called, and what it is in, is in libjulia (`ijl_module_name`, `ijl_module_parent`): a program has the answer for a module that is known when it is compiled.
# (The module itself is not in the program, so it can not be printed: a module has no type that says which one it is, as a function or a type has, and the call that prints it does not have it as a constant.)
for name in (:nameof, :parentmodule)
    @eval function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(Base.$name), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                          vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
        argtypes = arginfo.argtypes
        if length(argtypes) == 2
            m = CC.singleton_type(argtypes[2])
            m isa Module && return CC.Future(CC.CallMeta(CC.Const(Base.$name(m)), Union{}, CC.EFFECTS_TOTAL, CC.NoCallInfo()))
        end
        return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
    end
end

## `show` of a type that is a value, and text made when compiling

# `host_text(f, x)` (see overrides/printing.jl): the text that `f` prints for `x` in the process that compiles, made when compiling,
# in its world, when both are known; what the program has is the text.
function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(host_text), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    argtypes = arginfo.argtypes
    if length(argtypes) == 3
        p, x = CC.singleton_type(argtypes[2]), CC.singleton_type(argtypes[3])
        if p !== nothing && x !== nothing
            text = try
                Base.invokelatest(host_string, p, x)
            catch e
                rethrow_interrupt(e)
                nothing
            end
            text isa String && return CC.Future(CC.CallMeta(CC.Const(text), Union{}, CC.EFFECTS_TOTAL, CC.NoCallInfo()))
        end
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end


# The calls on an `Any` of the last compilation that were not split over the types that they can have (`note_decision!`), for the message of an `UnsupportedCodeError`: those that
# were left as they were, and those that were split over the registered types alone (what is not among them is an error when the program runs)
function unsplit_calls()
    c = LAST_COMPILATION[]
    c === nothing && return String[]
    limit = c.settings.split_limit
    lines = Tuple{Int, String}[]
    for ((f, i), (how, T, n, fit)) in c.dispatch.decisions
        how === :split && continue
        what = string("argument ", i, " of a call of `", f, "`: ")
        if how === :registered
            push!(lines, (0, string(what, "split over the ", n, " registered types only (", fit, " types fit with the ones that the program makes, more than the limit of ", limit, "): another type is an error when the program runs")))
        else
            push!(lines, (1, string(what, "not split (a `", T, "`: ", fit > limit ? string(fit, " types fit, more than the limit of ", limit, ", and ") : "", n == 0 ? "no types are registered" : string(n, " are registered"), ")")))
        end
    end
    return String[l for (_, l) in sort!(lines)]
end
