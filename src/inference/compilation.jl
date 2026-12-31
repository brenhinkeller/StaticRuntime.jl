const CC = Base.Compiler # (the compiler's own functions, which inference is extended with)

# The state of a compilation.
#
# A compilation is made in passes (passes.jl): each infers the program with what the passes before found, and finds more,
# until that settles. All of it is one value, a `Compilation`, made when the compilation starts and gone when it ends:
# nothing of it is left for the next compilation, and compilations share nothing but what is registered (registry.jl).
#
# The compiler's hooks are given the interpreter, not the compilation, so the running compilation is kept where they can
# find it: `compilation()`, set for the extent of `with_compilation` (compilations run one at a time, under a lock). It is
# not a `ScopedValue`: a scope belongs to a task, the compiling task is the root task, and the root task is a constant
# that programs refer to (`Base.roottask`), so the compilation would be copied into the binary as part of its constants.
#
# A compilation holds its `Settings` (from the environment, fixed for all passes), a copy of what is `Registered`, and the
# state of each concern (`ClosureState`, `BoxState`, `SlotState`, `ObjectState`, `DispatchState`): what the pass before
# found, which this pass is inferred with, and what this pass finds, which `begin_pass!` hands to the next.
#
# Inference results are cached per compilation (`cache_key`, `Compilation.id`), and passes reuse what is still right
# (passes.jl).

## Settings

# the limits that a compilation has unless it is given others (the keywords `split_limit`, `dispatch_limit` and `slot_limit` of `compile_executable` and the other entry points)
const DEFAULT_SPLIT_LIMIT = 64    # the most calls that one call on abstract types is split into (see dispatch.jl)
const DEFAULT_DISPATCH_LIMIT = 16 # the most subtypes of an abstract type that a call is made over without being asked
const DEFAULT_SLOT_LIMIT = 64     # the most types that a slot holds before it is given up

# What `vector_math` is for a compilation: for all the functions that have a polynomial, for none, or for those whose names are in the tuple (`vector_math = :auto` on a target that some of them are no faster on)
const VectorMath = Union{Bool, Tuple{Vararg{Symbol}}}
vector_math_selected(vector_math::Bool, @nospecialize(f)) = vector_math
vector_math_selected(vector_math::Tuple{Vararg{Symbol}}, @nospecialize(f)) = f isa Function && nameof(f) in vector_math

# What `optimize` comes to (see `optimize_stages`): the optimizer of LLVM after the link (`llvm`, and `level`, its pipeline: `:O2` or `:O3`), the one of WebAssembly (`wasm`), and the options that change the results (`numerics`)
const Stages = NamedTuple{(:llvm, :wasm, :level, :numerics), Tuple{Bool, Bool, Symbol, Bool}}

"""
    Settings

The options of a compilation as they are for its target (`resolve_options` makes them of a `CompilationOptions`, where `:auto` is left to the compiler), and what the environment (`STATIC_RUNTIME_...`, for debugging and the
tests) says when it starts. All of them are in the hash that keys the cache of inference (`cache_key`), the link step's too: that the passes look at only some of them is not known to be all, since the link
runs in each pass and what it rejects (`allow`) changes the slots that the next pass is inferred with. One of which it is shown that it can't change what is inferred can be left out of the hash then.
"""
struct Settings
    strict::Bool
    slots::Symbol                   # slot types: `:on`, `:observe` (found, not used) or `:off` (`STATIC_RUNTIME_SLOTS` = 1, observe, 0)
    slots_fallback::Bool            # a compilation that fails with slot types is made again without (`STATIC_RUNTIME_SLOTS_FALLBACK=0`: not)
    universe::Bool                  # calls over `Any` are also made over the types the program makes (`STATIC_RUNTIME_UNIVERSE=0`: not)
    check_types::Bool               # reads of slots with types are checked (on when `strict`; `STATIC_RUNTIME_CHECK_TYPES`)
    filter_by_methods::Bool         # split only over types that some method fits (`STATIC_RUNTIME_METHOD_FILTER=0`: not)
    precise_nospecializeinfer::Bool # `@nospecializeinfer` is cleared while compiling (`STATIC_RUNTIME_NOSPECIALIZEINFER=0`: not)
    why::Bool                       # `STATIC_RUNTIME_SLOTS_WHY`: say why each slot is given up
    blind::Vector{String}           # (to test the checks) `STATIC_RUNTIME_SLOTS_BLIND=String,Int`: miss the stores of these types
    split_limit::Int
    dispatch_limit::Int
    slot_limit::Int
    objects::Bool                   # constant objects are known one by one (objects.jl; `STATIC_RUNTIME_OBJECTS=0`: not)
    reuse::Bool                     # passes reuse what is still right (passes.jl; `STATIC_RUNTIME_REUSE=0`: not)
    replace_libs::Bool              # `libraries = :replace`: the functions of libraries that have a replacement in Julia are replaced by it
    regexes::Vector{Tuple{String, UInt32}} # `regexes`: the patterns of the `Regex`es that the program makes when it runs, which `libraries = :replace` makes a program for (the others are those that are constants of the program)
    nthreads::Int                   # `nthreads` of `compile_executable`: 0 (tasks run to their end on one stack) or 1 (tasks have stacks of their own: see overrides/tasks.jl)
    wide_rng::Bool                  # `wide_rng` of `compile_executable`: `rand()` is made of eight lanes (overrides/wide_rng.jl)
    vector_math::VectorMath         # `vector_math` of `compile_executable`: `exp` is made of the polynomial that vectorizes (overrides/vector_math.jl): of all the functions that have one, or of those that are named
    reassoc::Bool                   # `reassoc` of `compile_executable`: the operations of the author's code may be reordered (marked before the first optimization: see `optimize!` in llvm.jl)
    libraries::Symbol               # `libraries`, as it is for the target: `:system`, `:bundle` or `:error` (`:replace` is `replace_libs`, with what the rest is)
    stages::Stages                  # `optimize`: what is optimized after the link (see `optimize_stages`)
    through_ir::Bool                # the program is made into code by a C compiler, from IR (`llvm_to_clang`, or the target has no code generator in Julia's LLVM)
    ffp_contract::Bool              # `ffp_contract` of `compile_executable`: the multiplications and additions of the author's code may be fused
    align_loops::Int                # `align_loops` of `compile_executable`: the bytes that the innermost loops are aligned to (0: not)
    allow::Tuple{Vararg{String}}    # `allow_unsafe`, as the names of the runtime functions that the program may call (and `strict`, as it is not)
