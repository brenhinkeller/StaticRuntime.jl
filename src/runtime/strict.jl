# Strict mode: what a program that needs libjulia (or the addresses of objects of the process that compiled it) is
# refused with, and what it does if it is compiled anyway (`allow_unsafe = true`): calls that abort, with a message that says
# what could not be done.

# Runtime functions that throw. Without unwinding, the best we can do is to report and exit.
# Their bodies are generated from the declaration, since we don't care about the arguments.
const ABORTING_RUNTIME_FUNCTIONS = (
    "ijl_bounds_error_int" => "BoundsError: index out of bounds",
    "ijl_bounds_error_unboxed_int" => "BoundsError: index out of bounds",
    "ijl_bounds_error" => "BoundsError: index out of bounds",
    "ijl_type_error" => "TypeError: type assertion failed",
    "ijl_undefined_var_error" => "UndefVarError: undefined variable",
    "jl_f_throw_methoderror" => "MethodError: no matching method",
    "ijl_has_no_field_error" => "ErrorException: type has no field",
)

# Runtime functions for dynamic behavior (dispatch on types only known at run time, ...), which
# a standalone binary can't provide. Code that calls them is rejected (`UnsupportedCodeError`)
# unless compiled with `allow_unsafe = true`; they are then defined to abort if one is reached, which is
# often fine, as they typically sit on the way to an error, e.g. building its message.
const DYNAMIC_RUNTIME_FUNCTIONS = Tuple(
    name => "Dynamic behavior is not supported in standalone binaries ($name)" for name in (
        "ijl_apply_generic", "jl_apply_generic", "jl_f__apply_iterate", "jl_f_apply_type",
        "ijl_get_nth_field_checked", "jl_f_fieldtype", "jl_f_tuple", "ijl_new_structv",
        "jl_f__task", "jl_f__svec_ref", "ijl_subtype",
        "ijl_object_id_", "jl_object_id_", "ijl_object_id", "jl_object_id", "jl_get_abi_converter", "ijl_load_and_lookup", "ijl_lazy_load_and_lookup", "jl_f_getfield",
        "jl_f_typeassert", "ijl_new_task",
    ))

# Give the body `static_errputs(msg); exit(1)` to the declaration `fn`
function define_aborting!(mod::LLVM.Module, fn::LLVM.Function, msg::AbstractString)
    LLVM.linkage!(fn, LLVM.API.LLVMLinkOnceODRLinkage)
    @dispose builder = LLVM.IRBuilder() begin
        LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(fn, "entry")))
        abort_message!(builder, mod, msg)
        LLVM.unreachable!(builder)
    end
    return
end

# Calls of runtime functions that have nothing to do in a program, and are dropped (instead of refusing the code that
# has them):
# * the construction of an `Expr` whose result is not used (`Expr(:meta, :noinline)` is written as a statement in some
#   packages, as a hint that Julia reads from the code, and is not removed when it is compiled);
# * the warning about a deprecated binding (`Base.@deprecate_binding`), which like `Base.depwarn` (see
#   `src/overrides/system.jl`) is not shown by a program.
const DROPPED_WHEN_UNUSED = ("jl_f__expr", "ijl_f__expr")
const DROPPED_ALWAYS = ("jl_binding_depwarn", "ijl_binding_depwarn")

function drop_ignorable_calls!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    dead = LLVM.Instruction[]
    for (names, only_unused) in ((DROPPED_WHEN_UNUSED, true), (DROPPED_ALWAYS, false)), name in names
        haskey(fns, name) || continue
        for use in LLVM.uses(fns[name])
            call = LLVM.user(use)
            call isa LLVM.CallInst || continue
            only_unused && !isempty(collect(LLVM.uses(call))) && continue
            push!(dead, call)
        end
    end
    for call in dead
        LLVM.erase!(call)
    end
    return !isempty(dead)
end

# the name of a function of the module as the Julia function: the functions of our method table are named for where the
# method is (`__overlay__globalref___julia__StaticRuntime__method_table_____Base__inert_map_____2`)
function readable_name(name::AbstractString)
    name = replace(name, r"^julia_" => "", r"_\d+$" => "")
    m = match(r"^__overlay__globalref___julia__StaticRuntime__method_table_____(.*?)__inert_(.*?)_+\d*$", name)
    m === nothing || (name = string(m[1], ".", m[2], " (our method)"))
    return name
end

# the Julia function that an instruction belongs to, as a readable name
function function_of(inst::LLVM.Instruction)
    return readable_name(LLVM.name(LLVM.parent(LLVM.parent(inst))))
end

# Runtime functions for errors, which are reported by aborting. The bodies are generated from the
# declaration, since we don't care about the arguments.
function define_aborting_functions!(mod::LLVM.Module)
    changed = false
    fns = LLVM.functions(mod)
    for (name, msg) in ABORTING_RUNTIME_FUNCTIONS
        haskey(fns, name) && LLVM.isdeclaration(fns[name]) || continue
        define_aborting!(mod, fns[name], msg)
        changed = true
    end
    return changed
