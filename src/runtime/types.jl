# Calls on types that the program makes when it runs: `getfield` by a name that is known then, `<:` and `isa` with types
# that are only known then, and what a call that no method fits says. The answers for the types of the binary are made
# when compiling, as tables.

# The types (`kinds` of objects) that are in the binary, as `(address, object)` sorted by address, of those that `keep` takes
function embedded_types(e; kinds = (DataType,), keep = Returns(true))
    found = Tuple{UInt, Any}[]
    for (addr, g) in e.globals
        g === nothing && continue
        object_type(addr) in kinds || continue
        T = unsafe_pointer_to_objref(Ptr{Cvoid}(addr))
        keep(T) && push!(found, (addr, T))
    end
    return sort!(found; by = first)
end

# How Julia shows a type (`show`, by the host's function, as for a type that is a constant), or `nothing` if it can't
function type_text(T)
    host_string = getfield(parentmodule(@__MODULE__), :host_string)
    return attempt(() -> Base.invokelatest(host_string, show, T)::String)
end

# Private constant C strings in the module, named `prefix1`, `prefix2`, ...: the globals
function private_strings!(mod::LLVM.Module, prefix::AbstractString, texts)
    i8 = LLVM.Int8Type()
    names = LLVM.Constant[]
    for (k, text) in enumerate(texts)
        bytes = Vector{UInt8}(codeunits(text))
        push!(bytes, 0x00)
        g = LLVM.GlobalVariable(mod, LLVM.ArrayType(i8, length(bytes)), string(prefix, k))
        LLVM.initializer!(g, LLVM.ConstantDataArray(i8, bytes))
        LLVM.constant!(g, true)
        LLVM.linkage!(g, LLVM.API.LLVMPrivateLinkage)
        push!(names, g)
    end
    return names
end

# A call that has no method to run (`Core.throw_methoderror(f, args...)`: what union splitting leaves when the types
# that were split on were all of them) aborts the program, and does not look at its arguments. The function and the
# types in them are not needed, then: where the arguments are put (a frame on the stack), the addresses of objects are
# replaced by null. Only in what is stored for that call: LLVM uses one frame for several calls, whose arguments are
# needed (a `<:` whose type was made null stopped the program when it came to it).

# the place of the frame that a pointer into it is (0 for the frame itself, which is where the function is; the arguments follow), or `nothing` where it is not known
function frame_slot(ptr, frame)
    ptr == frame && return 0
    ptr isa LLVM.GetElementPtrInst || return nothing
    index = last(LLVM.operands(ptr))
    index isa LLVM.ConstantInt || return nothing
    # (a place by bytes, `getelementptr inbounds i8, ptr %frame, i64 16`, is the place that is 16 / 8 on; by pointers, the index is the place)
    bytes = attempt(() -> (t = LLVM.LLVMType(LLVM.API.LLVMGetGEPSourceElementType(ptr)); t isa LLVM.IntegerType && LLVM.width(t) == 8), false)
    return bytes ? convert(Int, index) ÷ 8 : convert(Int, index)
end

# the stores into `frame` of the arguments of `call`: those before it, back to the previous call that is given the frame,
# in its block and the blocks that are the only way into it
function argument_stores(call::LLVM.CallInst, frame)
    from_frame(v) = v == frame || (v isa LLVM.GetElementPtrInst && from_frame(LLVM.operands(v)[1]))
    stores = LLVM.StoreInst[]
    block = LLVM.parent(call)
    before = collect(LLVM.instructions(block))
    before = before[1:findfirst(==(call), before)-1]
    seen = Set([block])
    while true
        for inst in Iterators.reverse(before)
            if inst isa LLVM.StoreInst
                from_frame(LLVM.operands(inst)[2]) && push!(stores, inst)
            elseif inst isa LLVM.CallInst && any(from_frame, LLVM.operands(inst))
                callee = LLVM.called_operand(inst)
                (callee isa LLVM.Function && startswith(LLVM.name(callee), "llvm.")) || return stores # (not the markers of lifetimes)
            end
        end
        preds = LLVM.predecessors(block)
        (length(preds) == 1 && !(first(preds) in seen)) || return stores
        block = first(preds)
        push!(seen, block)
        before = collect(LLVM.instructions(block))
    end
end