end

function Settings(; strict::Bool = true, replace_libs::Bool = false,
                  split_limit::Int = DEFAULT_SPLIT_LIMIT, dispatch_limit::Int = DEFAULT_DISPATCH_LIMIT, slot_limit::Int = DEFAULT_SLOT_LIMIT,
                  regexes::Vector{Tuple{String, UInt32}} = Tuple{String, UInt32}[], nthreads::Int = 0,
                  wide_rng::Bool = false, vector_math::VectorMath = false, reassoc::Bool = false,
                  libraries::Symbol = :system, stages::Stages = (llvm = false, wasm = false, level = :O2, numerics = false),
                  through_ir::Bool = false, ffp_contract::Bool = false, align_loops::Int = 0, allow::Tuple{Vararg{String}} = ())
    mode = get(ENV, "STATIC_RUNTIME_SLOTS", "on")
    check = get(ENV, "STATIC_RUNTIME_CHECK_TYPES", "")
    return Settings(strict,
                    mode == "0" ? :off : mode == "observe" ? :observe : :on,
                    get(ENV, "STATIC_RUNTIME_SLOTS_FALLBACK", "1") != "0",
                    get(ENV, "STATIC_RUNTIME_UNIVERSE", "1") != "0",
                    isempty(check) ? strict : check != "0", # (on when the compilation is `strict`, and `1` or `0` say it for either)
                    get(ENV, "STATIC_RUNTIME_METHOD_FILTER", "1") != "0",
                    get(ENV, "STATIC_RUNTIME_NOSPECIALIZEINFER", "1") != "0",
                    haskey(ENV, "STATIC_RUNTIME_SLOTS_WHY"),
                    String[s for s in split(get(ENV, "STATIC_RUNTIME_SLOTS_BLIND", ""), ',') if !isempty(s)],
                    split_limit, dispatch_limit, slot_limit,
                    get(ENV, "STATIC_RUNTIME_OBJECTS", "1") != "0",
                    get(ENV, "STATIC_RUNTIME_REUSE", "1") != "0",
                    replace_libs, regexes, nthreads, wide_rng, vector_math, reassoc,
                    libraries, stages, through_ir, ffp_contract, align_loops, allow)
end

# (`hash` of a struct that has a `Vector` is not that of what is in it)
Base.hash(s::Settings, h::UInt) = foldl((h, name) -> hash(getfield(s, name), h), fieldnames(Settings); init = h)

## Tracing
#
# `STATIC_RUNTIME_TRACE=1` writes what each pass found and spent its time on to the standard error. Other values add:
# - `methoderrors`: calls with no method for the types that reach them (mostly on paths union splitting leaves untaken);
# - `embed`: why each object that can not be copied into the binary can not, with its path from a constant;
# - `ir:<text>`: the optimized code of each method whose `MethodInstance` text contains `<text>`;
# - `dispatch`: for each call that is made over the registered types and the universe (an argument of the type `Any` or another
#   that can't be listed), where the value comes from and how many types it was made over (`census`, dispatch.jl).
# The census of the calls that are made over registered types (dispatch.jl) is asked for by its own variables, which name a file that a line is appended to for each call or pass:
# `STATIC_RUNTIME_CENSUS` (the calls), `STATIC_RUNTIME_CENSUS_FLOW` (the calls, with what the flow of types found), `STATIC_RUNTIME_CENSUS_SETS` (the candidates of each pass), and `STATIC_RUNTIME_FLOW`
# (the flow of types, which is looked at only with the census). `STATIC_RUNTIME_PRECISION=file` writes, when a compilation ends, the method instances whose inferred type is less precise than what Julia infers
# for the same call (`write_precision_report`, diagnostics.jl): where to look when a program does not compile for the type of something that Julia knows.
# They are all read once per compilation (`Trace`; not part of the `Settings`, since they do not change what is compiled): they are asked of each call that is inferred.
struct Trace
    on::Bool
    methoderrors::Bool
    ir::String # (`""`: none)
    dispatch::Bool
    census::String      # (`""`: none)
    census_flow::String
    census_sets::String
    flow::Bool
    precision::String   # (`""`: none) the file that the report of where inference is less precise than Julia's is written to when a compilation ends (`write_precision_report`)
    times::Bool         # (`STATIC_RUNTIME_TRACE=times`) the time of each kind of work, written when a compilation ends (`report_times`)
end
function Trace(v::AbstractString = get(ENV, "STATIC_RUNTIME_TRACE", "0"))
    on = !(v == "0" || v == "times" || v == "objects" || isempty(v))
    return Trace(on, v == "methoderrors", startswith(v, "ir:") ? String(v[4:end]) : "", v == "dispatch",
                 get(ENV, "STATIC_RUNTIME_CENSUS", ""), get(ENV, "STATIC_RUNTIME_CENSUS_FLOW", ""), get(ENV, "STATIC_RUNTIME_CENSUS_SETS", ""), haskey(ENV, "STATIC_RUNTIME_FLOW"), get(ENV, "STATIC_RUNTIME_PRECISION", ""),
                 v == "times" || on)
end
# (that of the running compilation, or of the environment outside of one: the runtime's linker is also used alone)
current_trace() = (c = current_compilation(); c === nothing ? Trace() : c.trace)
trace_on() = current_trace().on
trace_dispatch_on() = current_trace().dispatch
# whether the calls over registered types are noted (each call, and each pass: with the census of the sets of candidates too)
census_on() = (t = current_trace(); t.dispatch || !isempty(t.census) || !isempty(t.census_flow))
function census_pass_on()
    t = current_trace()
    t.dispatch || !isempty(t.census) || !isempty(t.census_flow) || !isempty(t.census_sets)
end
flow_shadow_on() = current_trace().flow
trace(args...) = (println(stderr, "[static-runtime] ", args...); nothing)
times_on() = current_trace().times