end

# Where in the Julia code a call of the runtime is: the source lines (the innermost first, and what it was inlined
# into), the types of the arguments of the function that has it (an argument of the type `<unknown type>` is one that
# the compiler did not know the type of), and the functions that lead to it from the entry point of the program
struct DynamicSite
    function_name::String
    signature::String
    frames::Vector{String}
    path::Vector{String}
    # the methods that the site is in, as (name, file, line) of their definitions, from the debug information: those of
    # the functions on the path from the entry point and those inlined at the call (for `implicated_slot_keys`)
    methods::Vector{Tuple{String, String, Int}}
    path_signatures::Vector{String} # the signature (`signature_of`) of each function on the path, as the path has them (for the calls over the registered types that can not be compiled: `prune_unviable!`)
end
DynamicSite(function_name, signature, frames, path) = DynamicSite(function_name, signature, frames, path, Tuple{String, String, Int}[], String[])
DynamicSite(function_name, signature, frames, path, methods) = DynamicSite(function_name, signature, frames, path, methods, String[])

# (the definition of the method of a subprogram of the debug information, as `DynamicSite.methods` has it)
function subprogram_method(@nospecialize(sp))
    sp === nothing && return nothing
    name = attempt(() -> first(split(LLVM.name(sp), ';')))
    name === nothing && return nothing
    file = attempt(() -> (fl = LLVM.file(sp); fl === nothing ? "" : basename(LLVM.filename(fl))), "")
    line = attempt(() -> Int(LLVM.line(sp)), 0)
    return (String(name), String(file), line)
end

# the methods of the debug information of the call `inst` and of the functions `path` (names of functions of `fns`)
function site_methods(inst::LLVM.Instruction, path::Vector{String}, fns)
    found = Tuple{String, String, Int}[]
    add(m) = (m === nothing || m in found || push!(found, m); nothing)
    loc = attempt(() -> LLVM.debug_location(inst))
    depth = 0
    while loc !== nothing && depth < 16
        add(subprogram_method(attempt(() -> LLVM.scope(loc))))
        loc = attempt(() -> LLVM.inlined_at(loc))
        depth += 1
    end
    for name in path
        haskey(fns, name) && add(subprogram_method(attempt(() -> LLVM.subprogram(fns[name]))))
    end
    return found
end

# "file.jl:12 in `name`", for the debug location of an instruction and the places that it was inlined into
function debug_frames(inst::LLVM.Instruction)
    frames = String[]
    loc = attempt(() -> LLVM.debug_location(inst))
    depth = 0
    while loc !== nothing && depth < 8
        line = attempt(() -> Int(LLVM.line(loc)), 0)
        scope = attempt(() -> LLVM.scope(loc))
        name = scope === nothing ? nothing : attempt(() -> first(split(LLVM.name(scope), ';')))
        file = scope === nothing ? nothing : attempt() do
            f = LLVM.file(scope)
            f === nothing ? nothing : basename(LLVM.filename(f))
        end
        file === nothing && name === nothing && line == 0 && break
        push!(frames, string(file === nothing ? "?" : file, ":", line, name === nothing ? "" : string(" in `", name, "`")))
        loc = attempt(() -> LLVM.inlined_at(loc))
        depth += 1
    end
    return frames
end

# the arguments of a function of the module as the compiler named them (`viewport::Observable`, `c::<unknown type>`)
function signature_of(fn::LLVM.Function)
    names = String[]
    for p in LLVM.parameters(fn)
        n = LLVM.name(p)
        n = replace(n, r"\d+$" => "")
        isempty(n) || push!(names, n)
    end
    return string(readable_name(LLVM.name(fn)), "(", join(names, ", "), ")")
end

# the callers of each function of the module, to find the way from the entry point to a function
function callers_of(mod::LLVM.Module)
    callers = Dict{String, Vector{String}}()
    for f in LLVM.functions(mod)
        LLVM.isdeclaration(f) && continue
        fname = LLVM.name(f)
        for bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
            inst isa LLVM.CallInst || continue
            c = LLVM.called_operand(inst)
            c isa LLVM.Function || continue
            LLVM.isdeclaration(c) && continue
            list = get!(callers, LLVM.name(c), String[])
            fname in list || push!(list, fname)
        end
    end
    return callers
end

# the shortest chain of functions from one without callers (the entry point) to `name`, as names of functions of the
# module (`readable_name` makes them what the message shows)
function path_to_entry(callers::Dict{String, Vector{String}}, name::String; limit::Int = 12)
    prev = Dict{String, String}()
    queue = [name]
    seen = Set([name])
    root = name
    while !isempty(queue)
        cur = popfirst!(queue)
        cs = get(callers, cur, String[])
        if isempty(cs)
            root = cur
            break
        end
        for c in cs
            c in seen && continue
            push!(seen, c)
            prev[c] = cur
            push!(queue, c)
        end
    end
    path = String[root]
    while root != name && length(path) < limit
        root = prev[root]
        push!(path, root)
    end
    return path
