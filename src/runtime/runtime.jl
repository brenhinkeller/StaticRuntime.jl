# A minimal, libjulia-free runtime for statically compiled code, which is installed in the code
# that StaticCompiler generates by `link_runtime!` (see `llvm_postprocess` in `StaticRuntime.jl`).
#
# GPUCompiler lowers most of the Julia runtime interface to a small set of hooks
# (`gpu_gc_pool_alloc`, ...), but StaticCompiler compiles with `libraries=false`, so nothing
# defines them, and some other intrinsics (GC frames, `jl_alloc_genericmemory_unchecked`, ...)
# are left untouched. We define all of those here, so that code which allocates (`Vector`,
# `Dict`, `String`, boxes, closures, ...) links to a standalone binary.
#
# Memory is that of a heap of the program's own (`heap.jl`), which has a conservative mark and sweep garbage collector. Whether a program has the collector is the `gc` option
# (by default, `:auto`: if something is allocated that is not allocated a finite number of times); without it, nothing is freed unless the program does that itself
# (`StaticTools.MallocArray`, Bumper, ...).
#
# The files of this module are the code that is compiled into programs (the heap, the shim) and what links it to the module of a program. For WebAssembly, the host
# that a program runs on, in JavaScript, is in `wasm/` (it is not part of this Julia module).

module Runtime

import StaticCompiler
import StaticTools
using LLVM: LLVM, @dispose, run!
using LLVM.Passes: GlobalDCEPass, MergeFunctionsPass
using StaticCompiler: isinttoptr, constant_address # from the pointer check

export link_runtime!, merge_functions!, allow_contraction!, allow_reassociation!, UnsupportedCodeError, LibraryCallError

# LLVM helpers

# The text of a constant C string global, or `nothing`
function constant_cstring(g)
    g isa LLVM.GlobalVariable || return nothing
    init = LLVM.initializer(g)
    init isa LLVM.ConstantDataArray || return nothing
    bytes = UInt8[convert(Int, e) for e in init.elements]
    return String(bytes[1:something(findfirst(==(0x00), bytes), length(bytes) + 1) - 1])
end

# The module that `ir` (text) is, given the data layout and the triple of `mod`, linked into it (which consumes it); `adjust!(part)` can change it first
function link_ir!(mod::LLVM.Module, ir::AbstractString; adjust! = identity)
    part = parse(LLVM.Module, ir)
    LLVM.datalayout!(part, LLVM.datalayout(mod))
    LLVM.triple!(part, LLVM.triple(mod))
    adjust!(part)
    LLVM.link!(mod, part)
    return mod
end

# The function `name` of the module, declared (with the type `ftype`) if the module does not have it yet
function declare!(mod::LLVM.Module, name::AbstractString, ftype::LLVM.FunctionType)
    fns = LLVM.functions(mod)
    return haskey(fns, name) ? fns[name] : LLVM.Function(mod, name, ftype)
end

# `static_errputs(message)` (to the standard error) and `exit(1)` at the position of `builder`: what a program says when it reaches what it can't do. `message`
# is the text, or a pointer to a C string.
function abort_message!(builder::LLVM.IRBuilder, mod::LLVM.Module, message)
    errputs_t = LLVM.FunctionType(LLVM.VoidType(), [LLVM.PointerType()])
    exit_t = LLVM.FunctionType(LLVM.VoidType(), [LLVM.Int32Type()])
    text = message isa AbstractString ? LLVM.globalstring_ptr!(builder, message) : message
    LLVM.call!(builder, errputs_t, declare!(mod, "static_errputs", errputs_t), [text])
    LLVM.call!(builder, exit_t, declare!(mod, "exit", exit_t), [LLVM.ConstantInt(Int32(1))])
    return
end

## Failures that are an answer
#
# What is asked of reflection, of the code of a package or of the user's hooks, or of a tool of the system can fail, and the failure is then the answer (there is no method, the library is not there):
# those are `attempt`s. A failure is not an interruption: `InterruptException` (Ctrl-C) is not an answer to anything, and is always thrown on, so that a compilation, or a test that tries a program, can be stopped.
rethrow_interrupt(e) = e isa InterruptException && rethrow(e)

