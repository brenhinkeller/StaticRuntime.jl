# Why an entry point can't be compiled when its return type is not concrete.
#
# StaticCompiler stops with "did not infer to a concrete type. Got `Union{}`", which does not say what in the program
# makes it so. The most common causes are a call that always throws (or that no method fits, as far as the compiler can
# tell), and a value whose type is only known when the program runs (`Val(n)` of a variable, a type that has a size in
# it that is computed, a collection of an abstract type). Before the call to StaticCompiler the entry point is inferred
# (the result is kept, so that it costs little), and when it is not concrete, the calls that it is made of are followed,
# down to the one that is `Union{}` (or abstract) there, and said.

"""
    InferenceError

An entry point that does not infer to a concrete type, with the calls in the program that it comes from.
"""
struct InferenceError <: Exception
    call::String
    rt::Any
    path::Vector{String}  # the calls, from the entry point to where the type was lost
    notes::Vector{String} # what is wrong with the arguments of that call
end

# A type as it is said in a message: the parameters of a type that has parameters of parameters are left out (`ODEProblem{Vector{Float64}, …}`, which is what the types of a
# package are, a line of a thousand characters), and the line is cut at `width`
function abbreviate_types(s::AbstractString; keep::Int = 2, width::Int = 220)
    out = IOBuffer()
    depth = 0
    skipped = false
    for ch in s
        if ch == '{'
            depth += 1
            depth <= keep ? print(out, ch) : (skipped || print(out, "{…"); skipped = true)
        elseif ch == '}'
            depth <= keep ? print(out, ch) : (depth == keep + 1 && print(out, "}"); true)
            depth == keep + 1 && (skipped = false)
            depth -= 1
        elseif depth <= keep
            print(out, ch)
        end
    end
    r = String(take!(out))
    return length(r) > width ? string(first(r, width - 1), "…") : r
end

"""
    brief(e::InferenceError) -> String

The few lines of the message that say where it ended: the entry point, the last call of the path (the one that was `Union{}`), and what the compiler found about it.
"""
function brief(e::InferenceError)
    io = IOBuffer()
    println(io, "InferenceError: ", e.call, " is `", e.rt, "`; the path has ", length(e.path), " calls, the last is")
    isempty(e.path) || println(io, "  ", abbreviate_types(last(e.path); width = 160))
    isempty(e.notes) || println(io, abbreviate_types(first(e.notes); width = 520))
    return String(take!(io))
end

Base.showerror(io::IO, e::InferenceError) = Runtime.show_bounded(show_inference_error, io, e)
function show_inference_error(io::IO, e::InferenceError)
    println(io, "InferenceError: ", e.call, " does not infer to a concrete type: it is `", e.rt, "`")
    if e.rt === Union{}
        println(io, "\nThat means that the compiler found that it can only throw, or that it calls something that no method fits the arguments of.")
    else
        println(io, "\nThe type of the result is not known when compiling, so the compiled code could not say what it returns.")
    end
    if !isempty(e.path)
        println(io, "\nThe calls that it comes from, from the entry point:")
        for (i, line) in enumerate(e.path)
            println(io, "  " ^ min(i, 6), abbreviate_types(line))
        end
    end
    for note in e.notes
        println(io, "\n", note)
    end
    print(io, "\nHints: a type that is only known when the program runs (`Val(n)`, `SVector{n}`, a `Vector` where a `Tuple` or `SVector` is meant) is the usual cause; ",
          "give it as a constant, or in the type of an argument. `allow_unsafe = true` does not help here: the return type has to be concrete.")
end

# the global variable that is not `const` that an argument is (read directly, or by a statement before), or `nothing`
function nonconst_global(ci::Core.CodeInfo, a)
    a isa Core.SSAValue && a.id <= length(ci.code) && (a = ci.code[a.id])
    return a isa GlobalRef && isdefined(a.mod, a.name) && !isconst(a.mod, a.name) ? a : nothing
end