end

# the places that call the runtime functions of `found` (see `dynamic_runtime_calls`): at most `limit` for each, and the
# first of each function
function dynamic_call_sites(mod::LLVM.Module, found; limit::Int = 4)
    sites = Pair{String, Vector{DynamicSite}}[]
    isempty(found) && return sites
    callers = callers_of(mod)
    fns = LLVM.functions(mod)
    for (name, _) in found
        haskey(fns, name) || continue
        list = DynamicSite[]
        seen = Set{String}()
        for use in LLVM.uses(fns[name])
            inst = LLVM.user(use)
            inst isa LLVM.Instruction || continue
            fn = LLVM.parent(LLVM.parent(inst))
            fname = LLVM.name(fn)
            frames = debug_frames(inst)
            key = string(fname, first(frames, 1))
            key in seen && continue
            push!(seen, key)
            path = path_to_entry(callers, fname)
            push!(list, DynamicSite(function_of(inst), signature_of(fn), frames, String[readable_name(n) for n in path], site_methods(inst, path, fns),
                                    String[haskey(fns, n) ? signature_of(fns[n]) : readable_name(n) for n in path]))
            length(list) >= limit && break
        end
        isempty(list) || push!(sites, name => list)
    end
    return sites
end

## `libraries = :error`: the calls of libraries, said when compiling

"A call of a function of a library (`library` is its path), and the place in the Julia code that it is called from."
struct LibraryCall
    library::String
    function_name::String
    site::DynamicSite
end

"""
    LibraryCallError

The program calls functions of libraries, and `libraries = :error` says that none are wanted (see `compile_executable`). It says which functions, of which libraries, and where in the Julia code they are called from.
"""
struct LibraryCallError <: Exception
    calls::Vector{LibraryCall}
end

# The calls of functions of libraries in `mod` (the functions of the C library, of the runtime of Julia, and `libm` are not): the lookups that the code makes of them, and its calls of `dlopen` and `dlsym`
function library_calls(mod::LLVM.Module; limit::Int = 4)
    fns = LLVM.functions(mod)
    found = Tuple{LLVM.Instruction, String, String}[]
    for f in ("ijl_lazy_load_and_lookup", "ijl_load_and_lookup")
        haskey(fns, f) || continue
        for use in LLVM.uses(fns[f])
            call = LLVM.user(use)
            call isa LLVM.CallInst || continue
            target = lookup_target(call)
            target === nothing && continue
            _, name, path = target
            any(p -> startswith(basename(path), p), LIBM_PREFIXES) && continue
            push!(found, (call, path, name))
        end
    end
    for name in ("dlopen", "dlsym")
        haskey(fns, name) && LLVM.isdeclaration(fns[name]) || continue
        for use in LLVM.uses(fns[name])
            inst = LLVM.user(use)
            inst isa LLVM.Instruction && push!(found, (inst, "(a library that the program opens when it runs)", name))
        end
    end
    isempty(found) && return LibraryCall[]
    # (a `ccall` has a function of its own that makes the lookup, `jlplt_name`, and a global that holds what it found (`jlplt_name_got`): the places that matter are the ones that read the global, in the code that calls)
    globals = LLVM.globals(mod)
    expanded = Tuple{LLVM.Instruction, String, String}[]
    for (inst, library, name) in found
        fn = LLVM.parent(LLVM.parent(inst))
        got = startswith(LLVM.name(fn), "jlplt_") ? get(globals, LLVM.name(fn) * "_got", nothing) : nothing
        users = got === nothing ? LLVM.Instruction[] :
                LLVM.Instruction[LLVM.user(use) for use in LLVM.uses(got) if LLVM.user(use) isa LLVM.Instruction && LLVM.parent(LLVM.parent(LLVM.user(use))) != fn]
        isempty(users) ? push!(expanded, (inst, library, name)) : append!(expanded, ((user, library, name) for user in users))
    end
    found = expanded
    callers = callers_of(mod)
    calls = LibraryCall[]
    seen = Set{Any}()
    per_function = Dict{Tuple{String, String}, Int}()
    for (inst, library, name) in found
        fn = LLVM.parent(LLVM.parent(inst))
        fname = LLVM.name(fn)
        frames = debug_frames(inst)
        key = (library, name, fname, first(frames, 1))
        key in seen && continue
        push!(seen, key)
        n = per_function[(library, name)] = get(per_function, (library, name), 0) + 1
        n > limit && continue
        path = path_to_entry(callers, fname)
        site = DynamicSite(function_of(inst), signature_of(fn), frames, String[readable_name(p) for p in path], site_methods(inst, path, fns),
                           String[haskey(fns, p) ? signature_of(fns[p]) : readable_name(p) for p in path])
        push!(calls, LibraryCall(library, name, site))
    end
    return calls