"`f()`, or `default` if it throws (see `rethrow_interrupt`)"
function attempt(f, default = nothing)
    try
        return f()
    catch e
        rethrow_interrupt(e)
        return default
    end
end

using ..StaticRuntime: System, MacOS, Linux, Windows, WebAssembly, host_system, host_system_symbol, system_symbol

# What this module finds out about the process that it is in, as it is first asked for: the addresses of its objects and the tags of its types, which are different in every process, and the IR of the heap and of
# the loader, which refers to them. One value, which `forget_process_state!` replaces, so that no part of it can be left behind.
Base.@kwdef mutable struct ProcessCache
    pipe::Vector{Cint} = Cint[-1, -1]        # (the pipe that `safe_load` reads through: see objects.jl)
    datatype_tag::UInt = 0                   # the tag of `DataType` objects
    typename_tag::UInt = 0                   # the tag of `TypeName` objects
    svec_tag::UInt = 0                       # the tag of `svec`s
    symbol_tag::UInt = 0                     # the tag of symbols
    empty_svec::UInt = 0                     # the address of the empty `svec()`
    tag_types::Union{Nothing, Dict{UInt, Any}} = nothing # the types of the tags, while the constants of a program are embedded (see constants.jl)
    heap_ir::Dict{Tuple{Bool, Bool}, String} = Dict{Tuple{Bool, Bool}, String}() # (see `heap_ir` in heap_link.jl)
    loader_ir::String = ""                   # (see `loader_ir` in libraries.jl)
end
const PROCESS = Ref(ProcessCache())
process_cache() = PROCESS[]

include("heap.jl")        # the allocator and the collector, in Julia (compiled into the program)
include("shims.jl")       # the runtime in LLVM IR, and the functions that a program may call
include("strict.jl")      # what is refused, and what aborts
include("objects.jl")     # the objects of this process, as they are in memory
include("embedder.jl")    # copying them into the binary
include("constants.jl")   # finding the constants of a module, and embedding them
include("types.jl")       # `getfield`, `<:` and `isa` at run time
include("heap_link.jl")   # allocation and the collector, linked
include("loader.jl")      # the functions of libraries, found when the program needs them
include("libraries.jl")   # the functions of libraries that are called by their library: libm, BLAS, and the others loaded when the program runs
include("contract.jl")    # `ffp_contract`: the fusing of multiplications and additions in the code of the author
include("cfunctions_link.jl") # the wrappers of `@cfunction`, that call the functions of the program

# What the process that compiled the package found out is in its image (a package that makes a workload when it is compiled, see `src/precompile.jl`), and means nothing in the process that loads it
forget_process_state!() = (PROCESS[] = ProcessCache(); nothing)

# Define the runtime functions that `mod` calls but does not define. The module has the addresses of objects of this
# process in it, and `link_runtime!` copies the objects that they are the addresses of into the binary, reading them as
# memory (`embed_constants!`). An object that nothing in Julia refers to any more is not one that can be copied: its
# memory is free, and may be that of another object. The objects of a program are the constants that its code refers to,
# which Julia keeps, and what the code made when it was compiled: that is kept by the compilation that is going on, but
# what is on the way (not yet a reference of what is kept) is not seen by the collector. There are no collections while
# the addresses are being resolved, so an address that is read is of the object that it was.
function link_runtime!(mod::LLVM.Module; kwargs...)
    was_enabled = GC.enable(false)
    try
        return link_runtime_resolving!(mod; kwargs...)
    finally
        was_enabled && GC.enable(true)
    end
end