function null_methoderror_arguments!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    haskey(fns, "jl_f_throw_methoderror") || return false
    changed = false
    ptrT = LLVM.PointerType()
    callers = callers_of(mod)
    for use in collect(LLVM.uses(fns["jl_f_throw_methoderror"]))
        call = LLVM.user(use)
        call isa LLVM.CallInst || continue
        frame = LLVM.operands(call)[2]
        name = nothing # of the function that had no method, which is the first of the arguments
        callee_is_type = false # (a call of a type: a constructor)
        argument_types = Dict{Int, String}() # of the arguments that are constants (types, mostly: the type that `convert` was asked for), by place
        slots = 0 # the number of places of the frame that are written, which are the function and its arguments
        for user in argument_stores(call, frame)
            value = LLVM.operands(user)[1]
            slot = frame_slot(LLVM.operands(user)[2], frame)
            slot === nothing || (slots = max(slots, slot + 1))
            first_argument = LLVM.operands(user)[2] == frame
            addr = nothing
            nullable = true # (the address in the code is replaced by null, below)
            if value isa LLVM.ConstantExpr && isinttoptr(value)
                addr = constant_address(value)
            elseif value isa LLVM.GlobalVariable && startswith(LLVM.name(value), "static_type_")
                # (a type that is called, `Foo(x, y)`, is a global that is named by its address)
                addr = tryparse(UInt, LLVM.name(value)[13:end]; base = 16)
            else
                # (a type with a small tag is loaded from a table, which is not an address to take away: it is only read for its name)
                addr = small_type_address(value)
                addr === nothing && continue
                nullable = false
            end
            if first_argument && addr !== nothing
                r = callee_text_at(UInt(addr))
                r === nothing || ((name, callee_is_type) = r)
            elseif slot !== nothing && slot >= 1 && addr !== nothing
                r = callee_text_at(UInt(addr))
                r === nothing || (argument_types[slot] = r[2] ? string("::Type{", r[1], "}") : string("::typeof(", r[1], ")"))
            end
            if nullable
                LLVM.operands(user)[1] = LLVM.null(ptrT)
                changed = true
            end
        end
        # say which call it was: where the types that were split on were the ones that are registered, it is what an
        # object of another type reaches (see `dispatch.jl`)
        # (with the types of the arguments that are known, and `::?` for the others: `convert(::Type{Int8}, ::?)`)
        what = if isempty(argument_types)
            name === nothing ? "a call" : "`$name`"
        else
            string("`", name === nothing ? "?" : name, "(", join((get(argument_types, i, "::?") for i in 1:slots-1), ", "), ")`")
        end
        msg = if callee_is_type
            "MethodError: no method matching $what with the given argument types: no constructor of it takes them."
        else
            "MethodError: no method matching $what with the given argument types."
        end
        msg = string(msg, located_at(call, callers))
        @dispose builder = LLVM.IRBuilder() begin
            LLVM.position!(builder, LLVM.before(call))
            abort_message!(builder, mod, msg)
        end
        changed = true
    end
    return changed
end

# Where the call `call` is, as text for the message of an error that stops the program: the function and the lines of Julia code (the call, and what it is inlined into, from the debug information, which is there until
# the program is accepted: see `strip` in `link_runtime!`), and a way that the function is reached from the entry point (the shortest chain of calls in the program: there can be other ways, and the program does not
# keep what called what when it runs, so this is the one that the code has, not the one that it took). `callers` is `callers_of(mod)`, made once for the module
function located_at(call::LLVM.CallInst, callers::Dict{String, Vector{String}})
    frames = debug_frames(call)
    at = isempty(frames) ? "" : string(", at ", join(first(frames, 3), ", inlined into "))
    text = string(" (in ", function_of(call), at, ")")
    path = path_to_entry(callers, LLVM.name(LLVM.parent(LLVM.parent(call))); limit = 8)
    length(path) > 1 && (text = string(text, "\n    reachable through ", join(readable_name.(path), " -> ")))
    return text
end

# The errors that the runtime reports by stopping (`ABORTING_RUNTIME_FUNCTIONS`, one message for all) say where they are: the
# function and the lines of Julia code that the call is in (the debug information is there until the program is accepted: see
# `strip` in `link_runtime!`), and what the call knows: the type that a type assertion wanted. `x::String` of a `nothing` is
# `TypeError: in typeassert, expected String (in f, at file.jl:12 in `f`)`.
const LOCATED_ABORTS = ("ijl_type_error", "ijl_bounds_error_int", "ijl_bounds_error_unboxed_int", "ijl_bounds_error", "ijl_undefined_var_error", "ijl_has_no_field_error")

# the address of a type that has a small tag (`String`, `Int64`, `Symbol`): the code reads it from the table of those, by the number of its tag, which is what the load `v` is (or `nothing`)
function small_type_address(v)
    v isa LLVM.LoadInst || return nothing
    m = match(r"@jl_small_typeof, i64 (\d+)\)", string(LLVM.operands(v)[1]))
    m === nothing && return nothing
    return UInt(unsafe_load(cglobal(:jl_small_typeof, Ptr{Ptr{Cvoid}}), parse(Int, m[1]) ÷ 8 + 1))
