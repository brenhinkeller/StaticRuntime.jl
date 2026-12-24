# The garbage collector, from the program: `GC.gc()` and `GC.enable`, what the heap can tell about itself, and
# `finalizer(f, x)` of a Julia function.
#
# The heap (`runtime/heap.jl`) is reached through `static_alloc(size, kind)`, which is what allocates; a negative size
# is a command (see `Heap.command`). These are the calls of a program that is compiled; none of them can be called in
# Julia.

heap_command(command::Int, arg::Int = 0) = UInt(@symbolcall static_alloc(command::Int, arg::Int)::Ptr{UInt8})

# `GC.gc()` collects (when the program was compiled with `gc = true`: otherwise nothing is freed, and it does nothing)
@override Base.GC.gc(full::Bool = true) = (heap_command(Runtime.Heap.COLLECT); nothing)

# `GC.enable(false)` stops collections until `GC.enable(true)`; the answer is whether they were on
@override Base.GC.enable(on::Bool) = heap_command(on ? Runtime.Heap.ENABLE : Runtime.Heap.DISABLE) != 0

"""
    gc_live_bytes()

In a compiled program: the number of bytes of the heap that were in use after the last collection.
"""
gc_live_bytes() = Int(heap_command(Runtime.Heap.LIVE_BYTES))

"""
    gc_collections()

In a compiled program: the number of collections that there have been.
"""
gc_collections() = Int(heap_command(Runtime.Heap.COLLECTIONS))

"""
    gc_heap_bytes()

In a compiled program: the number of bytes that the heap has from the system (with the collector, what it uses is that
and no more, as long as the program doesn't keep growing what it uses).
"""
gc_heap_bytes() = Int(heap_command(Runtime.Heap.HEAP_BYTES))

## Finalizers
#
# `finalizer(f, x)` with a Julia function `f` (what the wrappers of C libraries have to free what the library allocated:
# PCRE, SuiteSparse, MPI, ...).
#
# The collector (`runtime/heap.jl`) is compiled apart and can't call code of the program, so a finalizer is run by the
# program: the call `finalizer(f, x)` is a *site*, of the types of `f` and `x` (each pair of types has a number, and a
# list of the objects that have a finalizer there, which keeps the function and, as a number, the address of the object:
# so it does not keep the object). The heap is told the object and the number of the site. When a collection finds the
# object unreachable the heap keeps it, and queues it, and after the collection hands it, with the number, to
# `static_run_finalizer(site, object)`: a function that is written when linking (`link_finalizers!` in
# `runtime/heap_link.jl`), a `switch` on the number that calls `run_finalizer` of the site, which finds the function in
# the list, takes the entry out of it, and calls it with the object. Then nothing refers to the object, and a later
# collection frees it.
#
# How `link_finalizers!` finds the function of a site: `run_finalizer` has a call of `static_finalizer_marker(number)`
# in it (written in the code that is generated for it), and the call of `run_finalizer` that keeps it in the program is
# in a branch that is never taken (`finalizer_never`).
#
# What is different from Julia: the finalizers run when the collector has finished a collection, at an allocation (as
# Julia's can), one after another, and not in the middle of another; an error that a finalizer throws is ignored (Julia
# prints it); the finalizers of objects that are alive when the program ends do not run (they do not in Julia, if the
# program exits with `exit()`, but they do when it ends normally).

# (The number of a site is made by a generated function, `finalizer_site_id`, and is the same for the site in every program. The list of the site is an object of the program: see `per_program`.)
# (false, in the memory of the program, so that the compiler does not know that it is)
mutable struct FinalizerNever
    value::Bool
end
FinalizerNever() = FinalizerNever(false)
finalizer_never() = per_program(FinalizerNever)

# the lock of the lists of the finalizers, with threads (a word: 0 when it is free)
struct FinalizerLock
    word::Memory{UInt}
end
FinalizerLock() = FinalizerLock(lock_words())
finalizer_lock() = per_program(FinalizerLock)
@inline with_finalizer_lock(f::F) where {F} = with_lock_word(f, finalizer_lock().word)

@generated function finalizer_site_id(::Type{F}, ::Type{T}) where {F, T}
    # (a number that is made of the types of the site, and not of how many sites there were before: the program is the
    # same whatever was compiled before it)
    id = Int(hash((string(F), string(T))) >> 2)
    return :($id)
end

# The list of the finalizers of the site: (address of the object, function), an object of the program that it changes. The address is kept complemented (`~addr`): the list is memory that has references (when the
# function holds one, a closure that captured an array), which the collector looks through, taking any word that could
# be the address of an object to be one: the address, as it was, kept the object, and its finalizer never ran.
finalizer_registry(::Type{F}, ::Type{T}) where {F, T} = per_program(Vector{Tuple{UInt, F}}, Tuple{F, T})

@generated function finalizer_marker(::Val{ID}) where {ID}
    ir = "declare void @static_finalizer_marker(i64)\ndefine void @marker() alwaysinline {\n  call void @static_finalizer_marker(i64 $ID)\n  ret void\n}"
    return :(Base.llvmcall(($ir, "marker"), Cvoid, Tuple{}))
end


# the finalizer of the registry for the object at `addr`, taken out of it (`Some(f)`, or `nothing`)
function take_finalizer!(registry, addr::UInt)
    i = 1
    while i <= length(registry)
        if ~registry[i][1] == addr
            f = registry[i][2]
            registry[i] = registry[end]
            pop!(registry)
            return Some(f)
        end
        i += 1
    end
    return nothing
end

# run the finalizer that the site has for the object at `addr`
@noinline function run_finalizer(::Val{ID}, ::Type{F}, ::Type{T}, addr::UInt) where {ID, F, T}
    finalizer_marker(Val(ID))
    registry = finalizer_registry(F, T)
    # (the entry is taken out with the lock; the finalizer is called without it, as it may register finalizers)
    found = with_finalizer_lock(() -> take_finalizer!(registry, addr))
    found === nothing && return nothing
    o = unsafe_pointer_to_objref(Ptr{Cvoid}(addr))::T
    try
        something(found)(o)
    catch
    end
    return nothing
end

@noinline function finalizer_site(f::F, o::T) where {F, T}
    id = finalizer_site_id(F, T)
    addr = UInt(pointer_from_objref(o))
    # (a collection that runs while the registry grows would run the finalizers that are ready, which take theirs out of it, and with threads
    # take the lock that this thread has: the finalizers of this thread wait until it is done, and are run then)
    heap_command(Runtime.Heap.FINALIZER_HOLD, 0)
    try
        with_finalizer_lock() do
            push!(finalizer_registry(F, T), (~addr, f))
        end
    finally
        heap_command(Runtime.Heap.FINALIZER_RELEASE, 0)
    end
    heap_command(Runtime.Heap.FINALIZER_SITE, id)
    heap_command(Runtime.Heap.FINALIZER_OBJECT, Int(addr))
    finalizer_never().value && run_finalizer(Val(id), F, T, UInt(0)) # (not taken: it keeps `run_finalizer` for this site in the program)
    return nothing
end

# (a function that is a pointer to a C function is `ijl_gc_add_ptr_finalizer`, in the runtime)
@override function Base.finalizer(f::Function, o::T) where {T}
    Base.ismutabletype(T) || error("objects of type ", T, " cannot be finalized")
    finalizer_site(f, o)
    return o
end