function type_of_argument(ci::Core.CodeInfo, a)
    a isa Core.SSAValue && return CC.widenconst(ci.ssavaluetypes[a.id])
    a isa Core.Argument && return CC.widenconst(ci.slottypes[a.n])
    # (the type of a global that is not `const` is not known: it is whatever it is when the program runs)
    a isa GlobalRef && return isdefined(a.mod, a.name) ? (isconst(a.mod, a.name) ? Core.Typeof(getglobal(a.mod, a.name)) : Any) : Any
    a isa QuoteNode && return Core.Typeof(a.value)
    return Core.Typeof(a)
end

function callee_name(ci::Core.CodeInfo, f)
    f isa GlobalRef && return string(f.name)
    # (Julia 1.14 refers to a global by its binding: `BindingPartition(for Base.throw: ...)`)
    if nameof(typeof(f)) === :BindingPartition
        m = match(r"for ([\w.!]+?):", string(f))
        m === nothing || return last(split(m.captures[1], '.'))
    end
    f isa QuoteNode && return string(f.value)
    if f isa Core.SSAValue || f isa Core.Argument
        T = type_of_argument(ci, f)
        return T isa DataType && Base.issingletontype(T) ? string(T.instance) : string(T)
    end
    return string(f)
end

method_instance(x::Core.MethodInstance) = x
method_instance(x::Core.CodeInstance) = x.def isa Core.MethodInstance ? x.def : nothing
method_instance(x) = nothing

# whether a statement is a call of a function that is made to throw (`_throw_boundserror_indices`, `throw_boundserror`,
# `error`)
function thrower_call(ci::Core.CodeInfo, st::Expr)
    name = if st.head === :invoke
        mi = method_instance(st.args[1])
        mi !== nothing && mi.def isa Method ? string(mi.def.name) : callee_name(ci, st.args[2])
    else
        callee_name(ci, st.args[1])
    end
    return startswith(name, "_throw") || startswith(name, "throw") || name in ("error", "Base.error")
end

# the calls, inside the code of `f(types...)`, that have the type `Union{}` (what makes it that), as lines to say; and
# what is wrong with the arguments of the last one
function explain_inference!(path::Vector{String}, notes::Vector{String}, f, tt::Type, seen::Set; depth::Int = 0, kwargs...)
    depth > 40 && return false
    ci = try
        first(only(StaticCompiler.static_code_typed(f, tt; kwargs...)))
    catch e
        rethrow_interrupt(e)
        return false
    end
    return explain_codeinfo!(path, notes, ci, seen; depth, kwargs...)
end

# The code that a call was inferred as, from what is kept (the `CodeInstance` of a call is in the code that has it), for
# any types of the arguments: `static_code_typed` takes only those that a method instance can be made of (a tuple of
# concrete types, and not `Type{Plot}` of a type that has parameters)
function inferred_codeinfo(x)
    x isa Core.CodeInstance || return nothing
    mi = x.def
    mi isa Core.MethodInstance && mi.def isa Method || return nothing
    src = x.inferred
    src isa Core.CodeInfo && return src
    src isa String || return nothing
    return attempt(() -> ccall(:jl_uncompress_ir, Any, (Any, Any, Any), mi.def, x, src)::Core.CodeInfo)
end

# The argument of a call that inference narrowed, to the type that it has in this call, from a type that is not one type (`Any`, `DataType`, an abstract type): the call is one of the
# cases of a call that was made for each of the types that the value can be (the registered types and the universe, or the types that are stored in a field of the type `Any`). When
# one of the cases only throws, as `chk(::Missing)` does for a value that is the type of a field, what the message says is the case, and not why it comes up: the value was not known to be one type
function narrowed_argument(ci::Core.CodeInfo, a)
    a isa Core.SSAValue && a.id <= length(ci.code) || return nothing
    st = ci.code[a.id]
    st isa Core.PiNode || return nothing
    from = type_of_argument(ci, st.val)
    isconcretetype(from) || (from isa Union && all(isconcretetype, Base.uniontypes(from))) || return (from = from, value = st.val)
    return nothing
end