end

# the type or the function that the operand `v` of a call is, as text (it is a constant: the address of the object, or a global that is named by it)
function constant_object_text(v)
    addr = nothing
    if v isa LLVM.GlobalVariable && startswith(LLVM.name(v), "static_type_")
        addr = tryparse(UInt, LLVM.name(v)[13:end]; base = 16)
    elseif v isa LLVM.ConstantExpr && isinttoptr(v)
        a = constant_address(v)
        a === nothing || (addr = UInt(a))
    elseif v isa LLVM.LoadInst
        addr = small_type_address(v)
    end
    (addr === nothing || addr == 0) && return nothing
    return function_name_at(addr)
end

function locate_runtime_errors!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    generic = Dict(ABORTING_RUNTIME_FUNCTIONS)
    changed = false
    callers = callers_of(mod)
    for fname in LOCATED_ABORTS
        haskey(fns, fname) || continue
        for use in collect(LLVM.uses(fns[fname]))
            call = LLVM.user(use)
            call isa LLVM.CallInst || continue
            ops = LLVM.operands(call)
            text = generic[fname]
            if fname == "ijl_type_error" && length(ops) >= 3
                what = constant_cstring(ops[1])
                expected = constant_object_text(ops[2])
                text = string("TypeError: in ", what === nothing || isempty(what) ? "a type assertion" : what, expected === nothing ? "" : string(", expected ", expected))
            end
            msg = string(text, located_at(call, callers))
            @dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.before(call))
                abort_message!(builder, mod, msg)
            end
            changed = true
        end
    end
    return changed
end

# What an exception that nothing catches says (`_static_report_uncaught`, in `shims.jl`): the exception types that are in the
# program (embedded, since the objects of them have them as their tags), their names as `show` gives them in this process,
# and whether the first field of one is a pointer, which can be a string (`msg` of `ErrorException`, `ArgumentError`, ...:
# it is not looked at where it holds bits, which are not an address). Four globals that the shim has by name: the number of
# types, and the arrays of the types, of the names, and of the flags. For a program that has a `throw`, and for one that the shim is
# linked into, which reads them (it declares them: this is run again after it is linked, for the programs that do not call `throw` before it is,
# whose uncaught exceptions are the shim's own, as `Base.assert`'s, and would otherwise find nothing to link to).
function define_exception_names!(e)
    mod = e.mod
    fns, gs = LLVM.functions(mod), LLVM.globals(mod)
    existing = haskey(gs, "static_exception_count") ? gs["static_exception_count"] : nothing
    existing !== nothing && !LLVM.isdeclaration(existing) && return # (defined already)
    existing !== nothing || any(n -> haskey(fns, n), ("ijl_throw", "ijl_rethrow", "ijl_rethrow_other")) || return
    found = Tuple{UInt, String, Bool}[]
    for (addr, T) in embedded_types(e; keep = T -> T isa DataType && T <: Exception)
        text = type_text(T)
        text === nothing && continue
        inspect = isconcretetype(T) && fieldcount(T) >= 1 && !Base.allocatedinline(fieldtype(T, 1))
        push!(found, (addr, text, inspect))
    end
    ptrT, i64, i8 = LLVM.PointerType(), LLVM.Int64Type(), LLVM.Int8Type()
    n = length(found)
    names = private_strings!(mod, "static_exception_text_", (text for (_, text, _) in found))
    m = max(n, 1) # (an array of no elements is not one that a global has)
    count_g = exception_table!(mod, i64, "static_exception_count")
    LLVM.initializer!(count_g, LLVM.ConstantInt(Int64(n)))
    LLVM.constant!(count_g, true)
    types_g = exception_table!(mod, LLVM.ArrayType(ptrT, m), "static_exception_types")
    LLVM.initializer!(types_g, LLVM.ConstantArray(ptrT, LLVM.Constant[[embed_ref!(e, addr) for (addr, _, _) in found]; fill(LLVM.null(ptrT), m - n)]))
    LLVM.constant!(types_g, true)
    names_g = exception_table!(mod, LLVM.ArrayType(ptrT, m), "static_exception_names")
    LLVM.initializer!(names_g, LLVM.ConstantArray(ptrT, LLVM.Constant[names; fill(LLVM.null(ptrT), m - n)]))
    LLVM.constant!(names_g, true)
    flags_g = exception_table!(mod, LLVM.ArrayType(i8, m), "static_exception_flags")
    LLVM.initializer!(flags_g, LLVM.ConstantDataArray(i8, UInt8[[UInt8(f) for (_, _, f) in found]; zeros(UInt8, m - n)]))
    LLVM.constant!(flags_g, true)
    return