# Julia on a Windows host makes `try` a call of `ijl_setjmp(buf)` (the function of its own runtime), where on the other systems it is `sigsetjmp(buf, 0)`, which is what the handlers of the runtime of this package are made for (a `throw` is
# `siglongjmp`). The call is made the one that the other hosts have; the same buffer, and the value of it is the same (0, and what `throw` gives).
function rename_julia_setjmp!(mod::LLVM.Module)
    for name in ("ijl_setjmp", "jl_setjmp")
        haskey(LLVM.functions(mod), name) || continue
        old = LLVM.functions(mod)[name]
        ptr, i32 = LLVM.PointerType(), LLVM.IntType(32)
        sigsetjmp = haskey(LLVM.functions(mod), "sigsetjmp") ? LLVM.functions(mod)["sigsetjmp"] : LLVM.Function(mod, "sigsetjmp", LLVM.FunctionType(i32, [ptr, i32]))
        push!(LLVM.function_attributes(sigsetjmp), LLVM.EnumAttribute("returns_twice"))
        for use in collect(LLVM.uses(old))
            call = LLVM.user(use)
            call isa LLVM.CallBase || continue
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.before(call))
                replacement = LLVM.call!(builder, LLVM.function_type(sigsetjmp), sigsetjmp, LLVM.Value[first(LLVM.operands(call)), LLVM.ConstantInt(i32, 0)])
                LLVM.replace_uses!(call, replacement)
                LLVM.erase!(call)
            end
        end
        isempty(collect(LLVM.uses(old))) && LLVM.erase!(old)
    end
    return mod
end

function link_runtime_resolving!(mod::LLVM.Module; system::System = host_system(), arch::Symbol = Sys.ARCH, nthreads::Int = 0, strict::Bool = true, allow = (), gc = Sys.isapple() || Sys.islinux() ? :auto : false, libraries::Symbol = :system, bounded::Bool = false, machine = nothing, optimize::Union{Bool, Symbol} = false, align_loops::Int = 0, cfunctions::AbstractVector{CFunctionRoot} = CFunctionRoot[], libraries_used::Base.RefValue{LibraryPlan} = Ref(LibraryPlan()), strip::Bool = false, known_objects::AbstractVector = Any[], random_numbers::Bool = false)
    # (`libraries = :error`: what the program calls of libraries is said now, before the lookups are resolved, with where in the Julia code it is)
    if libraries === :error
        calls = library_calls(mod)
        isempty(calls) || throw(LibraryCallError(calls))
    end
    rename_julia_setjmp!(mod)
    link_cfunctions!(mod, cfunctions) && run!(GlobalDCEPass(), mod)
    blas = resolve_blas_lookups!(mod) # (before what they are given is embedded)
    library_plan = resolve_library_lookups!(mod; libraries)
    libraries_used[] = library_plan # (for what `libraries = :bundle` copies, when the program has been compiled)
    drop_ignorable_calls!(mod)
    define_field_index!(mod)
    define_subtype_builtins!(mod)
    null_methoderror_arguments!(mod)
    locate_runtime_errors!(mod)
    stub_cancel_handlers!(mod)
    e = ObjectEmbedder(mod, Dict())
    define_well_known_objects!(e)
    lower_gc_frames!(mod)
    drop_invariant_root_loads!(mod) # (the slots of the frames are written after they are zeroed: see there)
    gc === false || classify_allocations!(mod)
    queries = subtype_queries(mod)
    embed_constants!(e; known_objects)
    clamp_embedded_alignment!(mod) # (the alignment of the accesses was found from the addresses of the objects in this process: see there)
    queries === nothing ? define_subtype_table!(e) : define_subtype!(e, queries)
    define_type_name_table!(e)
    define_type_hash_table!(e)
    define_exception_names!(e)
    finalizers = uses_finalizers(mod) # (before they are linked: see `link_finalizers!`)
    link_finalizers!(mod)
    resolve_lazy_lookups!(mod, system)
    define_aborting_functions!(mod)
    stubbed = stub_error_paths!(mod; allow)
    isempty(stubbed) || @debug "Code that needs the Julia runtime, and is only on the way to an error, was replaced by a stop with a message" count = length(stubbed) first = first(stubbed, 5) _id = :static_error_paths
    if strict
        dynamic = dynamic_runtime_calls(mod; allow)
        addresses = UInt[]
        pointers = unresolved_pointer_uses(mod; addresses)
        isempty(dynamic) && isempty(pointers) || throw(UnsupportedCodeError(dynamic, pointers, isempty(dynamic) ? String[] : nonconst_globals(mod), dynamic_call_sites(mod, dynamic),
                                                                            describe_unresolved(e.failures, addresses), parentmodule(@__MODULE__).unsplit_calls()))
    end
    say_dangling_pointers(e)
    strip && LLVM.strip_debuginfo!(mod) # (what refusing the code needed it for is done: see `StaticRuntime.jl`)
    define_dynamic_stubs!(mod)
    needed = filter(RUNTIME_SHIM_FUNCTIONS) do name
        haskey(LLVM.functions(mod), name) && LLVM.isdeclaration(LLVM.functions(mod)[name])
    end
    linked = !isempty(needed)
    if linked
        well_known_object!(e, "jl_nothing", nothing) # (the shim refers to it, from the task)
        link_ir!(mod, shim_ir(nthreads, system; random_numbers))
        # (the tags that the shim writes, of `Float32` and of the types that have no small tag, are the addresses of the
        # types in this process: the objects of the types that the code compares them with are in the binary, so they
        # are the numbers of those)
        embed_type_numbers!(e)
        define_exception_names!(e) # (the shim reads the tables: see there)
    end
    linked |= link_task_switch!(mod, system, arch)
    nthreads >= 2 && gc !== false && declare_heap_sync!(mod) # (the heap, which is linked below, waits and wakes with them)
    linked |= link_thread_sync!(mod, system, arch)
    linked |= link_blas!(mod, blas, system)
    linked |= link_libraries!(mod, library_plan; libraries, system)
    if gc === :auto # (the collector is in the program if it needs it: if something that it allocates is not allocated a finite number of times, or it has finalizers)
        gc = true
        if !finalizers && haskey(LLVM.functions(mod), "static_alloc")
            run!(GlobalDCEPass(), mod) # (what the program does not use does not count)
            allocation_is_finite(mod; bounded) && (gc = false)
        end
    end
    nthreads >= 2 && gc !== false && wrap_blocking_calls!(mod) # (before the heap is linked: the calls that it makes are not wrapped)
    linked |= link_heap!(mod; gc, finalizers, system, stacks = nthreads >= 1 && !(system isa WebAssembly), threads = nthreads >= 2)
    nthreads >= 2 && (linked |= link_thread_sync!(mod, system, arch)) # (again: the heap, which was linked now, waits and wakes with them) # (the shim, and the code, call `static_alloc`)
    haskey(LLVM.functions(mod), "gpu_gc_pool_alloc") && inline_allocation!(mod, gc)
    linked && run!(GlobalDCEPass(), mod)
    inline_internal_functions!(mod; optimize, align_loops, machine)
    hide_shared_definitions!(mod)
    return mod