# The time that a kind of work took, kept in the compilation that is running (`report_times` says them when it ends). Work that is made outside of a compilation is not kept.
function add_time!(phase::Symbol, elapsed::Float64)
    c = current_compilation()
    c === nothing && return nothing
    seconds, n = get(c.times, phase, (0.0, 0))
    c.times[phase] = (seconds + elapsed, n + 1)
    return nothing
end
note_time!(phase::Symbol, started::Float64) = add_time!(phase, time() - started)


## The state of each concern
#
# Each concern keeps what the pass before found (what this pass is inferred with, and so part of its key) and what this
# pass finds (cleared by `begin_pass!`). Fields marked "compilation" keep their contents across passes.

const BoxKey = Tuple{Any, Union{Int, Symbol}} # (method specialization, box number) or (closure type, field name)

"Functions that unknown calls are made over (closures.jl), the types that the program has by kind (callbacks, and the kinds of `call_over_noted`: noted.jl), listeners, and `@cfunction`s (cfunctions.jl)."
Base.@kwdef mutable struct ClosureState
    functions::Vector{Type} = Type[]                                  # the candidate function types of unknown calls
    pruned::Dict{Symbol, Vector{Any}} = Dict{Symbol, Vector{Any}}()     # (compilation) function => the types that a call of it over the registered types is not made over, because the code for one of them can not be compiled (`prune_unviable!`, dispatch.jl)
    noted::Dict{Any, Vector{Type}} = Dict{Any, Vector{Type}}()          # the types that the program has, by kind: callbacks (the kind is the type of the value that they are called with, see `note_callback`) and the kinds of `call_over_noted` (a `Symbol`, see noted.jl). Registered, and found by the passes
    listener_objects::Dict{Any, Tuple} = Dict{Any, Tuple}()             # value type => the listeners that code compares with
    listener_types::Set{Any} = Set{Any}()                             # the types of all listeners found
    listeners_complete::Bool = true                                   # the scan of the constants found them all
    all_listeners::Tuple = ()                                         # all compared listeners, of any value type (`()` if too many)
    found_listeners::Dict{Any, Vector{Any}} = Dict{Any, Vector{Any}}()  # (compilation) the listeners of the constants, by value type
    found_listener_ids::Set{Tuple{Any, UInt}} = Set{Tuple{Any, UInt}}() # (compilation)
    listener_holders::IdDict{Any, Bool} = IdDict{Any, Bool}()           # (compilation) `holds_listeners` of each type
    cfunction_roots::Vector{Runtime.CFunctionRoot} = Runtime.CFunctionRoot[] # the `@cfunction`s, and the functions that they call:
    cfunction_functions::Vector{Any} = Any[]
    # found in this pass
    seen_functions::Vector{Type} = Type[]
    seen_functions_set::Set{Type} = Set{Type}()
    seen_noted::Vector{Tuple{Any, Type}} = Tuple{Any, Type}[]           # found in this pass: (kind, type)
    asked_noted::Set{Symbol} = Set{Symbol}()                          # the kinds that a `call_over_noted` of this pass was made for
    seen_cfunctions::Vector{Tuple{DataType, Vector{DataType}, DataType, Any}} = Tuple{DataType, Vector{DataType}, DataType, Any}[] # (function type, argument types, result type, function)
    dispatch_requested::Bool = false                                  # an unknown call was seen
    union_used::Bool = false                                          # a call was made over the candidates
    callback_call_requested::Bool = false
    box_function_seen::Bool = false                                   # a constant's `Core.Box` holds a function (its type is not known from reads)
    sink::Any = nothing                                               # the `InferenceFindings` of the code being optimized
    optimized::Int = 0                                                # (trace) methods optimized in this pass
    optimized_unique::Set{Any} = Set{Any}()
    slowest::Vector{Tuple{Float64, Any, Int}} = Tuple{Float64, Any, Int}[] # (trace) (seconds, method, statements) of the slowest to optimize
end
function begin_pass!(cl::ClosureState)
    empty!(cl.seen_functions); empty!(cl.seen_functions_set); empty!(cl.seen_cfunctions); empty!(cl.seen_noted); empty!(cl.asked_noted)
    cl.dispatch_requested = cl.union_used = cl.callback_call_requested = cl.box_function_seen = false
    cl.optimized = 0
    empty!(cl.optimized_unique)
    empty!(cl.slowest)
    return cl
end

"The types of what the boxes of closures hold (boxes.jl)."
Base.@kwdef mutable struct BoxState
    types::Dict{BoxKey, Any} = Dict{BoxKey, Any}()
    gave_up::Set{BoxKey} = Set{BoxKey}()                              # boxes whose type is not known: they stay `Core.Box`
    seen::Dict{BoxKey, Any} = Dict{BoxKey, Any}()                       # found in this pass
    slot_numbers::Dict{Any, Dict{Int, Int}} = Dict{Any, Dict{Int, Int}}() # (compilation) box number of each slot of a method's code
end
begin_pass!(bx::BoxState) = (empty!(bx.seen); bx)