end

# what to do instead, for the libraries that there is a way around for
function library_hint(path::AbstractString)
    base = basename(path)
    startswith(base, "libblastrampoline") || occursin("openblas", lowercase(base)) || startswith(base, "libopenblas") ?
        "BLAS and LAPACK: `libraries = :replace` has Julia versions of many of the functions (products, `lu`, `cholesky`, `qr`, `\\`, `inv`, `det`, the eigenproblems of symmetric matrices, ...); the others are an error when the program reaches them." :
    startswith(base, "libpcre2") ? "Regex (PCRE2): `libraries = :replace` matches with automata that are made when compiling, with Automa.jl (`using Automa` first), for the patterns that are in the program." :
    startswith(base, "libgmp") || startswith(base, "libmpfr") ? "BigInt and BigFloat (GMP and MPFR) have no replacement written in Julia yet: `Int128` or a type of your own for numbers that are not large, otherwise `libraries = :system` or `:bundle`." :
    ""
end

# How much of the message of one of our errors is shown: a program with a call that does not infer, in a package whose types are lines of a thousand characters, gives a message of hundreds of kilobytes (the
# calls of the path, the arguments of each, the places in the code), which a terminal and the log of a CI run are not made for. The first part, which says what is wrong and where it begins, is kept, and what is cut is said,
# with how to see it (`STATIC_RUNTIME_MESSAGE_LIMIT=100000`, a number of characters; `0` for all)
message_limit() = something(tryparse(Int, get(ENV, "STATIC_RUNTIME_MESSAGE_LIMIT", "")), 8000)

function bounded_message(text::AbstractString, limit::Int = message_limit())
    (limit <= 0 || length(text) <= limit) && return String(text)
    cut = first(text, limit)
    return string(cut, "\n[… ", length(text) - limit, " more characters: `STATIC_RUNTIME_MESSAGE_LIMIT=", 4 * limit, "` shows more, and `0` all of it]")
end

# the message of one of our errors, shown to the limit
function show_bounded(show_full, io::IO, e)
    print(io, bounded_message(sprint(show_full, e)))
end

Base.showerror(io::IO, e::LibraryCallError) = show_bounded(show_library_call_error, io, e)
function show_library_call_error(io::IO, e::LibraryCallError)
    print(io, "LibraryCallError: the program calls functions of libraries, and `libraries = :error` does not allow any")
    libraries = unique(call.library for call in e.calls)
    for library in libraries
        print(io, "\n\n", startswith(library, "(") ? library : string("The library ", library), ":")
        for call in e.calls
            call.library == library || continue
            site = call.site
            print(io, "\n  ", call.function_name, ", called in ", site.signature)
            isempty(site.frames) || print(io, "\n      at ", join(first(site.frames, 4), ", inlined into "))
            length(site.path) > 1 && print(io, "\n      reached through ", join(site.path, " -> "))
        end
        hint = library_hint(library)
        isempty(hint) || print(io, "\n  Hint: ", hint)
    end
    print(io, "\n\n`libraries = :system` (the default where the program can load libraries) has the program open the libraries that it was compiled with, at the same paths, when it runs, and `libraries = :bundle` copies them next to it. ",
          "`libraries = :replace` replaces what has a replacement in Julia and bundles the rest.")
end

"""
    UnsupportedCodeError

The code that was compiled contains things that cannot work in a standalone binary: calls that
need the Julia runtime (such as dynamic dispatch), or references to Julia objects by address. They
would crash the program, or abort it if they are reached. Compile with `allow_unsafe = true` to
allow these (see `compile_executable`), or `allow_unsafe = ("function_name", ...)` to allow specific runtime functions.
"""
struct UnsupportedCodeError <: Exception
    dynamic::Vector{Pair{String, Vector{String}}} # runtime function => where it is called from
    pointers::Vector{Tuple{String, String}}       # (function, instruction) that use an address
    globals::Vector{String}                      # the global variables that are not `const` that the code uses (a likely cause of types that are not known)
    sites::Vector{Pair{String, Vector{DynamicSite}}} # runtime function => the places in the Julia code that call it (source lines and the way there from the entry point)
    objects::Vector{String}                      # what the objects of those addresses are, and why each is not in the binary (`describe_unresolved`)
    calls::Vector{String}                        # how the calls on values of the type `Any` were made over types in the last pass of the compilation (not all of them: those that were not split, or split over the registered types alone)
end

UnsupportedCodeError(dynamic, pointers) = UnsupportedCodeError(dynamic, pointers, String[], Pair{String, Vector{DynamicSite}}[], String[], String[])
UnsupportedCodeError(dynamic, pointers, globals) = UnsupportedCodeError(dynamic, pointers, globals, Pair{String, Vector{DynamicSite}}[], String[], String[])
UnsupportedCodeError(dynamic, pointers, globals, sites) = UnsupportedCodeError(dynamic, pointers, globals, sites, String[], String[])
UnsupportedCodeError(dynamic, pointers, globals, sites, objects) = UnsupportedCodeError(dynamic, pointers, globals, sites, objects, String[])