end

# What the program defines as a weak or common symbol (the functions of the shims, which every module has its own of) is hidden: a library that is loaded with another one in a process is bound by the loader to
# the definition of the first, if the symbol is one that can be shared, and its strings, its exceptions and its allocator would be those of the other library.
function hide_shared_definitions!(mod::LLVM.Module)
    shared = (LLVM.API.LLVMLinkOnceAnyLinkage, LLVM.API.LLVMLinkOnceODRLinkage, LLVM.API.LLVMWeakAnyLinkage, LLVM.API.LLVMWeakODRLinkage, LLVM.API.LLVMCommonLinkage)
    for g in Iterators.flatten((LLVM.functions(mod), LLVM.globals(mod)))
        LLVM.isdeclaration(g) && continue
        LLVM.linkage(g) in shared && LLVM.visibility!(g, LLVM.API.LLVMHiddenVisibility)
    end
    return mod
end

# The functions of the program are internal to it when this runs, and not when they were optimized (they are exported by
# the module of StaticCompiler until it is done): a function that is called from one place was then not inlined,
# whatever its size, and what is made of calls to it (`pow`, which calls the function of the logarithm and gets two
# numbers back through memory) was up to twice as slow as in Julia. The inliner is run again, for the functions that are
# now local (`noinline` and the functions that call `sigsetjmp` are not inlined by it). With `optimize = true` the
# optimizer's pipeline (`O2`) is run on the whole module as well, which has what it could not do before: the functions
# that are local can have their arguments and results changed, and what is known of the calls of the runtime (the
# allocator) is used. (`fib` is 30% faster, the allocation of the binary trees 4%, and the strings of the string program
# 9%: the code of a math function can be 8% slower; see the benchmarks in the manual.) It is not the default: on CI,
# programs that crashed on Linux (`rand(Int)`), added up `Float16` in another order than Julia does, and had more of the
# raw pointers that StaticCompiler warns about, with it. It needs `drop_invariant_root_loads!` and
# `drop_type_based_aliasing!`: see there.
#
# Type-based aliasing information (`!tbaa`) says which loads and stores cannot
# be of the same memory. In Julia's IR it is true, and the passes that ran on it used it. It is not after the inliner
# and the passes that follow it have changed that IR: a load of an immutable tuple (`jtbaa_const`) of a copy that a
# `memcpy` made (`jtbaa_field`) was taken to be of memory that nothing wrote, which is `undef`, and `GVN` made of
# `dynamic_width || dynamic_precision`, of the `@printf` of two things into a file, `true`. The aliasing is dropped
# before the pipeline (the information of scopes, `!alias.scope` and `!noalias`, is kept).
function drop_type_based_aliasing!(mod::LLVM.Module)
    ctx = LLVM.context(mod)
    ids = [LLVM.API.LLVMGetMDKindIDInContext(ctx, k, length(k)) for k in ("tbaa", "tbaa.struct")]
    for fn in LLVM.functions(mod), bb in LLVM.blocks(fn), inst in LLVM.instructions(bb), id in ids
        LLVM.API.LLVMSetMetadata(inst, id, C_NULL)
    end
    return