function split_case_note(ci::Core.CodeInfo, st::Expr, line::AbstractString)
    for (k, a) in enumerate(st.args[3:end]) # (an `invoke` has the code instance, and the function, before the arguments)
        info = narrowed_argument(ci, a)
        info === nothing && continue
        origin = info.value isa Core.SSAValue && info.value.id <= length(ci.code) ? string("`", first(string(ci.code[info.value.id]), 70), "`") : string(info.value)
        return string("The call `", abbreviate_types(line; width = 160), "` is one case of a call that was made for each of the types that its argument ", k, " can be: inference has that value (", origin, ") as `", info.from,
                      "`, which is not one type, so the call is made over the types that the program is known to have (the registered types, those that it makes, and those that are stored in a field of ",
                      "the type `Any`), and a case that has no method is the end of the path. Where the type of the value is known (a field that is declared with a type, a type parameter), that case does not come up.")
    end
    return nothing
end

function explain_codeinfo!(path::Vector{String}, notes::Vector{String}, ci::Core.CodeInfo, seen::Set; depth::Int = 0, kwargs...)
    depth > 40 && return false
    for allow_throwers in (false, true), (i, st) in enumerate(ci.code)
        T = ci.ssavaluetypes isa Vector ? ci.ssavaluetypes[i] : Any
        T === Union{} || continue
        st isa Expr && st.head in (:call, :invoke) || continue
        # (the calls that only throw, `_throw_boundserror_indices` of a check of the bounds, are the end of a path that
        # is not taken, as often as the cause: they are looked at last)
        allow_throwers || !thrower_call(ci, st) || continue
        if st.head === :invoke
            mi = method_instance(st.args[1])
            if mi !== nothing && mi.specTypes isa DataType && (mi in seen) == false
                push!(seen, mi)
                spec = mi.specTypes
                ft = spec.parameters[1]
                g = Base.issingletontype(ft) ? ft.instance : nothing
                args = Tuple{spec.parameters[2:end]...}
                line = string(mi.def isa Method ? mi.def.name : callee_name(ci, st.args[2]), "(", join(("::" * string(p) for p in spec.parameters[2:end]), ", "), ")")
                push!(path, line)
                split_note = split_case_note(ci, st, line)
                split_note === nothing || push!(notes, split_note)
                found = g !== nothing && isconcretetype(args) && explain_inference!(path, notes, g, args, seen; depth = depth + 1, kwargs...)
                if !found
                    callee = inferred_codeinfo(st.args[1])
                    found = callee !== nothing && explain_codeinfo!(path, notes, callee, seen; depth = depth + 1, kwargs...)
                end
                if !found
                    thrown = thrower_call(ci, st)
                    push!(notes, string("The call `", abbreviate_types(line; width = 160), "` always throws, as far as the compiler can tell (it ends in `throw`, or in a call that has no method).",
                                        thrown ? "" : string(
                                            " Inferred again on its own, with the types of its arguments and nothing else, no statement of it is `Union{}`, so what makes it so is what the compilation knows of the call: ",
                                            "an argument that is a constant (a type, a closure, an object that holds one), the slots of the types of the containers, or the objects that it knows by their fields. ",
                                            "`STATIC_RUNTIME_TRACE=1` writes what each pass did, and `STATIC_RUNTIME_SLOTS=0` compiles without the slots, which says whether they are what makes it so.")))
                end
                return true
            end
        else
            argtypes = [type_of_argument(ci, a) for a in st.args[2:end]]
            line = string(callee_name(ci, st.args[1]), "(", join(("::" * string(T) for T in argtypes), ", "), ")")
            callee = st.args[1]
            callee_builtin = callee_name(ci, callee) == "throw"
            callee_builtin && continue # (a `throw` is the end of a path that throws: the call before it is what is looked for)
            push!(path, line)
            for a in st.args[2:end]
                g = nonconst_global(ci, a)
                g === nothing || push!(notes, string("`", g.mod, ".", g.name, "` is a global variable that is not `const` and has no declared type, so its type is not known when compiling (it can ",
                                                     "hold any type when the program runs). Make it `const` (a `Ref` or a container in a `const` can still be changed), or give it a type: `",
                                                     g.name, "::T = ...`."))
            end
            abstract = [T for T in argtypes if !isconcretetype(T) && !(T isa Union && all(isconcretetype, Base.uniontypes(T)))]
            if !isempty(abstract)
                push!(notes, string("The call `", abbreviate_types(line; width = 160), "` has arguments whose types are not concrete (", join(unique(string.(abstract)), ", "),
                                    "). This is the last call that the compiler found to be `Union{}`, and it may only be where it showed: a call on an abstract type is dispatched over the types that the value can have, ",
                                    "and it gives `Union{}` if the compiler found no type with a method, or could not follow the dispatch in a program as large as this one. If that type comes from a field that is declared abstract, ",
                                    "a local variable that holds the concrete value, and is used in its place, gives the call a type that is known."))
            else
                push!(notes, string("The call `", abbreviate_types(line; width = 160), "` is the last in the program that the compiler found to be `Union{}`: it throws, or no method of it fits those argument types."))
            end
            return true
        end
    end
    return false
