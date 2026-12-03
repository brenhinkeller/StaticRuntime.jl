# A minimal, libjulia-free runtime for statically compiled code, which is installed in the code
# that StaticCompiler generates by `link_runtime!` (see `llvm_postprocess` in `StaticRuntime.jl`).
#
# GPUCompiler lowers most of the Julia runtime interface to a small set of hooks
# (`gpu_gc_pool_alloc`, ...), but StaticCompiler compiles with `libraries=false`, so nothing
# defines them, and some other intrinsics (GC frames, `jl_alloc_genericmemory_unchecked`, ...)
# are left untouched. We define all of those here, so that code which allocates (`Vector`,
# `Dict`, `String`, boxes, closures, ...) links to a standalone binary.
#
# Policy: there is no garbage collector. Allocation is `malloc`/`calloc` and memory is never
# freed unless the program manages it itself (see `StaticTools.MallocArray`, Bumper, ...).

module Runtime

import StaticCompiler
using LLVM: LLVM, @dispose, run!
using LLVM.Passes: GlobalDCEPass
using StaticCompiler: isinttoptr, constant_address # from the pointer check

export link_runtime!, UnsupportedCodeError, LibraryCallError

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

## The target: The system and the architecture that the program that is being compiled is made for. The code of the runtime and of the overrides that differs between systems (the flags of
# `open`, the layout of `struct stat`, the names of functions of the C library) is chosen by these, by `if target_macos()`, and not by `@static if Sys.isapple()`, which is the
# host's, chosen when this package is compiled: a program for another system than the host's has the code of its own. While a program is compiled the calls of `target_system()`
# and `target_arch()` are constants for the inference (see `src/inference/dispatch.jl`), so the code for the other systems is not looked at, and not in the program; where they
# are called as Julia code they are the host's, unless `with_target` says another.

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

# the system of the host (the one place that it is found out: `host_system()` in cross.jl is made of it)
const HOST_SYSTEM = Sys.isapple() ? :macos : Sys.islinux() ? :linux : Sys.iswindows() ? :windows : :unknown
const TARGET_SYSTEM = Base.ScopedValues.ScopedValue{Symbol}(HOST_SYSTEM)
const TARGET_ARCH = Base.ScopedValues.ScopedValue{Symbol}(Sys.ARCH)
# whether the program is made for a target other than the host's (what the host has when the program is made, as the library that BLAS is in, is not what the program finds where it runs)
const TARGET_CROSS = Base.ScopedValues.ScopedValue{Bool}(false)
# for a program for Windows, whether its C library is the universal one (`ucrt`) and not `msvcrt` (see `windows_crt` in `cross.jl`): the streams and `printf` that StaticTools has are those of the one that is asked
const TARGET_UCRT = Base.ScopedValues.ScopedValue{Bool}(false)

"The system that the program is made for: `:macos`, `:linux`, ... (a constant while the program is compiled)"
@inline target_system() = TARGET_SYSTEM[]
"The architecture that the program is made for: `:aarch64`, `:x86_64`, ... (a constant while the program is compiled)"
@inline target_arch() = TARGET_ARCH[]
@inline target_macos() = target_system() === :macos
@inline target_windows() = target_system() === :windows
@inline target_wasm() = target_system() === :wasm
"For a program for Windows, whether its C library is the UCRT and not `msvcrt` (a constant while the program is compiled)"
@inline target_ucrt() = TARGET_UCRT[]
# the value for macOS, or the one for the other systems that this package has code for (Linux)
@inline target_choice(macos, other) = target_macos() ? macos : other
# the value for each of the systems that this package has code for
@inline target_value(macos, linux, windows) = target_macos() ? macos : target_windows() ? windows : linux

# Run `f` with the target of a compilation: `system` and `arch` as symbols
with_target(f, system::Symbol, arch::Symbol; cross::Bool = false, ucrt::Bool = false) = Base.ScopedValues.with(f, TARGET_SYSTEM => system, TARGET_ARCH => arch, TARGET_CROSS => cross, TARGET_UCRT => ucrt)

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
include("cfunctions_link.jl") # the wrappers of `@cfunction`, that call the functions of the program