end

# The address of a global and a number of bytes, from a constant that is made of them: `ptrtoint (getelementptr (i8, @g, 16))`, and `add`s of it. (`nothing`: it is not of that kind)
function global_offset(c::LLVM.Value)
    c isa LLVM.GlobalVariable && return (c, 0)
    c isa LLVM.ConstantExpr || return nothing
    ops = LLVM.operands(c)
    opcode = LLVM.opcode(c)
    if opcode == LLVM.API.LLVMPtrToInt
        return global_offset(ops[1])
    elseif opcode == LLVM.API.LLVMAdd && ops[2] isa LLVM.ConstantInt
        base = global_offset(ops[1])
        return base === nothing ? nothing : (base[1], base[2] + convert(Int, ops[2]))
    elseif opcode == LLVM.API.LLVMGetElementPtr && length(ops) == 2 && ops[2] isa LLVM.ConstantInt &&
           LLVM.API.LLVMGetGEPSourceElementType(c) == LLVM.IntType(8).ref
        base = global_offset(ops[1])
        return base === nothing ? nothing : (base[1], base[2] + convert(Int, ops[2]))
    end
    return nothing
end

# The optimizer folds the address of a part of a global into `inttoptr (add (ptrtoint (getelementptr (i8, @g, 16)), 24))`, which is what it is for the linker, and is what a raw address looks like to the check of
# StaticCompiler (it warns that the code has pointers in it, which it has not). It is written back as the `getelementptr` that it is.
function restore_global_offsets!(mod::LLVM.Module)
    for fn in LLVM.functions(mod), bb in LLVM.blocks(fn), inst in LLVM.instructions(bb)
        ops = LLVM.operands(inst)
        for i in eachindex(ops)
            op = ops[i]
            op isa LLVM.ConstantExpr && LLVM.opcode(op) == LLVM.API.LLVMIntToPtr || continue # (`isinttoptr` makes a string of each constant)
            found = global_offset(LLVM.operands(op)[1])
            found === nothing && continue
            global_var, offset = found
            # (not `inbounds`: the sum had no such rule, and an address that is out of the global would be poison)
            # (the types are in the context that the module is made in, which is the current one)
            ops[i] = LLVM.const_gep(LLVM.IntType(8), global_var, [LLVM.ConstantInt(LLVM.IntType(64), offset)])
        end
    end
    return
end

