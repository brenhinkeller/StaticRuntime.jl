# Type tags.
#
# Every object in Julia has a *type tag*, the word before it, which is what `typeof`, `isa`, and
# dynamic dispatch look at: for a type that is one of the few builtin ones (`Int64`, `String`, `Symbol`, ...)
# it is a small number, which is the position of the type in `jl_small_typeof`, and for any other type it is
# the address of the type object. Compiled code that checks the type of an object compares the tag with
# these (as numbers: for the code that we compile, those of the Julia that compiled it).
#
# So the objects that the program makes need the tag, which is written by whoever makes the object. For
# most that is the code that Julia generated (`julia.gc_alloc_bytes`, and the runtime functions of
# `runtime/shims.jl`), but the allocations that GPUCompiler lowers (`julia.gc_alloc_obj`, which most objects of
# user types are) lose the type, since only the size is needed for allocating. A pass before that lowering
# writes the tag.

using LLVM: LLVM, @dispose
using StaticCompiler: StaticCompiler, isinttoptr, constant_address
using GPUCompiler: GPUCompiler

# the tag of the objects of the type at address `addr`: the position of the type in `jl_small_typeof`
# (times 8), if it is in there, and its address otherwise
function type_tag(addr::UInt)
    table = cglobal(:jl_small_typeof, Ptr{Ptr{Cvoid}})
    for i in 0:127
        unsafe_load(table, i + 1) == Ptr{Cvoid}(addr) && return Int64(i << 3)
    end
    return Int64(addr)
end

# Write the type tag of each of the objects that the allocation intrinsic `julia.gc_alloc_obj(ptls, size, type)` makes,
# in the 8 bytes before the object (which is where the tag goes: the runtime allocates a header for them). The global
# that stands for the type at `addr` while the code is optimized (see below, and `resolve_type_placeholders!`)
function type_placeholder(mod::LLVM.Module, addr::UInt)
    name = string(Runtime.TYPE_PLACEHOLDER, string(addr, base = 16))
    g = get(LLVM.globals(mod), name, nothing)
    if g === nothing
        g = LLVM.GlobalVariable(mod, LLVM.Int8Type(), name)
        LLVM.linkage!(g, LLVM.API.LLVMExternalLinkage)
        LLVM.visibility!(g, LLVM.API.LLVMHiddenVisibility)
    end
    return g
end

function tag_allocations!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    haskey(fns, "julia.gc_alloc_obj") || return false
    changed = false
    for use in collect(LLVM.uses(fns["julia.gc_alloc_obj"]))
        call = LLVM.user(use)
        call isa LLVM.CallInst || continue
        typ = LLVM.operands(call)[3]
        addr = Runtime.constant_object_address(typ) # (a type, as a constant)
        known = addr !== nothing
        @dispose builder = LLVM.IRBuilder() begin
            obj = call
            # an object that can't refer to others is allocated as such (the lowering that would follow allocates them
            # all alike)
            if known && Runtime.object_type(addr) === DataType &&
               Runtime.type_pointerfree(unsafe_pointer_to_objref(Ptr{Cvoid}(addr)))
                ftype = LLVM.FunctionType(LLVM.value_type(call), [LLVM.Int64Type()])
                atomic = Runtime.declare!(mod, "gpu_gc_pool_alloc_atomic", ftype)
                LLVM.position!(builder, LLVM.before(call))
                obj = LLVM.call!(builder, ftype, atomic, [LLVM.operands(call)[2]])
                LLVM.replace_uses!(call, obj)
                LLVM.erase!(call)
            end
            LLVM.position!(builder, LLVM.after(obj))
            tag = if known
                t = type_tag(addr)
                # (a builtin type has a small number as its tag; the others the address of the type, which is the type
                # in the binary)
                t == Int64(addr) ? LLVM.const_ptrtoint(type_placeholder(mod, addr), LLVM.Int64Type()) : LLVM.ConstantInt(t)
            else
                LLVM.ptrtoint!(builder, typ, LLVM.Int64Type()) # a type that is only known when running
            end
            slot = LLVM.gep!(builder, LLVM.Int8Type(), obj, [LLVM.ConstantInt(Int64(-8))])
            LLVM.store!(builder, tag, slot)
        end
        changed = true
    end
    return changed
end