# (for the message: the object that each address is in, its type, and why the embedder could not copy it, which it said
# when it tried: `failures`, by the address of the object)
function describe_unresolved(failures::Dict{UInt, String}, addresses)
    found = String[]
    bases = Set{UInt}() # (each object once, for all the addresses in it)
    for addr in unique(addresses)
        for (base, _) in find_objects(addr)
            T = object_type(base)
            T === nothing && continue
            base in bases && break
            push!(bases, base)
            reason = get(failures, base, "")
            push!(found, string("an object of the type ", first(string(T), 200), isempty(reason) ? "" : string(": ", first(replace(reason, '\n' => ' '), 400))))
            break
        end
    end
    return found
end

## Code that is only on the way to an error
#
# A call that needs the runtime (or an address of the process that compiled the program) that is only reached on the way
# to a `throw` is not a reason to refuse the program: it is, as often as not, the message of an error (`string` of
# something whose type is not known, a method looked up to say which one it was, `show` of a type), or the `MethodError`
# that the compiler found for a call that it can only fail. Code that is not in such a place is what strict mode is for.
# Where the call is in such a block (one that has no way back to the code that goes on, but the `unreachable` of a call
# that does not return) it is replaced by one that stops the program with a message that says what it was: the program
# is the same until it gets there. What it prints is not what Julia would (an exception that is caught is not caught:
# the program stops), which is the cost of compiling the code at all.

# the blocks of a function that have no way back to the code that goes on: they only lead to `unreachable` (a `throw`,
# or an `exit`: nearly always an error). The least fixed point: a loop that never ends is not one
function error_blocks(fn::LLVM.Function)
    errors = Set{LLVM.BasicBlock}()
    blocks = collect(LLVM.blocks(fn))
    for bb in blocks
        term = LLVM.terminator(bb)
        term isa LLVM.UnreachableInst && push!(errors, bb)
    end
    changed = true
    while changed
        changed = false
        for bb in blocks
            bb in errors && continue
            succ = collect(LLVM.successors(bb))
            !isempty(succ) && all(in(errors), succ) || continue
            push!(errors, bb)
            changed = true
        end
    end
    return errors
end

# the functions that are only called from such blocks (see `error_blocks`), or from functions that are such, or are in
# `seeds` to begin with (so the whole of one is on the way to an error: the part of an error message that is made by a
# function of its own, as `print` of a value, is there only for the message). Stubbing starts from none (a function that
# is only rarely run, which Julia marks `cold`, can return: what is replaced has to be on a path that never does); the
# optimization for size of the code that is rarely run starts from those (see `cold_functions`). The `entries` are functions that never return and are not on the way to an error (a call in one is not in a block that is)
function error_functions(mod::LLVM.Module, cache::Dict{LLVM.Function, Set{LLVM.BasicBlock}}; seeds = (), entries = ())
    errors = Set{LLVM.Function}(seeds)
    sites = Dict{LLVM.Function, Vector{LLVM.Instruction}}() # the calls of each function, for those whose calls can all be found
    for fn in LLVM.functions(mod)
        LLVM.isdeclaration(fn) && continue
        isempty(LLVM.uses(fn)) && continue # (the entry points: nothing calls them)
        fn in entries && continue
        list = call_sites(fn)
        list === nothing || (sites[fn] = list)
    end
    changed = true
    while changed
        changed = false
        for (fn, list) in sites
            fn in errors && continue
            all(list) do inst
                bb = LLVM.parent(inst)
                caller = LLVM.parent(bb)
                caller in errors || !(caller in entries) && bb in get!(() -> error_blocks(caller), cache, caller)
            end || continue
            push!(errors, fn)
            changed = true
        end
    end
    return errors
end

# the calls of a function, when all of its uses are calls (or the slot of a pointer that is only loaded and called, as
# the functions of a `ccall` of a library are; none, if the slot is not loaded: nothing calls it); `nothing` if it is
# used otherwise: it can be called from anywhere
function call_sites(fn::LLVM.Function)
    list = LLVM.Instruction[]
    for use in LLVM.uses(fn)
        user = LLVM.user(use)
        if user isa LLVM.CallInst && LLVM.called_operand(user) == fn
            push!(list, user)
        elseif user isa LLVM.GlobalVariable
            for use2 in LLVM.uses(user)
                load = LLVM.user(use2)
                load isa LLVM.StoreInst && continue # (the slot is written by the function that looks the library up: it is not called through it)
                load isa LLVM.LoadInst || return nothing
                for use3 in LLVM.uses(load)
                    call = LLVM.user(use3)
                    call isa LLVM.CallInst && LLVM.called_operand(call) == load || return nothing
                    push!(list, call)
                end
            end
        else
            return nothing
        end
    end
    return list