end

# The global `name` of the type `T`: a new one, which takes the place of the shim's declaration of it if the module has one (that has another type: the
# shim only says where the array starts)
function exception_table!(mod::LLVM.Module, T::LLVM.LLVMType, name::String)
    gs = LLVM.globals(mod)
    old = haskey(gs, name) ? gs[name] : nothing
    g = LLVM.GlobalVariable(mod, T, old === nothing ? name : string(name, ".defined"))
    if old !== nothing
        LLVM.replace_uses!(old, g)
        LLVM.erase!(old)
        LLVM.name!(g, name)
    end
    return g
end

# The name of the function that is the object at `addr` (a function is an object of a type of its own, without contents,
# that may not be aligned as the others are; a type that is called is the type), or `nothing`
function callee_text_at(addr::UInt)
    object_type(UInt(0x10000)) # (which sets what the tag of a type is)
    word = safe_load(addr - 8)
    word === nothing && return nothing
    tag = word & ~UInt(15)
    # (a type that is called, `Foo(x, y)`: the object is a type, of the type `DataType` or `UnionAll`, which have tags that are not
    # addresses)
    if tag == process_cache().datatype_tag || tag == (unsafe_load(Ptr{UInt}(UInt(pointer_from_objref(UnionAll)) - 8)) & ~UInt(15))
        return (string(unsafe_pointer_to_objref(Ptr{Cvoid}(addr))), true)
    end
    tag < (64 << 4) && return nothing
    typetag = safe_load(tag - 8)
    (typetag === nothing || typetag & ~UInt(15) != process_cache().datatype_tag) && return nothing
    T = unsafe_pointer_to_objref(Ptr{Cvoid}(tag))
    T isa DataType && Base.issingletontype(T) && T <: Function || return nothing
    return (string(nameof(T.instance)), false)
end

# (the text of the callee, for what does not need to know whether it is a type)
function function_name_at(addr::UInt)
    r = callee_text_at(addr)
    return r === nothing ? nothing : r[1]
end

# `getfield(x, name)` with a name that is only known at run time (`getproperty(::QRPivoted, ::Symbol)` is, when it is
# not inlined) is `ijl_field_index(T, name, 0)`, the number of the field of the type `T` of that name, or -1. `T` is a
# constant, so the names of its fields are, and the answer is a comparison with each of them (as the symbols of the same
# name are the same object).
#
# `getfield(x, name)` itself with a name that is only known at run time, of fields of different types, is
# `jl_f_getfield` in Julia, whose result has a type that the program does not know: for a struct the compiler makes it a
# comparison with each name (`dynamic_field_plan`, `struct_field`). OPEN: it is not done for the fields of a type object
# (`getproperty(T, name)`), which is what fails for `MvNormal` in `test/packages/distributions.jl` under
# `--code-coverage` (that disables the inlining and the folding that avoid it).
function define_field_index!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    haskey(fns, "ijl_field_index") && LLVM.isdeclaration(fns["ijl_field_index"]) || return false
    changed = false
    i32 = LLVM.Int32Type()
    i64 = LLVM.Int64Type()
    ptrT = LLVM.PointerType()
    for use in collect(LLVM.uses(fns["ijl_field_index"]))
        call = LLVM.user(use)
        call isa LLVM.CallInst || continue
        ops = LLVM.operands(call)
        (ops[3] isa LLVM.ConstantInt && convert(Int, ops[3]) == 0) || continue # (one that throws is not done)
        addr = constant_object_address(ops[1])
        addr === nothing && continue
        object_type(addr) === DataType || continue
        T = unsafe_pointer_to_objref(Ptr{Cvoid}(addr))::DataType
        LLVM.@dispose builder = LLVM.IRBuilder() begin
            LLVM.position!(builder, LLVM.before(call))
            result = LLVM.ConstantInt(i32, -1)
            for (i, name) in reverse(collect(enumerate(fieldnames(T))))
                sym = LLVM.const_inttoptr(LLVM.ConstantInt(i64, UInt64(ccall(:jl_value_ptr, UInt, (Any,), name))), ptrT)
                same = LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, ops[2], sym)
                result = LLVM.select!(builder, same, LLVM.ConstantInt(i32, i - 1), result)
            end
            LLVM.replace_uses!(call, result)
        end
        LLVM.erase!(call)
        changed = true
    end
    return changed
end