"The types held by slots of abstract types (slots.jl), and the universe of types that the program makes."
Base.@kwdef mutable struct SlotState
    mode::Symbol                                                      # from the settings; made `:off` if the types do not settle
    fell_back::Bool = false                                           # the compilation was made again without slot types
    narrowed::Int = 0                                                 # passes made again without the slot types a failure read (passes.jl)
    passes::Int = 0                                                   # the passes in which the slot types changed (`analyze_slots!`): beyond `SLOT_PASS_LIMIT` they are given up, and the compilation is made without them
    types::Dict{SlotKey, Any} = Dict{SlotKey, Any}()                    # what reads of each slot are given in this pass
    open::Set{SlotKey} = Set{SlotKey}()                               # slots given up: reads are `Any`
    universe::Set{Any} = Set{Any}()                                   # the types that a call over `Any` is made over
    universe_extras::Dict{Any, Vector{Any}} = Dict{Any, Vector{Any}}()  # (the subtypes of a type among them, once asked)
    thrown::Set{Any} = Set{Any}()                                     # the types of the exceptions that the code throws: what a `catch e` is made over
    type_slots::Bool = false                                          # some of `types` are slots of types (`Vector{Type}`)
    type_values::Vector{Any} = Any[]                                  # the types that slots of types hold
    holds_types::Dict{SlotKey, Bool} = Dict{SlotKey, Bool}()            # (whether each slot holds types, once asked)
    # found in this pass
    seen::Dict{SlotKey, Any} = Dict{SlotKey, Any}()                     # the union of what was stored in each slot
    seen_members::Dict{SlotKey, Vector{Any}} = Dict{SlotKey, Vector{Any}}() # stored types not yet in `seen` (see `note_slot_store!`)
    seen_unknown::Set{SlotKey} = Set{SlotKey}()                       # slots that something of an unknown type was stored in
    universe_seen::Set{Any} = Set{Any}()                              # the types of the values that the program makes, found in this pass: those that are not in `universe` are added to it when the pass ends, and that is a change (`analyze_slots!`)
    thrown_seen::Set{Any} = Set{Any}()                                # the types of the exceptions that the code throws, found in this pass: those that are not in `thrown` are added to it when the pass ends (what a `catch e` is made over)
    catch_seen::Bool = false                                          # a caught exception is the argument of a call that is made over what is thrown
    caught_vars::IdDict{Any, Any} = IdDict{Any, Any}()                  # for the code of a method: the slots and statements that hold a caught exception (see `is_caught_exception`)
    stored_by_slot::Dict{SlotKey, Set{Any}} = Dict{SlotKey, Set{Any}}() # (see `note_stored_type!`)
    raw_store_types::Set{Any} = Set{Any}()                            # declared types that a store through a pointer writes
    scan_truncated::Bool = false                                      # a constant was too large to scan
    scan_cache::IdDict{Any, Vector{Tuple{SlotKey, Any}}} = IdDict{Any, Vector{Tuple{SlotKey, Any}}}() # what each constant holds
    # while the facts of a method are recorded (see `record_slot_facts!`)
    facts_sink::Union{Nothing, Vector{Tuple{SlotKey, Any}}} = nothing   # `nothing`: the stores are applied to the slots; a vector: they are kept in it, as the facts of the method that is being recorded
    fact_mi::Any = nothing                                            # the method instance that the facts are of: a store of one of its arguments is a fact of it (`:argstore`), for what its callers give it
    current_result::Any = nothing                                     # the `InferenceResult` being optimized
    # how types flow into slots through method arguments (see `resolve_argument_stores!`), keyed by (method instance, argument)
    argstores::Dict{Any, Set{Any}} = Dict{Any, Set{Any}}()              # => the slots it is stored in
    argpasses::Dict{Any, Set{Any}} = Dict{Any, Set{Any}}()              # => the (method instance, argument)s that pass theirs to it
    callargs::Dict{Any, Vector{Any}} = Dict{Any, Vector{Any}}()         # => the types that calls give it
    # for `STATIC_RUNTIME_SLOTS_WHY`
    unknown_stores::Dict{SlotKey, Vector{String}} = Dict{SlotKey, Vector{String}}() # for each slot, up to six of the stores of a type that is not known, as text (`note_slot_store!`)
    unknown_census::Vector{Tuple{SlotKey, Bool, String}} = Tuple{SlotKey, Bool, String}[] # each store of a type that is not known that was found in the code of any method: the slot, whether the value is an argument of the method, and where
    open_reason::Dict{SlotKey, String} = Dict{SlotKey, String}()        # for each slot in `open`, why it was given up: the first reason, with the pass (`note_open_reason!`)
    unknown_reason::Dict{SlotKey, String} = Dict{SlotKey, String}()     # for each slot in `seen_unknown` that it is not a store of a type that is not known that put there, in this pass: more types than a slot holds, or a store through a pointer
    store_context::Any = nothing                                      # where the store that is being noted is: the method, the statement and its code, or a text; made into text only for the stores that are reported (`context_text`)
    store_operand::Any = nothing                                      # the value that the store writes, as its statement has it (a `Core.Argument` is an argument of the method: see `unknown_census`)
end
SlotState(mode::Symbol) = SlotState(; mode)
function begin_pass!(s::SlotState)
    empty!(s.seen); empty!(s.seen_members); empty!(s.seen_unknown); empty!(s.unknown_reason); empty!(s.universe_seen); empty!(s.thrown_seen); empty!(s.caught_vars); empty!(s.stored_by_slot)
    empty!(s.raw_store_types)
    s.scan_truncated = false
    empty!(s.argstores); empty!(s.argpasses); empty!(s.callargs); empty!(s.unknown_stores)
    return s
end

"An object, compared and hashed by identity."
struct ObjRef
    x::Any
end
Base.:(==)(a::ObjRef, b::ObjRef) = a.x === b.x
Base.hash(a::ObjRef, h::UInt) = hash(objectid(a.x), h)