# (the passes and pass builders of LLVM.jl have been renamed: `PassBuilder` is `NewPMPassBuilder`, ...)
const PassBuilder = isdefined(LLVM, :NewPMPassBuilder) ? LLVM.NewPMPassBuilder : LLVM.PassBuilder
const ModulePassManager = isdefined(LLVM, :NewPMModulePassManager) ? LLVM.NewPMModulePassManager : LLVM.ModulePassManager
const ModulePass = isdefined(LLVM, :NewPMModulePass) ? LLVM.NewPMModulePass : LLVM.ModulePass

const TagAllocationsPass = ModulePass("StaticTagAllocations", tag_allocations!)

# The addresses of type objects that the code that Julia generates compares the tags of objects with (`isa`, `typeof`),
# and passes on, as numbers, are those of this process, which are not those in the binary (where the types are objects
# that are copied into it: see `embed_constants!`). They are replaced after the code is optimized. But LLVM does
# arithmetic with such numbers while it optimizes: a chain of tests of a tag against types becomes a `switch` on `(tag +
# C)` rotated, where `C` and the numbers of the cases are those of the *addresses of this process*, and what the
# arithmetic gives for the tags of the binary is another thing. So the addresses are not numbers when it is optimized:
# before that, each is a global that is declared (`static_type_<address>`), whose address LLVM can't know, and
# `embed_constants!` makes them the objects.
function placeholder_type_constants!(mod::LLVM.Module)
    i64 = LLVM.Int64Type()
    placeholder(addr::UInt) = type_placeholder(mod, addr)
    changed = false
    # the tags that are compared, stored and passed on as numbers
    for (addr, uses) in Runtime.type_number_constants(mod)
        number = LLVM.const_ptrtoint(placeholder(addr), i64)
        for (inst, i) in uses
            LLVM.operands(inst)[i] = number
        end
        changed = true
    end
    # the types that are pointers, in the code and in the initializers of the globals that it loads them from (which
    # LLVM folds into the code: a type is a `private constant` global that holds its address)
    nodes = Dict{UInt, Vector{LLVM.Value}}()
    for (addr, ops) in Runtime.inttoptr_constants(mod)
        append!(get!(Vector{LLVM.Value}, nodes, addr), ops)
    end
    for g in LLVM.globals(mod)
        LLVM.isdeclaration(g) && continue
        init = LLVM.initializer(g)
        init === nothing && continue
        for node in Runtime.inttoptr_nodes(init)
            addr = constant_address(node)
            addr === nothing && continue
            push!(get!(Vector{LLVM.Value}, nodes, UInt(addr)), node)
        end
    end
    for (addr, ops) in nodes
        Runtime.object_type(addr) === DataType || continue
        ph = placeholder(addr)
        for op in ops
            LLVM.replace_uses!(op, ph)
        end
        changed = true
    end
    return changed
end

const TypeConstantsPass = ModulePass("StaticTypeConstants", placeholder_type_constants!)

# The LLVM pipeline of our compilations: what GPUCompiler runs, with what we change in it (the jobs whose parameters are
# `OverridesParams`; StaticCompiler's own are not changed).
#
# * The vectorizers run, as they do for Julia (the loop vectorizer and the SLP vectorizer: GPUCompiler's
#   `buildVectorPipeline`).
# * The allocations are given their type tag before they are lowered (see `tags.jl`), and the constants that are types
#   are put where they are looked for (the numbers of the types of the binary).
#
# (These are methods of functions of GPUCompiler that a version of it may not have: then this package does not load,
# which is better than a pipeline without the tags.)

using GPUCompiler: GPUCompiler
using LLVM: LLVM, @dispose

# GPUCompiler runs the loop and SLP vectorizers only for the jobs that say they can (`can_vectorize`, false by default:
# it is true for its native and GPU targets, and not for StaticCompiler's). Without them a loop with `@simd` is not
# vectorized, nor its reduction reordered, so the result of `sum`, `dot` and the like is that of a plain loop: different
# in the last digits from what Julia gives (which uses the vectorizer) and less accurate, and code that works on a few
# numbers together (a struct of floats: `nbody`) is twice as slow. Our jobs (the type of the parameters is ours) run
# them, as Julia does. (The SLP vectorizer of the LLVM of Julia 1.14 crashes in `BoUpSLP::getTreeCost` on blocks that
# nothing jumps to and that a `phi` still names, which IRCE leaves with `--check-bounds=yes`: GPUCompiler runs
# SimplifyCFG just before it, which removes them.)
GPUCompiler.can_vectorize(::GPUCompiler.CompilerJob{<:StaticCompiler.StaticCompilerTarget, OverridesParams}) = true