# `x isa T` for an `x` that is only known at run time, and a type `T` that is not concrete (`Number`, `Union{A,B}`,
# `AbstractVector{Int}`), is `ijl_subtype(typeof(x), T)`: libjulia's subtyping, which is a large and complicated part of
# it. The types that `T` is in the code are constants, though, and the types that the objects of the program can have
# are those in the binary (the tags of the objects are those): so the answers can be had when compiling, from Julia's
# `<:`, for each of the types in the binary and each type that is asked about. Written out as `ijl_subtype`: a
# comparison of the second argument with each of those types, and of the first with the types that are subtypes of it. A
# call with a type that was not one of those exits with a message, as does one of a type that is not in the binary
# (which has no objects).

# the addresses of the types that `ijl_subtype` is called with, or `nothing` if the function is used in any other way
function subtype_queries(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    haskey(fns, "ijl_subtype") && LLVM.isdeclaration(fns["ijl_subtype"]) || return UInt[]
    addrs = Set{UInt}()
    for use in LLVM.uses(fns["ijl_subtype"])
        inst = LLVM.user(use)
        inst isa LLVM.CallInst || return nothing
        addr = constant_object_address(LLVM.operands(inst)[2])
        addr === nothing && return nothing
        push!(addrs, addr)
    end
    return sort!(collect(addrs))
end

function define_subtype!(e, queries::Vector{UInt}) # (e::ObjectEmbedder, which is defined below)
    mod = e.mod
    haskey(LLVM.functions(mod), "ijl_subtype") && LLVM.isdeclaration(LLVM.functions(mod)["ijl_subtype"]) || return
    fn = LLVM.functions(mod)["ijl_subtype"]
    # the concrete types that are in the binary
    concrete = embedded_types(e; keep = T -> T isa DataType && isconcretetype(T))
    # (a type that was asked about but is not in the binary is left for the exit at the end)
    asked = [(addr, unsafe_pointer_to_objref(Ptr{Cvoid}(addr))) for addr in queries if get(e.globals, addr, nothing) !== nothing]
    LLVM.linkage!(fn, LLVM.API.LLVMLinkOnceODRLinkage)
    a, b = LLVM.parameters(fn)
    @dispose builder = LLVM.IRBuilder() begin
        entry = LLVM.BasicBlock(fn, "entry")
        checks = [LLVM.BasicBlock(fn, "check$i") for i in eachindex(asked)]
        unknown = LLVM.BasicBlock(fn, "unknown")
        LLVM.position!(builder, LLVM.at_end(entry))
        LLVM.br!(builder, isempty(checks) ? unknown : first(checks))
        for (i, (addr, T)) in enumerate(asked)
            hit = LLVM.BasicBlock(fn, "hit$i")
            LLVM.position!(builder, LLVM.at_end(checks[i]))
            is_it = LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, b, embed_ref!(e, addr))
            LLVM.br!(builder, is_it, hit, i < length(checks) ? checks[i + 1] : unknown)
            LLVM.position!(builder, LLVM.at_end(hit))
            subtypes = [taddr for (taddr, S) in concrete if S <: T]
            result = nothing
            for taddr in subtypes
                same = LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, a, embed_ref!(e, taddr))
                result = result === nothing ? same : LLVM.or!(builder, result, same)
            end
            LLVM.ret!(builder, result === nothing ? LLVM.ConstantInt(Int32(0)) :
                                                    LLVM.zext!(builder, result, LLVM.Int32Type()))
        end
        LLVM.position!(builder, LLVM.at_end(unknown))
        abort_message!(builder, mod, "isa with a type that is not known when compiling is not supported in standalone binaries")
        LLVM.unreachable!(builder)
    end
    return
end