# The functions that are rarely run: what is known to be so is the code on the way to an error (see `error_functions`),
# and the functions that Julia marks `cold` (the constructors of the exceptions, what throws) or `noreturn`, with those
# that are only called from them. A path that is rarely run and returns is not here (it can be that, and not an error):
# this is what is known, and not all that is cold.
function cold_functions(mod::LLVM.Module)
    entries = entry_functions(mod)
    marked = Set{LLVM.Function}(fn for fn in LLVM.functions(mod) if !LLVM.isdeclaration(fn) && !(fn in entries) &&
                                any(a -> a in collect(LLVM.function_attributes(fn)), (LLVM.EnumAttribute("cold"), LLVM.EnumAttribute("noreturn"))))
    return error_functions(mod, Dict{LLVM.Function, Set{LLVM.BasicBlock}}(); seeds = marked, entries)
end

# The functions that are where the code of the program begins, and never return, so that all of what they do is on a path to an `unreachable`, as an error is: the target of a `@cfunction` (which the entry point
# calls where it can't be reached, to keep it), and what only those call and do not return from: a task begins in one, and the code of the task is the program, not the way to an error.
function entry_functions(mod::LLVM.Module)
    noreturn = LLVM.EnumAttribute("noreturn")
    entries = Set{LLVM.Function}(fn for fn in LLVM.functions(mod) if !LLVM.isdeclaration(fn) && startswith(LLVM.name(fn), "julia_cfunction_target_"))
    sites = Dict{LLVM.Function, Vector{LLVM.Instruction}}()
    for fn in LLVM.functions(mod)
        LLVM.isdeclaration(fn) && continue
        fn in entries && continue
        noreturn in collect(LLVM.function_attributes(fn)) || continue
        list = call_sites(fn)
        list === nothing || isempty(list) || (sites[fn] = list)
    end
    changed = true
    while changed
        changed = false
        for (fn, list) in sites
            fn in entries && continue
            all(inst -> LLVM.parent(LLVM.parent(inst)) in entries, list) || continue
            push!(entries, fn)
            changed = true
        end
    end
    return entries
end

# The code that is rarely run is optimized for size (`optsize` and `minsize`, as `-Oz` does): the code that runs only to
# stop with an error is 10% of the code of a program that prints, parses or sorts, and nothing waits for it. (The
# machine outliner of AArch64 runs on the functions that are `minsize`.) The rest of the program is not: the same for
# all of it takes 12 to 34% more time.
function optimize_cold_for_size!(mod::LLVM.Module)
    cold = cold_functions(mod)
    for fn in LLVM.functions(mod)
        LLVM.isdeclaration(fn) && continue
        fn in cold || continue
        push!(LLVM.function_attributes(fn), LLVM.EnumAttribute("optsize"))
        push!(LLVM.function_attributes(fn), LLVM.EnumAttribute("minsize"))
    end
    return
end

# The innermost loops start at a multiple of `bytes` (`align_loops`): the loop that is the hot part of a program is a few lines of the instruction cache, and where it starts in them is not a thing that the code
# generator is told, so that the same loop could run a few percent faster or slower for what comes before it (a loop of random numbers: 0.38 and 0.37 s). That is the metadata `llvm.loop.align` of the loop, which
# the code generator looks at. The padding is at most `bytes - 1` bytes for a loop.
function align_innermost_loops!(mod::LLVM.Module, bytes::Int)
    ispow2(bytes) || throw(ArgumentError("`align_loops` is a power of two, not $bytes"))
    pass = LLVM.LoopPass("static-align-loop", loop -> align_loop!(loop, bytes); analyses = false)
    LLVM.@dispose pb = LLVM.PassBuilder() begin
        LLVM.register!(pb, pass)
        LLVM.add!(pb, "function(loop(static-align-loop))")
        LLVM.run!(pb, mod)
    end
    return
end

# (a loop ID is the node `!{!self, properties...}`: the one that the loop has already, without an alignment of its own, and the new one)
function align_loop!(loop::LLVM.Loop, bytes::Int)
    isempty(loop.subloops) || return false
    old = LLVM.loop_id(loop)
    kept = old === nothing ? LLVM.Metadata[] : filter(p -> !is_align_property(p), collect(LLVM.operands(old))[2:end])
    align = LLVM.MDNode([LLVM.MDString("llvm.loop.align"), LLVM.Metadata(LLVM.ConstantInt(Int32(bytes)))])
    id = LLVM.MDNode([nothing; kept; align]; distinct = true)
    id.operands[1] = id
    LLVM.loop_id!(loop, id)
    return true