end

# Check that the entry point `f(types...)` infers to a concrete type, and say where it does not if it doesn't
function check_entry(@nospecialize(f), @nospecialize(types); kwargs...)
    tt = attempt(() -> Base.to_tuple_type(types))
    tt === nothing && return
    isconcretetype(tt) || return # (StaticCompiler says that)
    rt = attempt(() -> last(only(StaticCompiler.static_code_typed(f, tt; kwargs...))))
    rt === nothing && return
    isconcretetype(rt) && return
    path, notes = String[], String[]
    explain_inference!(path, notes, f, tt, Set(); kwargs...)
    throw(InferenceError(string(nameof(f), "(", join(("::" * string(T) for T in tt.parameters), ", "), ")"), rt, path, notes))
end

## Where inference is less precise than Julia's (`STATIC_RUNTIME_PRECISION=file`)
#
# For each method instance that a compilation inferred (not those of this package): the type that it returns, and the type that Julia infers for the same call (`code_typed_by_type`, with the methods of Base and
# the packages, and none of the types that the program is known to have). A line is written for those where ours is less precise: `bottom` (it only throws, and Julia's does not), `wider` (ours has Julia's type and
# more), or `other`. That ours is narrower is the slots, and is not a line. A compilation is only a few seconds longer for it, and it is not on unless it is asked for.
function write_precision_report(c::Compilation, path::AbstractString)
    seen = Set{Core.MethodInstance}()
    found = Tuple{Int, String, Any, Any}[]
    total = 0
    for (mi, owner) in c.inferred
        mi in seen && continue
        push!(seen, mi)
        mi.def isa Method && parentmodule(mi.def) !== (@__MODULE__) || continue
        ours = nothing
        isdefined(mi, :cache) || continue
        ci = @atomic mi.cache
        while true
            ci.owner === owner && ci.rettype !== nothing && (ours = CC.widenconst(ci.rettype); break)
            isdefined(ci, :next) || break
            ci = @atomic ci.next
        end
        ours === nothing && continue
        julia = attempt(() -> (r = Base.code_typed_by_type(mi.specTypes; optimize = false); length(r) == 1 ? last(only(r)) : nothing))
        julia === nothing && continue
        total += 1
        kind = ours === Union{} && julia !== Union{} ? 0 : (ours <: julia ? -1 : (julia <: ours ? 1 : 2))
        kind < 0 && continue
        sig = Base.unwrap_unionall(mi.specTypes)
        push!(found, (kind, string(mi.def.name, "(", join(("::" * string(p) for p in sig.parameters[2:end]), ", "), ")"), ours, julia))
    end
    sort!(found; by = r -> (r[1], r[2]))
    open(path, "a") do io
        println(io, "# ", total, " method instances compared; ", length(found), " less precise than Julia's")
        for (kind, name, ours, julia) in found
            println(io, ("bottom", "wider", "other")[kind + 1], "\t", name, "\t", ours, "\t", julia)
        end
    end
    return
end

## What the calls over the registered types were made over: the census, the flow of types, and the cost of splitting
#
# (for the traces `dispatch` and the variables `STATIC_RUNTIME_CENSUS*` and `STATIC_RUNTIME_FLOW`, and for `bench/dispatch.jl`: nothing of this changes what is compiled)