# What this module finds out about the process that it is in (the addresses of its objects and the tags of its types,
# which are different in every process; the IR of the heap and of the loader, which refers to them) is kept for the
# process, and is found out again when a package that was precompiled is loaded: a package that makes a workload when it
# is compiled (see `src/precompile.jl`) has what the workload found out in its image, and that is the process that made
# it.
function forget_process_state!()
    PIPE_FDS .= -1 # (the descriptors of a pipe that was made by the process that compiled the package are numbers that mean nothing here, and are not closed: another file may have them)
    DATATYPE_TAG[] = TYPENAME_TAG[] = SVEC_TAG[] = SYMBOL_TAG[] = EMPTY_SVEC[] = 0
    empty!(HEAP_IR)
    LOADER_IR[] = ""
    return nothing
end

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

function link_runtime_resolving!(mod::LLVM.Module; strict::Bool = true, stub_errors::Bool = true, allow = (), gc = Sys.isapple() || Sys.islinux() ? :auto : false, libraries::Symbol = :system, bounded::Bool = false, optimize::Bool = false, cfunctions::AbstractVector{CFunctionRoot} = CFunctionRoot[], libraries_used::Base.RefValue{LibraryPlan} = Ref(LibraryPlan()), strip::Bool = false, known_objects::AbstractVector = Any[])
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
    define_exception_names!(e)
    finalizers = uses_finalizers(mod) # (before they are linked: see `link_finalizers!`)
    link_finalizers!(mod)
    resolve_lazy_lookups!(mod)
    define_aborting_functions!(mod)
    if stub_errors
        stubbed = stub_error_paths!(mod; allow)
        isempty(stubbed) || @debug "Code that needs the Julia runtime, and is only on the way to an error, was replaced by a stop with a message" count = length(stubbed) first = first(stubbed, 5) _id = :static_error_paths
    end
    if strict
        dynamic = dynamic_runtime_calls(mod; allow)
        addresses = UInt[]
        pointers = unresolved_pointer_uses(mod; addresses)
        isempty(dynamic) && isempty(pointers) || throw(UnsupportedCodeError(dynamic, pointers, isempty(dynamic) ? String[] : nonconst_globals(mod), dynamic_call_sites(mod, dynamic),
                                                                            describe_unresolved(e.failures, addresses)))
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
        link_ir!(mod, shim_ir())
        # (the tags that the shim writes, of `Float32` and of the types that have no small tag, are the addresses of the
        # types in this process: the objects of the types that the code compares them with are in the binary, so they
        # are the numbers of those)
        embed_type_numbers!(e)
        define_exception_names!(e) # (the shim reads the tables: see there)
    end
    linked |= link_blas!(mod, blas)
    linked |= link_libraries!(mod, library_plan; libraries)
    if gc === :auto # (the collector is in the program if it needs it: if something that it allocates is not allocated a finite number of times, or it has finalizers)
        gc = true
        if !finalizers && haskey(LLVM.functions(mod), "static_alloc")
            run!(GlobalDCEPass(), mod) # (what the program does not use does not count)
            allocation_is_finite(mod; bounded) && (gc = false)
        end
    end
    linked |= link_heap!(mod; gc, finalizers) # (the shim, and the code, call `static_alloc`)
    haskey(LLVM.functions(mod), "gpu_gc_pool_alloc") && inline_allocation!(mod, gc)
    linked && run!(GlobalDCEPass(), mod)
    inline_internal_functions!(mod; optimize)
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

# The functions that are rarely run: what is known to be so is the code on the way to an error (see `error_functions`),
# and the functions that Julia marks `cold` (the constructors of the exceptions, what throws) or `noreturn`, with those
# that are only called from them. A path that is rarely run and returns is not here (it can be that, and not an error):
# this is what is known, and not all that is cold.
function cold_functions(mod::LLVM.Module)
    marked = Set{LLVM.Function}(fn for fn in LLVM.functions(mod) if !LLVM.isdeclaration(fn) &&
                                any(a -> a in collect(LLVM.function_attributes(fn)), (LLVM.EnumAttribute("cold"), LLVM.EnumAttribute("noreturn"))))
    return error_functions(mod, Dict{LLVM.Function,Set{LLVM.BasicBlock}}(); seeds = marked)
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

function inline_internal_functions!(mod::LLVM.Module; optimize::Bool = false)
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
    if optimize
        drop_type_based_aliasing!(mod)
        run!("default<O2>", mod)
        run!(GlobalDCEPass(), mod)
    end
    return
end

end # module Runtime