"What is known of the objects that are constants of the program (objects.jl and object_calls.jl)."
Base.@kwdef mutable struct ObjectState
    ready::Bool = false                                               # the facts of a pass before are there
    wanted::Bool = false                                              # a read in this pass could have been known with them
    once_wanted::Bool = false                                         # (compilation) `wanted` in some pass
    folds::Int = 0                                                    # (trace) reads known in this pass
    # the fields that code writes: (type, name), (type, :*) for any field, (nothing, name) for that field of any type
    written::Set{Tuple{Any, Symbol}} = Set{Tuple{Any, Symbol}}()
    written_any::Bool = false
    use_written::Set{Tuple{Any, Symbol}} = Set{Tuple{Any, Symbol}}()    # (those of the pass before)
    # what inference asked of the facts, and so depends on (see `objects_hash`)
    asked_written::Set{Tuple{Any, Symbol}} = Set{Tuple{Any, Symbol}}()  # (compilation)
    asked_fields::Set{Tuple{ObjRef, Symbol}} = Set{Tuple{ObjRef, Symbol}}() # (compilation)
    # what is stored in fields of objects (see "Stores in objects" in objects.jl)
    stores::Dict{Tuple{ObjRef, Symbol}, Any} = Dict{Tuple{ObjRef, Symbol}, Any}()       # (object, field) => stored types
    unattributed::Dict{Tuple{Any, Symbol}, Any} = Dict{Tuple{Any, Symbol}, Any}()       # (type, field) => stored in an unknown object
    unknown::Set{Any} = Set{Any}()                                    # fields that something of an unknown type was stored in
    use_stores::Dict{Tuple{ObjRef, Symbol}, Any} = Dict{Tuple{ObjRef, Symbol}, Any}()
    use_unattributed::Dict{Tuple{Any, Symbol}, Any} = Dict{Tuple{Any, Symbol}, Any}()
    use_unknown::Set{Any} = Set{Any}()
    recvstores::Dict{Tuple{Any, Int}, Vector{Tuple{Any, Symbol, Any}}} = Dict{Tuple{Any, Int}, Vector{Tuple{Any, Symbol, Any}}}() # (mi, n) => stores in argument n: (path, field, value)
    callsites::Dict{Any, Vector{Tuple{Any, Vector{Any}, Vector{Any}}}} = Dict{Any, Vector{Tuple{Any, Vector{Any}, Vector{Any}}}}() # mi => (caller, arguments, argument types)
    invoked::Set{Any} = Set{Any}()                                    # method instances that a call left in the code calls
    direct::Dict{Any, Vector{Tuple{Symbol, Any, Any, Any}}} = Dict{Any, Vector{Tuple{Symbol, Any, Any, Any}}}() # mi => its stores in objects
    holds::IdDict{Any, Bool} = IdDict{Any, Bool}()                      # (compilation) `holds_object_slots` of each type
    gives::IdDict{Any, Bool} = IdDict{Any, Bool}()                      # (compilation) `gives_object` of each signature
    # while the facts are recorded from a method's code after inlining (`record_object_facts!`), and replayed
    recording::Bool = false
    pending_facts::Any = nothing
    pending_mi::Any = nothing
    replaying::Any = nothing
    # (compilation) per-object code (object_calls.jl)
    keyed_objects::Vector{Any} = Any[]                                # the object of each `ObjectKey{N}`
    key_index::IdDict{Any, Int} = IdDict{Any, Int}()
    call_methods::Dict{Tuple{Any, UInt}, Any} = Dict{Tuple{Any, UInt}, Any}() # `object_call_method` of each signature and world
    # (compilation) the tables of names that the program looks up with a name that is not known (`seen_tables`, found by the optimizer: see `folded_dict_lookup`), and those of
    # them that the names are tracked for (`tracked`, which a pass adopts what the passes before found of: see `run_passes`), with their names
    seen_tables::Vector{Any} = Any[]
    seen_tables_set::Base.IdSet{Any} = Base.IdSet{Any}()
    tracked::Base.IdSet{Any} = Base.IdSet{Any}()
    tracked_names::Set{Symbol} = Set{Symbol}()
    tracked_hash::UInt = UInt(0)                                     # (of the names: the answer to `(:tables,)`, see `current_answer`)
    keyable::IdDict{Any, Bool} = IdDict{Any, Bool}()                    # `keyable_type` of each type
    remakers::Dict{Tuple{Any, Symbol}, Any} = Dict{Tuple{Any, Symbol}, Any}() # (compilation) `remade_by` of each field (boxes.jl)
end
function begin_pass!(o::ObjectState)
    empty!(o.written)
    o.written_any = o.wanted = false
    o.folds = 0
    empty!(o.stores); empty!(o.unattributed); empty!(o.unknown); empty!(o.recvstores); empty!(o.callsites); empty!(o.invoked); empty!(o.direct)
    return o
end

"Calls made over the registered types (dispatch.jl)."
Base.@kwdef mutable struct DispatchState
    registered_used::Bool = false                                     # this pass made one
    used_in::Set{Any} = Set{Any}()                                    # (compilation) the methods whose code made one
    registered_calls::Dict{Tuple{Any, Vector{Any}}, Int} = Dict{Tuple{Any, Vector{Any}}, Int}() # (for the message)
    decisions::Dict{Tuple{Any, Int}, Tuple{Symbol, Any, Int, Int}} = Dict{Tuple{Any, Int}, Tuple{Symbol, Any, Int, Int}}() # (for the message of `UnsupportedCodeError`) how each call on an `Any` was made over types in this pass: see `note_decision!`
    unions::Dict{Any, Any} = Dict{Any, Any}()                           # `registered_union` of each type, for this pass
    signatures::Dict{Tuple{UInt, Any, Int}, Union{Nothing, Vector{Any}}} = Dict{Tuple{UInt, Any, Int}, Union{Nothing, Vector{Any}}}() # method signatures of a function
    census::Vector{Any} = Any[]                                       # (trace `dispatch`) the calls made over the registered types in this pass, with where their values come from
    cases::Set{Tuple{Symbol, Any}} = Set{Tuple{Symbol, Any}}()          # (function, type): the calls over the registered types of this pass, and the types that each was made over (see `prune_unviable!`)
    flow_calls::Dict{Any, Vector{Any}} = Dict{Any, Vector{Any}}()       # (`STATIC_RUNTIME_FLOW`) (method instance, argument) => the types that the calls of the method give it
    flow_passes::Dict{Any, Set{Any}} = Dict{Any, Set{Any}}()            # (method instance, argument) => the (method instance, argument)s that pass theirs on to it
    splits::Dict{Any, NamedTuple{(:visits, :cases, :registered), Tuple{Int, Int, Bool}}} = Dict{Any, NamedTuple{(:visits, :cases, :registered), Tuple{Int, Int, Bool}}}() # (compilation) `note_dispatch_split!`
end
function begin_pass!(d::DispatchState)
    d.registered_used = false
    empty!(d.decisions)
    empty!(d.unions)
    empty!(d.census)
    empty!(d.cases)
    empty!(d.flow_calls)
    empty!(d.flow_passes)
    d
end

## The compilation