### Where the values of a call over the registered types come from (trace `dispatch`)
#
# For each argument that was closed to a union of the registered types and the universe: what defines the value in the code
# of the method that makes the call (an argument of the method, a call of a function, a read of a field or of a slot, a phi),
# and how many types it was made over. This is what a flow of types that was found for each call would replace those with
# (see "Principled candidates" in the notes): the census says which kinds of origins there are and how large the sets are.

function code_statements(@nospecialize(sv))
    sv isa CC.InferenceState && return sv.src.code
    sv isa CC.IRInterpretationState && return Any[sv.ir.stmts[i][:stmt] for i in 1:length(sv.ir.stmts)]
    return nothing
end

# what a call is called, for the census
function callee_name(@nospecialize(g))
    g isa GlobalRef && return string(g.name)
    g isa Core.MethodInstance && return string(g.def isa Method ? g.def.name : g)
    g isa Core.SSAValue || g isa Core.Argument || g isa Core.SlotNumber && return "a function that is a value"
    return g isa Function ? string(nameof(g)) : string(g)
end

const CENSUS_READS = ("getfield", "memoryrefget", "getindex", "unsafe_load", "memoryref", "arrayref")

# where the value `x` of the code of `sv` comes from: described by what defines it, followed through a pi, a copy and a
# variable that is assigned once, a few steps
function value_origin(@nospecialize(sv), @nospecialize(x), depth::Int = 0)
    x isa Core.Argument && return string("argument ", x.n - 1, " of the method")
    x isa Core.SSAValue || x isa Core.SlotNumber || return x isa GlobalRef ? string("the global ", x.name) : "a constant"
    code = code_statements(sv)
    code === nothing && return "code that is not at hand"
    if x isa Core.SlotNumber
        nargs = sv isa CC.InferenceState ? Int(sv.src.nargs) : 0
        defs = Any[st.args[2] for st in code if st isa Expr && st.head === :(=) && st.args[1] == x]
        isempty(defs) && return x.id <= nargs ? string("argument ", x.id - 1, " of the method") : "a variable with no assignment"
        length(defs) == 1 && depth < 3 && return value_origin(sv, defs[1], depth + 1)
        return string("a variable assigned in ", length(defs), " places")
    end
    stmt = x.id <= length(code) ? code[x.id] : nothing
    stmt === nothing && return "code that is not at hand"
    stmt isa Core.PhiNode && return "a phi"
    stmt isa Core.PiNode && return depth < 3 ? value_origin(sv, stmt.val, depth + 1) : "a pi"
    stmt isa Core.SSAValue || stmt isa Core.SlotNumber || stmt isa Core.Argument ? (return depth < 3 ? value_origin(sv, stmt, depth + 1) : "a copy") : nothing
    if stmt isa Expr
        if stmt.head === :call || stmt.head === :invoke
            name = callee_name(stmt.args[1])
            name in CENSUS_READS && return string("a read (", name, ")")
            name == "typeassert" && depth < 3 && return value_origin(sv, stmt.args[2], depth + 1)
            return string("the result of `", name, "`")
        end
        stmt.head === :static_parameter && return "a type parameter"
        stmt.head === :new && return "an object that is made here"
        return string("`", stmt.head, "`")
    end
    return stmt isa QuoteNode ? "a constant" : string(typeof(stmt))
end

# the methods that are being inferred, from the one that makes the call outwards (for the census: who reached it)
function census_chain(@nospecialize(sv))
    names = String[]
    while sv isa CC.InferenceState || sv isa CC.IRInterpretationState
        mi = sv isa CC.InferenceState ? sv.linfo : sv.mi
        push!(names, mi isa Core.MethodInstance && mi.def isa Method ? string(mi.def.name) : string(mi))
        length(names) >= 40 && break
        sv = CC.frame_parent(sv)
    end
    return join(names, " < ")
end