# `a <: b` for two types that are only known when the program runs (a `Vector{DataType}` of the types of some objects,
# compared with a type): `jl_f_issubtype`, the builtin, which is `ijl_subtype` with its arguments in an array and its
# result boxed; and `x isa T` for a type `T` that is only known then: the same with the type of `x`, which is its tag
function define_subtype_builtins!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    wanted(name) = haskey(fns, name) && LLVM.isdeclaration(fns[name]) && !isempty(LLVM.uses(fns[name]))
    (wanted("jl_f_issubtype") || wanted("jl_f_isa")) || return false
    ptrT, i64 = LLVM.PointerType(), LLVM.Int64Type()
    sub_t = LLVM.FunctionType(LLVM.Int32Type(), [ptrT, ptrT])
    sub = declare!(mod, "ijl_subtype", sub_t)
    globals = LLVM.globals(mod)
    jl_true = haskey(globals, "jl_true") ? globals["jl_true"] : LLVM.GlobalVariable(mod, ptrT, "jl_true")
    jl_false = haskey(globals, "jl_false") ? globals["jl_false"] : LLVM.GlobalVariable(mod, ptrT, "jl_false")
    small = nothing
    if wanted("jl_f_isa")
        small = haskey(globals, "jl_small_typeof") ? globals["jl_small_typeof"] :
                LLVM.GlobalVariable(mod, LLVM.ArrayType(ptrT, (64 << 4) ÷ sizeof(Ptr)), "jl_small_typeof")
    end
    for name in ("jl_f_issubtype", "jl_f_isa")
        wanted(name) || continue
        fn = LLVM.functions(mod)[name]
        LLVM.linkage!(fn, LLVM.API.LLVMLinkOnceODRLinkage)
        _, args, _ = LLVM.parameters(fn)
        @dispose builder = LLVM.IRBuilder() begin
            LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(fn, "entry")))
            first_arg = LLVM.load!(builder, ptrT, args)
            second = LLVM.load!(builder, ptrT, LLVM.gep!(builder, ptrT, args, [LLVM.ConstantInt(Int64(1))]))
            a = first_arg
            if name == "jl_f_isa"
                # the type of the object: its tag, or the type of the small number that stands for one
                tag_slot = LLVM.gep!(builder, LLVM.Int8Type(), first_arg, [LLVM.ConstantInt(Int64(-8))])
                tag = LLVM.and!(builder, LLVM.load!(builder, i64, tag_slot), LLVM.ConstantInt(Int64(-16)))
                is_small = LLVM.icmp!(builder, LLVM.API.LLVMIntULT, tag, LLVM.ConstantInt(Int64(64 << 4)))
                entry_ptr = LLVM.gep!(builder, LLVM.ArrayType(ptrT, (64 << 4) ÷ sizeof(Ptr)), small,
                                      [LLVM.ConstantInt(Int64(0)), LLVM.lshr!(builder, tag, LLVM.ConstantInt(Int64(3)))])
                # (a load that is not made for a tag that is not small: the index of a big tag is out of the table)
                index_ok = LLVM.select!(builder, is_small, entry_ptr, LLVM.gep!(builder, LLVM.ArrayType(ptrT, (64 << 4) ÷ sizeof(Ptr)), small, [LLVM.ConstantInt(Int64(0)), LLVM.ConstantInt(Int64(0))]))
                small_type = LLVM.load!(builder, ptrT, index_ok)
                a = LLVM.select!(builder, is_small, small_type, LLVM.inttoptr!(builder, tag, ptrT))
            end
            r = LLVM.call!(builder, sub_t, sub, [a, second])
            yes = LLVM.icmp!(builder, LLVM.API.LLVMIntNE, r, LLVM.ConstantInt(Int32(0)))
            LLVM.ret!(builder, LLVM.select!(builder, yes, LLVM.load!(builder, ptrT, jl_true), LLVM.load!(builder, ptrT, jl_false)))
        end
    end
    return true
end