# GPUCompiler lowers the intrinsics of Julia (allocation, ...) in `buildIntrinsicLoweringPipeline`, which
# is after the optimization of Julia (so only for the allocations that remain, not for those that are
# removed or put on the stack). The pass that tags is to be added before it. The passes of a pipeline are
# found by name, and have to be registered with the `PassBuilder` that runs it, which is made in
# `optimize!`: so for the jobs of ours (the code with the method table of this package: StaticCompiler also
# compiles code that doesn't have the runtime of this package), that is a copy of `optimize!` of
# GPUCompiler (see `optim.jl` there), that also registers ours.
#
# These are methods of functions of GPUCompiler, for the jobs of StaticCompiler: they are only used for our code.

is_ours(job) = GPUCompiler.method_table(job) === method_table

function GPUCompiler.buildIntrinsicLoweringPipeline(mpm, job::GPUCompiler.CompilerJob{<:StaticCompiler.StaticCompilerTarget, OverridesParams}, opt_level)
    is_ours(job) && LLVM.add!(mpm, "StaticTagAllocations")
    return invoke(GPUCompiler.buildIntrinsicLoweringPipeline, Tuple{Any, GPUCompiler.CompilerJob, Any}, mpm, job, opt_level)
end

function GPUCompiler.optimize!(job::GPUCompiler.CompilerJob{<:StaticCompiler.StaticCompilerTarget, OverridesParams}, mod::LLVM.Module,
                               relocs::GPUCompiler.Relocations; opt_level = 2)
    is_ours(job) || return invoke(GPUCompiler.optimize!, Tuple{GPUCompiler.CompilerJob, LLVM.Module, GPUCompiler.Relocations},
                                  job, mod, relocs; opt_level)
    started = time()
    # (`reassoc = true`: the flags are on the instructions before the vectorizer sees them, as a sum that has been vectorized in order is not reordered afterwards. The link step marks the code that it adds)
    c = current_compilation()
    c !== nothing && c.settings.reassoc && Runtime.allow_reassociation!(mod)
    GPUCompiler.with_llvm_machine(job.config.target) do tm
        tti = GPUCompiler.llvm_targetinfo(job.config.target)
        @dispose pb = PassBuilder() begin
            tti === nothing || LLVM.target_transform_info!(pb, tti)

            # as in GPUCompiler
            LLVM.register!(pb, GPUCompiler.GPULowerCPUFeaturesPass(job))
            LLVM.register!(pb, GPUCompiler.GPULowerPTLSPass(job))
            LLVM.register!(pb, GPUCompiler.GPULowerGCFramePass(job, relocs))
            LLVM.register!(pb, GPUCompiler.GPUInternalizeRuntimePass(job))
            LLVM.register!(pb, GPUCompiler.GPULinkLibrariesPass(job))
            LLVM.register!(pb, GPUCompiler.GPUFinishRuntimeIntrinsicsPass(job))
            LLVM.register!(pb, GPUCompiler.AddKernelStatePass(job))
            LLVM.register!(pb, GPUCompiler.LowerKernelStatePass(job))
            LLVM.register!(pb, GPUCompiler.CleanupKernelStatePass(job))
            LLVM.register!(pb, GPUCompiler.IRCEWithCleanupPass(job))
            LLVM.register!(pb, GPUCompiler.AnnotateThrowBranchesPass()) # (GPUCompiler 2.25: its pipeline names it)
            # and ours
            LLVM.register!(pb, TagAllocationsPass)
            LLVM.register!(pb, TypeConstantsPass)

            LLVM.add!(pb, ModulePassManager()) do mpm
                LLVM.add!(mpm, "StaticTypeConstants") # (before anything is optimized)
                GPUCompiler.buildNewPMPipeline!(mpm, job, opt_level)
            end
            LLVM.run!(pb, mod, tm)
        end
        GPUCompiler.optimize_module!(job, mod)
        LLVM.run!(LLVM.DeadArgumentEliminationPass(), mod, tm)
    end
    note_time!(:llvm_optimization, started)
    trace_on() && trace("LLVM optimization: ", round(time() - started; digits = 1), " s, ", count(_ -> true, LLVM.functions(mod)), " functions")
    return
end