function note_census!(c::Compilation, @nospecialize(sv), original, closed::CC.ArgInfo)
    fargs = closed.fargs
    caller = sv isa CC.InferenceState ? sv.linfo : sv isa CC.IRInterpretationState ? sv.mi : nothing
    f = closed.argtypes[1]
    callee = CC.widenconst(f)
    callee = callee isa DataType && isdefined(callee, :instance) ? (callee.instance isa Union{Function, Module, DataType} ? nameof(callee.instance) : nameof(callee)) : callee # (a function that is a value of a type of its own: `Base.BottomRF`)
    for i in 2:length(original)
        original[i] isa Core.TypeofVararg && continue
        T0 = CC.widenconst(original[i])
        T1 = CC.widenconst(closed.argtypes[i])
        T0 === T1 && continue
        origin = fargs === nothing || i > length(fargs) ? "not known" : value_origin(sv, fargs[i])
        param = fargs === nothing || i > length(fargs) || caller === nothing ? nothing : argument_param(sv, fargs[i])
        push!(c.dispatch.census, (caller = caller, callee = callee, arg = i - 1, from = T0, ncand = Base.unionlen(T1), origin = origin, param = param, candidates = T1))
        # (`STATIC_RUNTIME_CENSUS=file` appends a line for each, to count them over many compilations: the test suite)
        path = current_trace().census
        isempty(path) || open(io -> println(io, origin, "\t", callee, "\t", T0, "\t", Base.unionlen(T1), "\t", caller, "\t", census_chain(sv)), path, "a")
    end
    return
end

# what the flow of types says of a call of the census: `(status, types it found, how many of them the call was not made over)`;
# the status is `:none` (the value is not one of an argument of the method), `:unknown` (what the callers give it is not known)
# or `:known`
function census_flow(c::Compilation, e)
    e.param === nothing && return (:none, 0, 0)
    traced = trace_param(c, e.caller, e.param)
    traced isa Symbol && return (traced, 0, 0) # (`:nocallers`: no call of the method was seen; `:abstract`: a caller gives it a type that is not concrete)
    candidates = Set{Any}(Base.uniontypes(e.candidates))
    return (:known, length(traced), count(t -> !(t in candidates), traced))
end

# The types that can be an `Any` in the program, found from what it does (the stage 2 of the notes "Principled candidates"): those
# that are stored in a slot of a container or a field of abstract elements (the slots that slots.jl knows), those that calls give to
# an argument that a method declares abstract (the types of the arguments of the calls, `record_flow_arguments!`), and the types of
# the program's own (the universe). It is compared with what calls on an `Any` are made over (the registered types and the
# universe) with `STATIC_RUNTIME_CENSUS_SETS=file`: what the program widens that the lists do not have, and what the lists have that
# it never widens.
function widened_types(c::Compilation)
    out = Set{Any}()
    function add(@nospecialize(T))
        for t in Base.uniontypes(CC.widenconst(T))
            t isa DataType && isconcretetype(t) && push!(out, t)
        end
    end
    for (key, T) in c.slots.types
        # (what an exception holds is for the code that reports it: `BoundsError.a` has the array that was indexed)
        key[2] isa Type && key[2] <: Exception && continue
        add(T)
    end
    for ((mi, n), given) in c.dispatch.flow_calls
        mi isa Core.MethodInstance || continue
        sig = Base.unwrap_unionall(mi.specTypes)
        (sig isa DataType && n <= length(sig.parameters)) || continue
        p = sig.parameters[n]
        (p isa Type && !isconcretetype(p)) || continue # (an argument that the method declares abstract)
        for T in given
            add(T)
        end
    end
    return out
end

function write_candidate_sets(c::Compilation, pass::Int)
    path = current_trace().census_sets
    isempty(path) && return
    current = Set{Any}(Base.uniontypes(something(registered_union(c, Any), Union{})))
    for t in c.slots.universe
        push!(current, t)
    end
    widened = widened_types(c)
    for t in c.slots.universe
        push!(widened, t)
    end
    text(S) = join(sort!(String[string(t) for t in S]), " ; ")
    open(path, "a") do io
        println(io, "PASS\t", pass, "\tcurrent ", length(current), "\twidened ", length(widened), "\twidened-only ", length(setdiff(widened, current)), "\tcurrent-only ", length(setdiff(current, widened)))
        println(io, "WIDENED_ONLY\t", text(setdiff(widened, current)))
        println(io, "CURRENT_ONLY\t", text(setdiff(current, widened)))
    end
    return