# `ijl_subtype(a, b)` for any two of the types that are in the binary: a table of the answers, which Julia's `<:` gave
# when compiling, for each pair (a bit for each, row `b`, column `a`), and a search of the table of types for each of
# the arguments. (A type that is not in the binary can't be the type of an object that the program has, or a type that
# it can name, so it is not asked about.) `define_subtype!` is shorter for what is asked about with types that are
# constants, and is used if all of the calls are like that.
function define_subtype_table!(e)
    mod = e.mod
    haskey(LLVM.functions(mod), "ijl_subtype") && LLVM.isdeclaration(LLVM.functions(mod)["ijl_subtype"]) || return
    fn = LLVM.functions(mod)["ijl_subtype"]
    found = embedded_types(e; kinds = (DataType, Union, UnionAll, Core.TypeofBottom))
    n = length(found)
    rowbytes = (n + 7) >> 3
    bits = zeros(UInt8, n * rowbytes)
    for (ib, (_, B)) in enumerate(found), (ia, (_, A)) in enumerate(found)
        A <: B || continue
        k = (ib - 1) * n + (ia - 1)
        bits[(k >> 3) + 1] |= UInt8(1) << (k & 7)
    end
    ptrT, i64, i32 = LLVM.PointerType(), LLVM.Int64Type(), LLVM.Int32Type()
    types_t = LLVM.ArrayType(ptrT, n)
    types_g = LLVM.GlobalVariable(mod, types_t, "static_subtype_types")
    LLVM.initializer!(types_g, LLVM.ConstantArray(ptrT, LLVM.Constant[embed_ref!(e, addr) for (addr, _) in found]))
    LLVM.constant!(types_g, true)
    LLVM.linkage!(types_g, LLVM.API.LLVMPrivateLinkage)
    bits_g = LLVM.GlobalVariable(mod, LLVM.ArrayType(LLVM.Int8Type(), length(bits)), "static_subtype_bits")
    LLVM.initializer!(bits_g, LLVM.ConstantDataArray(LLVM.Int8Type(), bits))
    LLVM.constant!(bits_g, true)
    LLVM.linkage!(bits_g, LLVM.API.LLVMPrivateLinkage)
    LLVM.linkage!(fn, LLVM.API.LLVMLinkOnceODRLinkage)
    a, b = LLVM.parameters(fn)
    N = LLVM.ConstantInt(Int64(n))
    @dispose builder = LLVM.IRBuilder() begin
        entry = LLVM.BasicBlock(fn, "entry")
        loopa, bodya, nexta = (LLVM.BasicBlock(fn, s) for s in ("loopa", "bodya", "nexta"))
        loopb, bodyb, nextb = (LLVM.BasicBlock(fn, s) for s in ("loopb", "bodyb", "nextb"))
        lookup, unknown = LLVM.BasicBlock(fn, "lookup"), LLVM.BasicBlock(fn, "unknown")
        LLVM.position!(builder, LLVM.at_end(entry)); LLVM.br!(builder, loopa)
        # the index of `a`
        LLVM.position!(builder, LLVM.at_end(loopa))
        ia = LLVM.phi!(builder, i64, "ia")
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, ia, N), unknown, bodya)
        LLVM.position!(builder, LLVM.at_end(bodya))
        va = LLVM.load!(builder, ptrT, LLVM.gep!(builder, types_t, types_g, [LLVM.ConstantInt(Int64(0)), ia]))
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, va, a), loopb, nexta)
        LLVM.position!(builder, LLVM.at_end(nexta))
        ia_next = LLVM.add!(builder, ia, LLVM.ConstantInt(Int64(1)))
        LLVM.br!(builder, loopa)
        append!(LLVM.incoming(ia), [(LLVM.ConstantInt(Int64(0)), entry), (ia_next, nexta)])
        # the index of `b`
        LLVM.position!(builder, LLVM.at_end(loopb))
        ib = LLVM.phi!(builder, i64, "ib")
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, ib, N), unknown, bodyb)
        LLVM.position!(builder, LLVM.at_end(bodyb))
        vb = LLVM.load!(builder, ptrT, LLVM.gep!(builder, types_t, types_g, [LLVM.ConstantInt(Int64(0)), ib]))
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, vb, b), lookup, nextb)
        LLVM.position!(builder, LLVM.at_end(nextb))
        ib_next = LLVM.add!(builder, ib, LLVM.ConstantInt(Int64(1)))
        LLVM.br!(builder, loopb)
        append!(LLVM.incoming(ib), [(LLVM.ConstantInt(Int64(0)), bodya), (ib_next, nextb)])
        # the bit of row `ib`, column `ia`
        LLVM.position!(builder, LLVM.at_end(lookup))
        k = LLVM.add!(builder, LLVM.mul!(builder, ib, N), ia)
        byte = LLVM.load!(builder, LLVM.Int8Type(), LLVM.gep!(builder, LLVM.ArrayType(LLVM.Int8Type(), length(bits)), bits_g,
                                                              [LLVM.ConstantInt(Int64(0)), LLVM.lshr!(builder, k, LLVM.ConstantInt(Int64(3)))]))
        shift = LLVM.trunc!(builder, LLVM.and!(builder, k, LLVM.ConstantInt(Int64(7))), LLVM.Int8Type())
        bit = LLVM.and!(builder, LLVM.lshr!(builder, byte, shift), LLVM.ConstantInt(Int8(1)))
        LLVM.ret!(builder, LLVM.zext!(builder, bit, i32))
        LLVM.position!(builder, LLVM.at_end(unknown))
        abort_message!(builder, mod, "<: with a type that is not in the binary is not supported in standalone binaries")
        LLVM.unreachable!(builder)
    end
    return
end

# Tables by type, which a program asks for what it can't work out of a type that it has when it runs: `fn(T)` is the
# value that was found for `T` when compiling, by a search of the types, and zero (or null) for a type that is not in the
# table. Made only for a program that asks.

# whether the program asks for the table of the function `name`
asks_for(mod::LLVM.Module, name::String) = haskey(LLVM.functions(mod), name) && LLVM.isdeclaration(LLVM.functions(mod)[name])