end

# the instructions that strict mode refuses, and why: calls of the runtime that needs the Julia runtime, and the
# addresses of the objects of this process
function unsupported_instructions(mod::LLVM.Module; allow = ())
    found = Tuple{LLVM.Instruction, String}[]
    names = String[first(d) for d in DYNAMIC_RUNTIME_FUNCTIONS]
    for fn in LLVM.functions(mod)
        name = LLVM.name(fn)
        LLVM.isdeclaration(fn) && !isempty(LLVM.uses(fn)) || continue
        name in allow && continue
        (name in names || (is_libjulia_function(name) && !(name in RUNTIME_SHIM_FUNCTIONS))) || continue
        for use in LLVM.uses(fn)
            inst = LLVM.user(use)
            inst isa LLVM.CallInst || continue
            LLVM.called_operand(inst) == fn || continue
            push!(found, (inst, string("a call of `", name, "`, which needs the Julia runtime")))
        end
    end
    pointers = LLVM.Instruction[]
    unresolved_pointer_uses(mod; instructions = pointers)
    for inst in pointers
        push!(found, (inst, "a reference to an object of the process that compiled the program, by its address"))
    end
    return found
end

# Replace the unsupported instructions that are only on the way to an error (a `throw`, or an `exit`) by a stop with a
# message: what each was
function stub_error_paths!(mod::LLVM.Module; allow = ())
    stubbed = String[]
    cache = Dict{LLVM.Function, Set{LLVM.BasicBlock}}()
    found = unsupported_instructions(mod; allow)
    isempty(found) && return stubbed
    error_fns = error_functions(mod, cache)
    done = Set{Ptr{Cvoid}}() # (an instruction can be found twice, as a call of the runtime that has an address in it: it is replaced once)
    for (inst, why) in found
        ref = Ptr{Cvoid}(inst.ref)
        ref in done && continue
        bb = LLVM.parent(inst)
        fn = LLVM.parent(bb)
        fn in error_fns || bb in get!(() -> error_blocks(fn), cache, fn) || continue
        where_ = readable_name(LLVM.name(fn))
        # (where in the Julia code: the debug information is there until the program is accepted, see `strip` in
        # `link_runtime!`. An instruction in a function that has none, as the thunk of a `ccall` that Julia makes, is
        # where that function is called)
        frames = debug_frames(inst)
        if isempty(frames)
            for call in something(call_sites(fn), LLVM.Instruction[])
                frames = debug_frames(call)
                isempty(frames) || break
            end
        end
        at = isempty(frames) ? "" : string(", at ", join(first(frames, 3), ", inlined into "))
        msg = string("This part of the program needs the Julia runtime, which it does not have: ", why, " (in ", where_, at, "). It is on the way to an error, and the error is not shown.")
        @dispose builder = LLVM.IRBuilder() begin
            LLVM.position!(builder, LLVM.before(inst))
            abort_message!(builder, mod, msg)
        end
        ty = LLVM.value_type(inst)
        isempty(collect(LLVM.uses(inst))) || ty == LLVM.VoidType() || LLVM.replace_uses!(inst, LLVM.PoisonValue(ty))
        LLVM.erase!(inst)
        push!(done, ref)
        push!(stubbed, string(where_, ": ", why))
    end
    return stubbed
end

# the names (with their modules) of the global variables that are not `const` that the code reads or writes: their
# bindings are in the binary
function nonconst_globals(mod::LLVM.Module)
    names = String[]
    for g in LLVM.globals(mod)
        name = LLVM.name(g)
        startswith(name, "static_object_") || continue
        addr = tryparse(UInt, first(split(name[15:end], '.')), base = 16)
        (addr === nothing || object_type(addr) !== Core.Binding) && continue
        ref = unsafe_pointer_to_objref(Ptr{Cvoid}(addr)).globalref
        ref isa GlobalRef && !isconst(ref.mod, ref.name) && push!(names, string(ref.mod, ".", ref.name))
    end
    return sort!(unique!(names))
end