Base.@kwdef mutable struct Compilation
    settings::Settings = Settings()
    target::Target = default_target()                                 # what the program is made for
    registered::Registered = Registered()                             # a copy of what is registered (registry.jl)
    trace::Trace = Trace()                                            # what `STATIC_RUNTIME_TRACE` says, read when the compilation starts
    id::Int = new_compilation_id()                            # the name of this compilation's inference cache (see `purge_inferred!`)
    pass::Int = 0
    started::Float64 = time()                                         # when the compilation began, and when the pass did (for what is said if it takes long: `progress_report`)
    pass_started::Float64 = time()
    created::Float64 = time()                                         # when the compilation was made (`report_times`)
    times::Dict{Symbol, Tuple{Float64, Int}} = Dict{Symbol, Tuple{Float64, Int}}() # the seconds and the number of times of each kind of work (`note_time!`)
    unreplaced::Set{Any} = Set{Any}()                                 # the functions of libraries that `libraries = :replace` has no replacement for and that the program calls (said once each: `warn_unreplaced!`)
    current::Any = nothing                                            # the method that inference looked at last (a diagnostic: it is written without a lock, and read from another thread)
    closures::ClosureState = ClosureState(noted = Dict{Any, Vector{Type}}(k => copy(v) for (k, v) in registered.noted)) # (the types registered before the program: callbacks, and noted types)
    boxes::BoxState = BoxState()
    slots::SlotState = SlotState(settings.slots)
    dispatch::DispatchState = DispatchState()
    objects::ObjectState = ObjectState()
    # what passes take from the passes before (passes.jl)
    inferred::Vector{Tuple{Core.MethodInstance, Any}} = Tuple{Core.MethodInstance, Any}[] # the method instances inferred, with their owners
    answers::Any = nothing                                            # `PassAnswers` of this pass
    deps_lost::Bool = false                                           # a question was asked outside of any method
    orphan_deps::IdDict{Any, Dict{Any, Any}} = IdDict{Any, Dict{Any, Any}}() # questions of constant frames that have no caller
    # caches and side effects of the compilation
    program_objects::IdDict{Any, Any} = IdDict{Any, Any}()              # the objects that are the program's own (see `per_program`), by (type, key)
    nospecializeinfer::Vector{Method} = Method[]                      # methods whose `@nospecializeinfer` is cleared (see `restore_nospecializeinfer!`)
    libraries::Base.RefValue{Runtime.LibraryPlan} = Ref(Runtime.LibraryPlan()) # the libraries that the program calls, once linked
    closed_subtypes::Dict{Tuple{Any, UInt, Int}, Any} = Dict{Tuple{Any, UInt, Int}, Any}() # (see `listed_union`)
    user_modules::Dict{Module, Bool} = Dict{Module, Bool}()             # (see `user_module`)
    julia_owned::Dict{Module, Bool} = Dict{Module, Bool}()              # (see `julia_owned_module`)
    warnings::Vector{Pair{Any, String}} = Pair{Any, String}[]           # said when the compilation ends (see `compile_warning!`)
end

Compilation(settings::Settings, registered::Registered = Registered(); target::Target = default_target()) = Compilation(; settings, registered, target)

# The name of a compilation's inference cache: unique (the time and the process, so that code instances made by the
# precompile workload, in another process, are never found).
new_compilation_id() = Int(hash((time_ns(), getpid())) >> 1)

# A warning found during inference, said once when the compilation ends (a `@generated` function's code runs during
# inference, where writing to a terminal would switch tasks, which is not allowed there).
function compile_warning!(key, message::AbstractString)
    c = current_compilation()
    c === nothing && return nothing
    any(w -> isequal(first(w), key), c.warnings) || push!(c.warnings, Pair{Any, String}(key, String(message)))
    return nothing
end
function say_warnings!(c::Compilation)
    for (_, message) in c.warnings
        @warn message
    end
    empty!(c.warnings)
    return nothing
end

## Progress
#
# A compilation says nothing while it runs, so one that takes long cannot be told from one that is stuck. After `STATIC_RUNTIME_PROGRESS` seconds (60 by default; `0` says nothing) it writes
# a line to the standard error, and again every that many seconds more: how long it has been, which pass it is in, and the method that inference was last in (where a compilation that is
# stuck in a loop of inference is). A task of the interactive threads writes it, since the thread that compiles does not stop to write (a Julia that has none says nothing). It is also what
# is written when the compilation is interrupted with Ctrl-C (`run_passes`).
function progress_interval()
    v = tryparse(Float64, get(ENV, "STATIC_RUNTIME_PROGRESS", "60"))
    return v === nothing ? 60.0 : v
end

function progress_report(c::Compilation, now::Float64 = time())
    in_method = c.current isa Method ? string("`", c.current.module, ".", c.current.name, "` (", basename(string(c.current.file)), ":", c.current.line, ")") : "nothing yet"
    return string(round(Int, now - c.started), " s so far, in pass ", c.pass, " (", round(Int, now - c.pass_started), " s), inference was last in ", in_method)
end

# the task that writes it, and what stops it
function start_progress(c::Compilation)
    interval = progress_interval()
    (interval > 0 && Threads.nthreads(:interactive) > 0) || return nothing
    stop = Threads.Atomic{Bool}(false)
    Threads.@spawn :interactive begin
        next = c.started + interval
        while !stop[]
            sleep(0.25)
            (time() >= next && !stop[]) || continue
            @info string("StaticRuntime is still compiling: ", progress_report(c), ". A large program can take minutes. `STATIC_RUNTIME_TRACE=1` writes what each pass does, ",
                         "Ctrl-C says where it was, and `STATIC_RUNTIME_PROGRESS=0` turns this message off.")
            next = time() + interval
        end
    end
    return stop
end
stop_progress(stop::Nothing) = nothing
stop_progress(stop::Threads.Atomic{Bool}) = (stop[] = true; nothing)

# The compilation that is going on, and the lock that one at a time has it: they are the process's, and not the compilation's, as what a compilation changes is (the methods of Julia that inference looks at, the options of LLVM, the
# table of overrides). The hooks that Julia calls, which are given no compilation, read it with `current_compilation()`, which does not lock (they are run by the compilation that holds the lock, and any other task that
# asks is not made to wait for it); it is only set with the lock held (`with_compilation`).
const COMPILING = Base.Lockable(Ref{Union{Nothing, Compilation}}(nothing))
current_compilation() = COMPILING.value[]
const LAST_COMPILATION = Ref{Union{Nothing, Compilation}}(nothing) # (only for looking at what the last compilation found: `slots_report`)