# the body of the function `name`, which returns `values[i]` (all of one LLVM type) for the type at `addresses[i]`
function define_type_lookup!(e, name::String, addresses::Vector{UInt}, values::Vector{LLVM.Constant}, value_t::LLVM.LLVMType)
    mod = e.mod
    fn = LLVM.functions(mod)[name]
    ptrT, i64 = LLVM.PointerType(), LLVM.Int64Type()
    n = length(addresses)
    types_t, values_t = LLVM.ArrayType(ptrT, n), LLVM.ArrayType(value_t, n)
    types_g = LLVM.GlobalVariable(mod, types_t, name * "_types")
    LLVM.initializer!(types_g, LLVM.ConstantArray(ptrT, LLVM.Constant[embed_ref!(e, addr) for addr in addresses]))
    LLVM.constant!(types_g, true)
    LLVM.linkage!(types_g, LLVM.API.LLVMPrivateLinkage)
    values_g = LLVM.GlobalVariable(mod, values_t, name * "_values")
    LLVM.initializer!(values_g, LLVM.ConstantArray(value_t, values))
    LLVM.constant!(values_g, true)
    LLVM.linkage!(values_g, LLVM.API.LLVMPrivateLinkage)
    LLVM.linkage!(fn, LLVM.API.LLVMLinkOnceODRLinkage)
    N = LLVM.ConstantInt(Int64(n))
    # (the call is declared by `@symbolcall`, with the argument and the result as pointers or as integers)
    rt = LLVM.return_type(LLVM.function_type(fn))
    returned(builder, v) = rt isa LLVM.IntegerType && value_t isa LLVM.PointerType ? LLVM.ptrtoint!(builder, v, rt) : v
    @dispose builder = LLVM.IRBuilder() begin
        entry, loop, body, next, hit, miss = (LLVM.BasicBlock(fn, s) for s in ("entry", "loop", "body", "next", "hit", "miss"))
        LLVM.position!(builder, LLVM.at_end(entry))
        t = only(LLVM.parameters(fn))
        LLVM.value_type(t) isa LLVM.IntegerType && (t = LLVM.inttoptr!(builder, t, ptrT))
        LLVM.br!(builder, loop)
        LLVM.position!(builder, LLVM.at_end(loop))
        i = LLVM.phi!(builder, i64, "i")
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, i, N), miss, body)
        LLVM.position!(builder, LLVM.at_end(body))
        v = LLVM.load!(builder, ptrT, LLVM.gep!(builder, types_t, types_g, [LLVM.ConstantInt(Int64(0)), i]))
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, v, t), hit, next)
        LLVM.position!(builder, LLVM.at_end(next))
        i_next = LLVM.add!(builder, i, LLVM.ConstantInt(Int64(1)))
        LLVM.br!(builder, loop)
        append!(LLVM.incoming(i), [(LLVM.ConstantInt(Int64(0)), entry), (i_next, next)])
        LLVM.position!(builder, LLVM.at_end(hit))
        value = LLVM.load!(builder, value_t, LLVM.gep!(builder, values_t, values_g, [LLVM.ConstantInt(Int64(0)), i]))
        LLVM.ret!(builder, returned(builder, value))
        LLVM.position!(builder, LLVM.at_end(miss))
        LLVM.ret!(builder, rt isa LLVM.IntegerType ? LLVM.ConstantInt(rt, 0) : LLVM.null(ptrT))
    end
    return true
end

# `static_type_name(T)`, the text of a type that a program prints when it runs (`runtime_type_text` in
# overrides/printing.jl): what Julia's `show` gives each type of the binary in this process (`host_string`, as for a type
# that is a constant)
function define_type_name_table!(e)
    asks_for(e.mod, "static_type_name") || return
    found = Tuple{UInt, String}[]
    for (addr, T) in embedded_types(e)
        text = type_text(T)
        text === nothing || push!(found, (addr, text))
    end
    names = private_strings!(e.mod, "static_type_name_", (text for (_, text) in found))
    return define_type_lookup!(e, "static_type_name", UInt[addr for (addr, _) in found], names, LLVM.PointerType())
end

# `static_type_hash(T)`, the `jl_type_hash` of a type that is not a `DataType` (`runtime_type_hash` in
# overrides/objectid.jl)
function define_type_hash_table!(e)
    asks_for(e.mod, "static_type_hash") || return
    found = embedded_types(e; kinds = (Union, UnionAll, Core.TypeofBottom))
    hashes = LLVM.Constant[LLVM.ConstantInt(reinterpret(Int64, ccall(:jl_type_hash, UInt, (Any,), T))) for (_, T) in found]
    return define_type_lookup!(e, "static_type_hash", UInt[addr for (addr, _) in found], hashes, LLVM.Int64Type())
end