Base.showerror(io::IO, e::UnsupportedCodeError) = show_bounded(show_unsupported_code_error, io, e)
function show_unsupported_code_error(io::IO, e::UnsupportedCodeError)
    print(io, "UnsupportedCodeError: the code cannot run as a standalone binary")
    if !isempty(e.dynamic)
        print(io, "\n\nIt needs the Julia runtime (e.g. for dynamic dispatch, which means that the types in some call are not known at compile time):")
        for (name, callers) in e.dynamic
            print(io, "\n  ", name, ", called from ", join(first(callers, 5), ", "), length(callers) > 5 ? ", ..." : "")
        end
    end
    if !isempty(e.pointers)
        print(io, "\n\nIt refers to Julia objects by their address in this process, which are not in the binary:")
        for (fn, inst) in first(e.pointers, 5)
            print(io, "\n  in ", fn, ": ", strip(inst))
        end
        length(e.pointers) > 5 && print(io, "\n  ... and ", length(e.pointers) - 5, " more")
        if !isempty(e.objects)
            print(io, "\n\nThe objects (`STATIC_RUNTIME_TRACE=embed` says the whole way from what can not be copied to them):")
            for text in first(e.objects, 5)
                print(io, "\n  ", text)
            end
            length(e.objects) > 5 && print(io, "\n  ... and ", length(e.objects) - 5, " more")
        end
    end
    # hints for what is likely to be the cause
    if any(((_, inst),) -> occursin(r"%(stdout|stderr|stdin)\b", inst), e.pointers) ||
       any(((name, callers),) -> any(c -> c in ("print", "println", "format"), callers) && name == "ijl_apply_generic", e.dynamic)
        print(io, "\n\nHint: `stdout`, `stderr` and `stdin` of Base are globals of the abstract type `IO`, so what is done with them cannot be resolved when compiling. ",
              "Use `print`, `println` and `show` without an `IO` (which write to the standard output), or `STDOUT`, `STDERR` and `STDIN` of StaticRuntime, as in `println(STDERR, \"message\")`. ",
              "For `@printf`, which uses `stdout` if it has no `io`: `@printf(STDOUT, \"...\", x)`, or `printf(c\"...\", x)` of StaticTools.")
    end
    if !isempty(e.globals) && !isempty(e.dynamic)
        print(io, "\n\nHint: the code uses global variables that are not `const` (", join(string.("`", e.globals, "`"), ", "), "). An untyped global of that kind can hold a value of ",
              "any type, which is only known when the program runs, so a call on it can't be resolved when compiling. Make it `const` (`const x = ...`; a `Ref` or a container ",
              "can still be changed), or give it a type (`x::Vector{Int} = ...`: then a read of it is known to be of that type, and it can be assigned).")
    end
    print(io, "\n\nPass `allow_unsafe = true` to compile it anyway: calls that need the runtime will then abort the program if they are reached, and the addresses will crash it.")
    print(io, " Use `allow_unsafe = (\"function_name\", ...)` to allow specific runtime functions only.")
    if !isempty(e.calls) && !isempty(e.dynamic)
        print(io, "\n\nCalls on a value of the type `Any` that were not split over the types that it can have, or only over the registered types (`add_dispatch_candidates!`):")
        for text in first(e.calls, 6)
            print(io, "\n  ", text)
        end
        length(e.calls) > 6 && print(io, "\n  ... and ", length(e.calls) - 6, " more")
    end
    if !isempty(e.sites)
        print(io, "\n\nWhere in the code (the first places for each; `<unknown type>` is an argument that the compiler did not know the type of):")
        for (name, list) in e.sites
            print(io, "\n  ", name, ":")
            for site in list
                print(io, "\n    in ", site.signature)
                isempty(site.frames) || print(io, "\n      at ", join(first(site.frames, 4), ", inlined into "))
                length(site.path) > 1 && print(io, "\n      reached through ", join(site.path, " -> "))
            end
        end
    end
end

# The calls (and the functions they are in) to the runtime functions that need dynamic behavior,
# which a standalone binary cannot provide. These are the declarations in `mod` that are used.
function dynamic_runtime_calls(mod::LLVM.Module; allow = ())
    found = Pair{String, Vector{String}}[]
    fns = LLVM.functions(mod)
    for (name, _) in DYNAMIC_RUNTIME_FUNCTIONS
        haskey(fns, name) && LLVM.isdeclaration(fns[name]) || continue
        name in allow && continue
        callers = String[]
        for use in LLVM.uses(fns[name])
            inst = LLVM.user(use)
            inst isa LLVM.Instruction || continue
            what = function_of(inst)
            # a `ccall` into a library that we couldn't resolve: say which function
            if inst isa LLVM.CallInst && name in ("ijl_load_and_lookup", "ijl_lazy_load_and_lookup")
                sym = constant_cstring(LLVM.operands(inst)[2])
                sym === nothing || (what = "$what (ccall to `$sym`)")
            end
            what in callers || push!(callers, what)
        end
        isempty(callers) || push!(found, name => callers)
    end
    # any other function of libjulia that is called, and that nothing here defines, is not in the binary either
    for fn in fns
        name = LLVM.name(fn)
        is_libjulia_function(name) && LLVM.isdeclaration(fn) && !isempty(LLVM.uses(fn)) || continue
        (name in allow || name in RUNTIME_SHIM_FUNCTIONS || any(==(name) ∘ first, DYNAMIC_RUNTIME_FUNCTIONS)) && continue
        callers = String[]
        for use in LLVM.uses(fn)
            inst = LLVM.user(use)
            inst isa LLVM.Instruction || continue
            what = function_of(inst)
            what in callers || push!(callers, what)
        end
        isempty(callers) || push!(found, name => callers)
    end
    return found