end

# the census of a pass, written to the standard error with the trace `dispatch` (the calls in groups of the same function,
# type and origin), and, with `STATIC_RUNTIME_CENSUS_FLOW=file`, a line for each call with what the flow of types found
function trace_census(c::Compilation, pass::Int)
    write_candidate_sets(c, pass)
    census = c.dispatch.census
    flows = [census_flow(c, e) for e in census]
    if !isempty(current_trace().census_flow)
        open(current_trace().census_flow, "a") do io
            for (e, f) in zip(census, flows)
                println(io, f[1], "\t", e.ncand, "\t", f[2], "\t", f[3], "\t", e.callee, "\t", e.origin)
            end
        end
    end
    trace_dispatch_on() || return
    isempty(census) && return trace("pass ", pass, ": no call was made over the registered types")
    groups = Dict{Tuple{Any, Any, Int, String}, Vector{Int}}()
    for e in census
        push!(get!(Vector{Int}, groups, (e.callee, e.from, e.arg, e.origin)), e.ncand)
    end
    trace("pass ", pass, ": ", length(census), " argument", length(census) == 1 ? "" : "s", " closed to registered types, in ", length(groups), " kinds of call")
    for (k, ns) in sort!(collect(groups); by = kv -> -length(kv[2]))
        callee, from, arg, origin = k
        trace("  ", length(ns), " x ", callee, "(arg ", arg, "::", from, ") from ", origin, "; over ", minimum(ns) == maximum(ns) ? minimum(ns) : string(minimum(ns), " to ", maximum(ns)), " types")
    end
    known = [(e, f) for (e, f) in zip(census, flows) if f[1] === :known]
    nunknown = count(f -> f[1] === :nocallers || f[1] === :abstract, flows)
    trace("  flow of types: ", length(known), " of the arguments of methods found (", nunknown, " not known); over ", sum(e.ncand for (e, f) in known; init = 0),
          " types by the call, ", sum(f[2] for (e, f) in known; init = 0), " by the flow; ", sum(f[3] for (e, f) in known; init = 0), " found that the call was not made over")
    return
end

### The flow of types through the arguments of methods (`STATIC_RUNTIME_FLOW`, a shadow of what dispatch is made over)
#
# For each call of each method that is optimized: the type that it gives each argument of the method that it calls, or, if
# the argument is one of its own, which. From those, what an argument of a method can be is what its callers give it, and
# what the callers' arguments can be when they are passed on: `trace_param`. This does not change what is compiled: the
# census (above) compares it with what the call was made over, to see how much narrower it is, and whether it is ever not
# among them.

# the methods that a call can be to, as `(method instance, the types that the call gives it)`: one for a call that inference
# found one method for, one for each case of a call that is split over a union, and each of the methods of a call that
# has several
function flow_callees(info)
    out = Tuple{Core.MethodInstance, Any}[]
    matches = Core.MethodMatch[]
    if info isa CC.MethodMatchInfo
        append!(matches, info.results.matches)
    elseif info isa CC.UnionSplitInfo
        for split in info.split
            split isa CC.MethodMatchInfo && append!(matches, split.results.matches)
        end
    end
    for m in matches
        callee = CC.specialize_method(m)
        callee isa Core.MethodInstance && push!(out, (callee, m.spec_types))
    end
    return out
end