program_object(c::Compilation, ::Type{T}, key = T) where {T} = get!(() -> new_program_object(T, c), c.program_objects, (T, key))::T

"""
    compilation() -> Compilation

The compilation that is made now. (It is an error to ask outside of one: the hooks of inference are only run by a
compilation.)
"""
function compilation()
    c = current_compilation()
    c === nothing && error("there is no compilation: the state of one is only there while a compilation of this package is made (`compile_executable` and the other entry points)")
    return c
end

# What a compilation took, by kind of work, when `STATIC_RUNTIME_TRACE` is `times` (or any other that is on): inference of the program (the methods are optimized in it), what is made of the findings after it, the checks
# of the entry point, taking away what a pass found that is not right any more, and the code that is made (LLVM's optimization, linking the runtime). What is not in the list is `other`: the code that is
# emitted, the linking of the executable, and what the passes do between them.
function report_times(c::Compilation)
    c.trace.times || return nothing
    total = time() - c.created
    rows = sort!(collect(c.times); by = last -> -last[2][1])
    accounted = sum((r[2][1] for r in rows); init = 0.0)
    trace("time of the compilation: ", round(total; digits = 1), " s, in ", c.pass, " pass", c.pass == 1 ? "" : "es")
    for (phase, (seconds, n)) in rows
        trace(rpad(string(phase), 22), lpad(round(seconds; digits = 2), 8), " s  ", lpad(round(Int, 100 * seconds / max(total, eps())), 3), " %  (", n, n == 1 ? " time)" : " times)")
    end
    trace(rpad("other", 22), lpad(round(max(total - accounted, 0.0); digits = 2), 8), " s  ", lpad(round(Int, 100 * max(total - accounted, 0.0) / max(total, eps())), 3), " %")
    return nothing
end

"Run `f(c)` with the compilation `c` that is made for it, and put back what was changed in the methods of Julia (`@nospecializeinfer`) and the compilation that was made before (if there was one), when it ends, however it does."
function with_compilation(f, settings::Settings = Settings(); target::Target = default_target())
    lock(COMPILING.lock) do
        # (a compilation is made of what it is given and of what was registered, and of nothing that another compilation
        # left: what it finds is in the compilation, and what inference made is not found by another)
        c = Compilation(settings; target)
        previous = current_compilation()
        COMPILING.value[] = c
        LAST_COMPILATION[] = c
        progress = start_progress(c)
        try
            return f(c)
        finally
            stop_progress(progress)
            report_times(c)
            COMPILING.value[] = previous
            restore_nospecializeinfer!(c)
            purge_inferred!(c)
            say_warnings!(c)
        end
    end
end

## The key of the inference cache

# A hash of a type that tells unions apart: `hash` of a `Union` is the same for all unions, so unions, and types
# with unions among their parameters (`Tuple{Union{A,B}}`), are hashed by their parts. It is also the same in every process (an
# `objectid` is not), on purpose: no cache is shared between compilations now, but the key of one that was (what a state *is*, and not
# which objects hold it) would need it, so that the results of a precompile workload could be found by the sessions that load the package.
function type_hash(@nospecialize(T))
    T isa Union && return hash(sort!(UInt[type_hash(t) for t in Base.uniontypes(T)]))
    if T isa DataType && !isempty(T.parameters)
        h = hash(T.name.name, hash(nameof(T.name.module)))
        for p in T.parameters
            h = hash(p isa Type ? type_hash(p) : p, h)
        end
        return h
    end
    return hash(T)
end

# (the candidate functions, in the order found, which the unions are made in; the types noted by kind (callbacks and the others) and the compared listeners)
function closures_hash(cl::ClosureState)
    h = foldl((h, T) -> hash(type_hash(T), h), cl.functions; init = UInt(0))
    h = hash(length(cl.functions), h)
    # (the listeners that the code compares with, by their identity: of this compilation)
    for (V, fs) in cl.listener_objects; h += hash(map(objectid, fs), type_hash(V)); end
    h = hash(map(objectid, cl.all_listeners), h)
    for (kind, types) in cl.noted, T in types; h += hash(type_hash(T), hash(kind_hash(kind), UInt(7))); end
    for (name, types) in cl.pruned, T in types; h += hash(type_hash(T), hash(String(name), UInt(9))); end
    return hash(sum(length, values(cl.noted); init = 0) + sum(length, values(cl.pruned); init = 0), h)
end

"""
    cache_key(c::Compilation) -> Int

The key of the cache of inference of the compilation (the parameters of its jobs, see `OverridesParams`): the same for
all of its passes, which take from it what is still right (see passes.jl), and made of what is the same for the whole
compilation (the settings, what is registered).
"""
cache_key(c::Compilation) = hash(c.registered.version, hash(c.settings)) % Int


# What a compilation leaves behind is not an input of the next one: no compilation depends on the ones that were made
# before it. (What persists is what is not made by compiling: the overrides, the registrations of
# `add_dispatch_candidates!` and the others, and the settings.) Two things are done for it:
#
# * what a compilation finds is in the compilation (the subtypes that it listed, which modules are the program's, the
#   warnings for the user), or in the linking of its program (the addresses of the objects that it embeds), and not in a
#   table of the process;
# * what inference makes is not found by another compilation: each has the cache of its own (`Compilation.id`, which is
#   in the parameters of its jobs, and so in the token that owns the code instances), and when it ends the code
#   instances that it made are invalidated, emptied, and taken out of the lists of their methods (`purge_inferred!`).
function purge_inferred!(c::Compilation)
    isempty(c.trace.precision) || attempt(() -> write_precision_report(c, c.trace.precision))
    owners = IdDict{Core.MethodInstance, Vector{Any}}()
    for (mi, owner) in c.inferred
        list = get!(Vector{Any}, owners, mi)
        any(o -> o === owner, list) || push!(list, owner)
    end
    for (mi, list) in owners
        purge_owners!(mi, list)
    end
    empty!(c.inferred)
    return nothing
end