end

# the names of the functions of libjulia (`ijl_` and `jl_`, but not the intrinsics of Julia's code generator, which are
# `julia.`)
is_libjulia_function(name::AbstractString) = startswith(name, "ijl_") || startswith(name, "jl_")

# Define the runtime functions for dynamic behavior as ones that abort, as the ones that are
# still used, which is what happens if `allow_unsafe = true`.
function define_dynamic_stubs!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    for (name, msg) in DYNAMIC_RUNTIME_FUNCTIONS
        haskey(fns, name) && LLVM.isdeclaration(fns[name]) || continue
        isempty(LLVM.uses(fns[name])) && continue
        @debug "Code calls a runtime function that is not supported, and will abort if it is reached" name
        define_aborting!(mod, fns[name], msg)
    end
    for fn in collect(fns) # (any other function of libjulia: see `dynamic_runtime_calls`)
        name = LLVM.name(fn)
        is_libjulia_function(name) && LLVM.isdeclaration(fn) && !isempty(LLVM.uses(fn)) || continue
        name in RUNTIME_SHIM_FUNCTIONS && continue
        @debug "Code calls a function of libjulia that is not in the binary, and will abort if it is reached" name
        define_aborting!(mod, fn, "Dynamic behavior is not supported in standalone binaries ($name)")
    end
end

# Runtime functions that are given pointers to objects (types, exceptions) which they don't look into
const POINTER_ARGUMENTS_NOT_USED = (
    "jl_alloc_genericmemory_unchecked", "ijl_alloc_genericmemory_unchecked", "ijl_type_error",
    "ijl_undefined_var_error", "ijl_bounds_error_int", "ijl_bounds_error_unboxed_int", "ijl_bounds_error",
    "ijl_throw", "ijl_rethrow_other", "jl_argument_error", "gpu_unsupported_allocation",
    "julia.gc_alloc_bytes", "jl_f_throw_methoderror", "ijl_enter_handler", "ijl_pop_handler",
    "ijl_pop_handler_noexcept", "ijl_excstack_state", "ijl_restore_excstack",)

# The places where code reads, writes or calls through a pointer to a Julia object that is not
# in the binary (an address from this process): these are certain to crash. Comparing such a
# pointer is common (type tags) and fine; passing it as an argument is too only to a few functions.
function unresolved_pointer_uses(mod::LLVM.Module; instructions = nothing, addresses = nothing)
    found = Tuple{String, String}[]
    seen = Set{Tuple{String, UInt}}()
    for fn in LLVM.functions(mod), bb in LLVM.blocks(fn), inst in LLVM.instructions(bb)
        ops = if inst isa LLVM.LoadInst
            (LLVM.operands(inst)[1],)
        elseif inst isa LLVM.StoreInst
            Tuple(LLVM.operands(inst)[1:2])
        elseif inst isa LLVM.CallInst
            callee = LLVM.called_operand(inst)
            # the arguments too, unless the function only takes a pointer to something that
            # describes a type, or an error: those are not looked into
            name = callee isa LLVM.Function ? LLVM.name(callee) : ""
            name in POINTER_ARGUMENTS_NOT_USED ? (callee,) : (callee, LLVM.arguments(inst)...)
        elseif inst isa LLVM.GetElementPtrInst
            (LLVM.operands(inst)[1],)
        elseif inst isa LLVM.ICmpInst
            LLVM.operands(inst) # (a type compared by the number of its address: see `type_number_constants`)
        else
            ()
        end
        for op in ops
            addr = if op isa LLVM.ConstantExpr && isinttoptr(op) && !(inst isa LLVM.ICmpInst) # (a comparison of pointers: numbers)
                constant_address(op)
            elseif op isa LLVM.ConstantInt && inst isa LLVM.ICmpInst && LLVM.width(LLVM.value_type(op)) == 64
                n = convert(UInt, op)
                n >= 0x10000 && n % 16 == 0 && object_type(n) === DataType ? n : nothing
            elseif op isa LLVM.ConstantInt && inst isa LLVM.CallInst && LLVM.width(LLVM.value_type(op)) == 64
                # an address that is passed as a number (see `embed_address_arguments!`), if it is that of an object,
                # and is not used as data
                n = convert(UInt, op)
                args = LLVM.arguments(inst)
                used_as_address = any(i -> args[i] == op && !integer_operand_is_data(inst, i), eachindex(args))
                n >= 0x10000 && used_as_address && !isempty(address_argument_objects(n)) ? n : nothing
            else
                nothing
            end
            (addr === nothing || addr < 0x10000) && continue
            key = (LLVM.name(fn), UInt(addr))
            key in seen && continue
            push!(seen, key)
            push!(found, (function_of(inst), string(inst)))
            instructions === nothing || push!(instructions, inst)
            addresses === nothing || push!(addresses, UInt(addr))
        end
    end
    return found
end