end

function is_align_property(p)
    p isa LLVM.MDNode || return false
    ops = LLVM.operands(p)
    return !isempty(ops) && ops[1] isa LLVM.MDString && convert(String, ops[1]) == "llvm.loop.align"
end

# The machine that the optimizer is told of (`machine` is that of the target: its triple, CPU and features), so that its vectorizers know the vector registers and what the instructions cost: without it
# a pass of the optimizer vectorizes nothing, and a loop that is made vectorizable by the inlining (a call of a small function that was not inlined before, `sec(x)`) stays scalar. Nothing for a target that
# Julia's LLVM has no code generator for (there it is as it was).
function with_optimizer_machine(f, machine)
    (machine === nothing || !StaticCompiler.julia_llvm_has(machine.triple)) && return f(nothing)
    tm = LLVM.TargetMachine(LLVM.Target(; triple = machine.triple), machine.triple; cpu = machine.cpu, features = machine.features)
    try
        return f(tm)
    finally
        LLVM.dispose(tm)
    end
end

function inline_internal_functions!(mod::LLVM.Module; optimize::Union{Bool, Symbol} = false, align_loops::Int = 0, machine = nothing)
    # Only the functions that are internal: the others (`static_alloc` of the heap, the loader of BLAS, ...) are the
    # runtime, which is called and was not inlined before; inlining `static_alloc` into every allocation of a program,
    # with its slow paths, made programs crash (the one that calls BLAS, on the machines of CI).
    kept = LLVM.Function[]
    noinline = LLVM.EnumAttribute("noinline")
    for fn in LLVM.functions(mod)
        LLVM.isdeclaration(fn) && continue
        LLVM.linkage(fn) in (LLVM.API.LLVMInternalLinkage, LLVM.API.LLVMPrivateLinkage) && continue
        any(==(noinline), collect(LLVM.function_attributes(fn))) && continue
        push!(LLVM.function_attributes(fn), noinline)
        push!(kept, fn)
    end
    try
        run!("cgscc(inline),function(sroa,instcombine<no-verify-fixpoint>,simplifycfg)", mod)
    finally
        for fn in kept
            delete!(LLVM.function_attributes(fn), noinline)
        end
    end
    run!(GlobalDCEPass(), mod)
    optimize_cold_for_size!(mod)
    if optimize !== false
        drop_type_based_aliasing!(mod)
        # (Without the SLP vectorizer, which the pipeline of the first stage has run already on what it sees as worth it: after the inlining it finds sums of loads that are not, and makes them a
        # gather and a reduction of a vector, which is slower than a few loads and additions when what follows is a branch that cannot be predicted: `ising` was a third slower. It is the cost threshold
        # of the vectorizer that is set, as the option of the pass builder for it is not taken into account by `default<O2>`. That is a setting of LLVM as a whole, and it is put back to LLVM's own (0) when this is done: compilations are made one
        # at a time (`COMPILATION_LOCK`), so no other pass runs while it is set)
        # (And the loops are unrolled completely up to the cost of `O3`, 300 and not 150, which is the one thing of `O3` that makes the n-body program twice as fast as with `O2`: the loops over the five bodies are
        # unrolled, and what they read and write is in registers. The rest of `O3` makes `fib` 15% slower, so it is the `O2` pipeline that is run, with this: the threshold is LLVM's, put back to its own after, as above)
        LLVM.clopts("-slp-threshold=1000000")
        LLVM.clopts("-unroll-threshold=300")
        try
            with_optimizer_machine(machine) do tm
                pipeline = optimize === :O3 ? "default<O3>" : "default<O2>"
                tm === nothing ? run!(pipeline, mod) : run!(pipeline, mod, tm)
            end
        finally
            LLVM.clopts("-slp-threshold=0")
            LLVM.clopts("-unroll-threshold=150")
        end
        run!(GlobalDCEPass(), mod)
        restore_global_offsets!(mod)
    end
    align_loops > 0 && align_innermost_loops!(mod, align_loops)
    return
end

end # module Runtime