function record_flow_arguments!(facts, ir::CC.IRCode, mi::Core.MethodInstance)
    for pc in 1:length(ir.stmts)
        st = ir.stmts[pc][:stmt]
        st isa Expr || continue
        callees = Tuple{Core.MethodInstance, Any}[]
        first_arg = 0
        if st.head === :invoke
            target = st.args[1]
            callee = target isa Core.CodeInstance ? target.def : target
            callee isa Core.MethodInstance && push!(callees, (callee, nothing))
            first_arg = 2
        elseif st.head === :call
            callees = flow_callees(ir.stmts[pc][:info])
            first_arg = 1
        end
        for (callee, spec) in callees
            sig = Base.unwrap_unionall(callee.specTypes)
            sig isa DataType || continue
            nargs = length(st.args) - first_arg + 1
            nargs == length(sig.parameters) || continue
            for n in 2:nargs
                a = st.args[first_arg + n - 1]
                k = argument_index(ir, a)
                if k !== nothing
                    push!(facts, ((:flowpass, (callee, n), nothing), (mi, k)))
                else
                    T = CC.widenconst(CC.argextype(a, ir))
                    # (a call split over the cases of a union gives the callee of each the type of its case)
                    if spec isa DataType && n <= length(spec.parameters) && spec.parameters[n] isa Type && isconcretetype(spec.parameters[n])
                        T = spec.parameters[n]
                    end
                    push!(facts, ((:flowarg, (callee, n), nothing), T))
                end
            end
        end
    end
    return
end

# The number of the argument of the method of `sv` that the value `x` is (what is passed on unchanged: a copy, a `π`, a
# `typeassert`), or `nothing`
function argument_param(@nospecialize(sv), @nospecialize(x), depth::Int = 0)
    depth > 4 && return nothing
    x isa Core.Argument && return x.n
    code = code_statements(sv)
    code === nothing && return nothing
    if x isa Core.SlotNumber
        nargs = sv isa CC.InferenceState ? Int(sv.src.nargs) : 0
        defs = Any[st.args[2] for st in code if st isa Expr && st.head === :(=) && st.args[1] == x]
        isempty(defs) && return x.id <= nargs ? x.id : nothing
        return length(defs) == 1 ? argument_param(sv, defs[1], depth + 1) : nothing
    end
    x isa Core.SSAValue && x.id <= length(code) || return nothing
    st = code[x.id]
    st isa Core.PiNode && return argument_param(sv, st.val, depth + 1)
    (st isa Core.SSAValue || st isa Core.SlotNumber || st isa Core.Argument) && return argument_param(sv, st, depth + 1)
    if st isa Expr && (st.head === :call) && length(st.args) == 3 && callee_name(st.args[1]) == "typeassert"
        return argument_param(sv, st.args[2], depth + 1)
    end
    return nothing
end

# What the argument `k` of the method `mi` can be, from what its callers give it, as the concrete types, or `nothing` if
# it is not known: the method has no caller that was seen (an entry point, a call that is not known) or one gives it a type
# that is not concrete
function trace_param(c::Compilation, mi, k::Int, seen::Set{Any} = Set{Any}())
    key = (mi, k)
    key in seen && return Set{Any}() # (a cycle: what is passed around adds nothing)
    push!(seen, key)
    given = get(c.dispatch.flow_calls, key, nothing)
    passes = get(c.dispatch.flow_passes, key, nothing)
    (given === nothing && passes === nothing) && return :nocallers
    found = Set{Any}()
    if given !== nothing
        for T in given
            T = CC.widenconst(T)
            for t in Base.uniontypes(T)
                (t isa DataType && isconcretetype(t)) || return :abstract
                push!(found, t)
            end
        end
    end
    if passes !== nothing
        for (pmi, pk) in passes
            r = trace_param(c, pmi, pk, seen)
            r isa Symbol && return r
            union!(found, r)
        end
    end
    return found
end
# What the splitting of calls cost, for measuring (see `bench/dispatch.jl`): for each call that was split, the types that it had, and the number of cases that it was split in (the product of the numbers of
# types of its arguments), kept in the compilation (`DispatchState.splits`, found in `LAST_COMPILATION[].dispatch`).
function note_dispatch_split!(c::Compilation, @nospecialize(f), original, argtypes, registered::Bool)
    key = (f, Tuple(T isa Core.TypeofVararg ? T : CC.widenconst(T) for T in original[2:end]))
    cases = 1
    for a in argtypes[2:end]
        a isa Core.TypeofVararg && continue
        T = CC.widenconst(a)
        cases *= T isa Union ? length(Base.uniontypes(T)) : 1
    end
    old = get(c.dispatch.splits, key, (visits = 0, cases = cases, registered = registered))
    c.dispatch.splits[key] = (visits = old.visits + 1, cases = cases, registered = registered)
    return
end