# Take the code instances of these owners out of the list that a method has (the head and the `next` of each are fields
# that Julia changes itself); the last one of the list is not taken out (a method has no way to have no list), but is
# made invalid and empty, as the others are before they are taken out: nothing can find it, and it is small.
function purge_owners!(mi::Core.MethodInstance, owners::Vector{Any})
    isdefined(mi, :cache) || return
    chain = Core.CodeInstance[]
    ci = @atomic mi.cache
    push!(chain, ci)
    while isdefined(ci, :next)
        ci = @atomic ci.next
        push!(chain, ci)
    end
    ours(ci) = any(o -> ci.owner === o, owners)
    any(ours, chain) || return
    for ci in chain
        ours(ci) || continue
        @atomic ci.max_world = UInt(0)
        @atomic ci.inferred = nothing
        @atomic ci.edges = Core.svec()
        ci.analysis_results = CC.NULL_ANALYSIS_RESULTS # (what the analysis kept with it: see `SlotFactsResult` and `InferenceFindings`)
    end
    n = length(chain)
    kept = Core.CodeInstance[ci for (i, ci) in enumerate(chain) if i == n || !ours(ci)]
    length(kept) == n && return
    # (the head is replaced only if it is the one that was read: a code instance that another thread put at the head
    # since is kept, and the list is left as it is)
    _, replaced = @atomicreplace mi.cache chain[1] => kept[1]
    replaced || return
    for i in 1:(length(kept) - 1)
        @atomic kept[i].next = kept[i + 1]
    end
    return
end
## What is found while a method is inferred

# What is found while a method is inferred and optimized (the function types its code has, the types that it notes
# (callbacks, and what `note_type` says) and the `@cfunction`s it declares, its unknown calls, the boxes it makes, the questions it asked of the compilation's state).
# A method taken from the cache is not inferred again, so this is kept with its result (`analysis_results`, which the
# cache keeps) and replayed from every method that the program reaches (`replay_findings!`): what a compilation finds
# does not depend on what was inferred before it.

Base.@kwdef mutable struct InferenceFindings
    functions::Vector{Type} = Type[]
    cfunctions::Vector{Tuple{DataType, Vector{DataType}, DataType, Any}} = Tuple{DataType, Vector{DataType}, DataType, Any}[]
    noted::Vector{Tuple{Any, Type}} = Tuple{Any, Type}[]        # `note_type(kind, T)` and `note_callback(V, f)`
    noted_asked::Vector{Symbol} = Symbol[]                    # `call_over_noted(kind, ...)`
    cases::Vector{Tuple{Symbol, Any}} = Tuple{Symbol, Any}[]    # (function, type) of the calls over the registered types that the method made (dispatch.jl)
    boxes::Vector{Tuple{Core.CodeInfo, Core.MethodInstance}} = Tuple{Core.CodeInfo, Core.MethodInstance}[] # code that makes boxes, as inferred (for `learn_boxes!`)
    dispatch_requested::Bool = false
    union_used::Bool = false
    callback_call_requested::Bool = false
    box_function_seen::Bool = false
    deps::Union{Nothing, Dict{Any, Any}} = nothing # questions asked of the compilation's state, with their answers (passes.jl)
    lookups::Vector{Any} = Any[]                      # the tables of names that the method looks up with a name that is not known (`folded_dict_lookup`)
end

findings_of(x) = CC.traverse_analysis_results(x) do @nospecialize result
    result isa InferenceFindings ? result : nothing
end

function findings!(result::CC.InferenceResult)
    f = findings_of(result)
    f === nothing || return f
    f = InferenceFindings()
    CC.stack_analysis_result!(result, f)
    return f
end

# (the frame of inference that a call is made in: not the one of a method that is looked at again with the constants of
# a call, which is not what is kept)
function frame_findings(sv)
    # (a frame that is made for the constants of a call is not what is kept: what it finds is kept with the frame that
    # made the call, whose code has it)
    while sv isa CC.InferenceState && sv.result.overridden_by_const !== nothing
        sv = CC.frame_parent(sv)
    end
    return sv isa CC.InferenceState ? findings!(sv.result) : nothing
end

function note_flag!(sv, name::Symbol)
    f = frame_findings(sv)
    f === nothing || setfield!(f, name, true)
    return
end

function replay_findings!(c::Compilation, interp, root)
    cl = c.closures
    for ci in reachable_code_instances(interp, root)
        f = findings_of(ci)
        f === nothing && continue
        for T in f.functions
            add_seen_function!(cl, T)
        end
        for x in f.noted
            x in cl.seen_noted || push!(cl.seen_noted, x)
        end
        for k in f.noted_asked
            push!(cl.asked_noted, k)
        end
        for x in f.cases
            push!(c.dispatch.cases, x)
        end
        for x in f.cfunctions
            any(s -> s[1] === x[1] && s[2] == x[2] && s[3] === x[3], cl.seen_cfunctions) || push!(cl.seen_cfunctions, x)
        end
        f.dispatch_requested && (cl.dispatch_requested = true)
        f.union_used && (cl.union_used = true)
        f.callback_call_requested && (cl.callback_call_requested = true)
        f.box_function_seen && (cl.box_function_seen = true)
        for d in f.lookups
            note_seen_table!(c.objects, d)
        end
        for (src, mi) in f.boxes
            learn_boxes!(c.boxes, src, mi)
        end
    end
    return
end

# A table of names that the program looks up with a name that is not known when it is compiled (found in the code of a method: see `folded_dict_lookup`)
function note_seen_table!(o::ObjectState, @nospecialize(table))
    table in o.seen_tables_set && return
    push!(o.seen_tables_set, table)
    push!(o.seen_tables, table)
    return
end

# The tables that were looked up in the passes before and are not tracked yet: they are adopted at the end of a pass that finds them
# (the names of the tables are what a call that is given one is made over, in the next pass: see "Any function, for each name of a table" in object_calls.jl)
new_tracked(o::ObjectState) = Any[d for d in o.seen_tables if !(d in o.tracked)]

function adopt_tracked!(o::ObjectState, tables)
    for d in tables
        push!(o.tracked, d)
        union!(o.tracked_names, keys(d))
    end
    h = UInt(0)
    for k in o.tracked_names
        h += hash(k)
    end
    o.tracked_hash = hash(length(o.tracked_names), h)
    return
end
