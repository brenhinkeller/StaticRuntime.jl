# Random numbers: Julia's default RNG (`Random.default_rng()`, a `TaskLocalRNG`) keeps its xoshiro256++ state in fields of the current task. See `getstate` below.
module StaticRuntimeRandomExt

using StaticRuntime: StaticRuntime
using StaticRuntime: @override
using Random: Random, TaskLocalRNG

# The state is in the fields of the dummy task of the thread (`rngState0` to `rngState4`, the xoshiro256++ state and the splitmix counter, as in Julia's `TaskLocalRNG`: see `thread_task` in src/overrides/tasks.jl), at a
# fixed address, which the optimizer can keep in registers over a loop. It is seeded from the entropy of the system before `main` (`rng_seed_ir` in src/runtime/shims.jl), as Julia seeds each new process, so `rand()` does not look
# at whether it is: that would be a call in the loop. With `nthreads >= 1` a task has its own state, made from its parent's when it is made, as in Julia (`split_rng!`), so seeded numbers are Julia's; with `nthreads = 0`
# there is one state for the program (a single stream, as if there were no tasks, so seeded numbers differ from Julia's where tasks use them).
# `Random.seed!` works as usual, since it only goes through `setstate!`.
@override @inline function Random.getstate(::TaskLocalRNG)
    StaticRuntime.flush_wide_rng!() # (with `wide_rng`: the state of the lanes is in the four words first)
    t = StaticRuntime.thread_task()
    return (t.rngState0, t.rngState1, t.rngState2, t.rngState3, t.rngState4)
end

# a thread that is started has a state of its own (the dummy task of the main thread is seeded before `main`)
@override StaticRuntime.seed_thread_rng!() = ccall(:static_seed_rng, Cvoid, ())

@override @inline function Random.setstate!(x::TaskLocalRNG, (s0, s1, s2, s3, s4))
    t = StaticRuntime.thread_task()
    t.rngState0 = s0
    t.rngState1 = s1
    t.rngState2 = s2
    t.rngState3 = s3
    s4 === nothing || (t.rngState4 = s4)
    StaticRuntime.invalidate_wide_rng!() # (the lanes are made from the new words when a number is asked for)
    return x
end

# With `wide_rng` (on with `optimize`: see src/overrides/wide_rng.jl) a number is the next of eight lanes of the generator, which are made in one step of vector instructions; the other types of number are made from it as
# they are in Julia. Without it, the number of Julia's `TaskLocalRNG`: the body is a copy of that of `rand(::Union{TaskLocalRNG, Xoshiro}, ::SamplerType{UInt64})` in Random, and has to be kept as it is.
@override @inline function Random.rand(x::TaskLocalRNG, ::Random.SamplerType{UInt64})
    StaticRuntime.program_wide_rng() && return StaticRuntime.wide_rand_uint64()
    s0, s1, s2, s3, _ = Random.getstate(x)
    result = bitrotate(s0 + s3, 23) + s0
    t = s1 << 17
    s2 ⊻= s0
    s3 ⊻= s1
    s1 ⊻= s2
    s0 ⊻= s3
    s2 ⊻= t
    s3 = bitrotate(s3, 45)
    Random.setstate!(x, (s0, s1, s2, s3, nothing))
    return result
end


# `seed!(seed)` also records the seed in `task_local_storage()` (an `IdDict` on the current
# task), for `@testset` to restore. Record it in an object of the program (one for all tasks).
struct TlsSeed end
StaticRuntime.new_program_object(::Type{Random.Xoshiro}, c) = Random.Xoshiro(0, 0, 0, 0, 0)
@override Random.get_tls_seed() = StaticRuntime.per_program(Random.Xoshiro, TlsSeed)


## `MersenneTwister` without libdSFMT (`libraries = :replace`)

# Julia's `MersenneTwister` calls libdSFMT (dSFMT-19937, a C library) to seed its state and to fill its cache of random numbers. For a program that cannot load a library (WebAssembly, another system than the one
# that compiles) or has `libraries = :replace` they are written in Julia, from the algorithm of the library: for the same seed they give the same numbers, bit for bit (`test/core/random_replace.jl` compares them
# with the library). The state is the `Vector{Int32}` that `Random.DSFMT.DSFMT_state` has, the words of 128 bits of dSFMT and its index.
const DS_N = 191
const DS_POS1 = 117
const DS_SL1 = 19
const DS_SR = 12
const DS_MSK1 = 0x000ffafffffffb3f
const DS_MSK2 = 0x000ffdfffc90fffd
const DS_FIX1 = 0x90014964b32f4329
const DS_FIX2 = 0x3b8d12ac548a7c7a
const DS_PCV1 = 0x3d84e1ac0dc82880
const DS_HIGH_CONST = 0x3ff0000000000000
const DS_LOW_MASK = 0x000fffffffffffff
const DS_N64 = 2 * DS_N
const DS_MIN_ARRAY = 382
const DS_IDSTRING = "dSFMT2-19937:117-19:ffafffffffb3f-ffdfffc90fffd"

# a 128-bit word of the state or of an array: the two 64-bit halves at `p[2i + 1]`, `p[2i + 2]`
@inline ds_load(p::Ptr{UInt64}, i::Int) = (unsafe_load(p, 2i + 1), unsafe_load(p, 2i + 2))
@inline function ds_store!(p::Ptr{UInt64}, i::Int, (x0, x1))
    unsafe_store!(p, x0, 2i + 1)
    unsafe_store!(p, x1, 2i + 2)
    return nothing
end

# one step: `r = f(a, b, lung)` and the new `lung`
@inline function ds_step(a, b, lung)
    a0, a1 = a
    b0, b1 = b
    l0, l1 = lung
    n0 = (a0 << DS_SL1) ⊻ (l1 >> 32) ⊻ (l1 << 32) ⊻ b0
    n1 = (a1 << DS_SL1) ⊻ (l0 >> 32) ⊻ (l0 << 32) ⊻ b1
    r = ((n0 >> DS_SR) ⊻ (n0 & DS_MSK1) ⊻ a0, (n1 >> DS_SR) ⊻ (n1 & DS_MSK2) ⊻ a1)
    return r, (n0, n1)
end

function ds_initial_mask!(st::Ptr{UInt64})
    for i in 1:2*DS_N
        unsafe_store!(st, (unsafe_load(st, i) & DS_LOW_MASK) | DS_HIGH_CONST, i)
    end
    return nothing
end

function ds_period_certification!(st::Ptr{UInt64})
    t0 = unsafe_load(st, 2DS_N + 1) ⊻ DS_FIX1
    t1 = unsafe_load(st, 2DS_N + 2) ⊻ DS_FIX2
    inner = (t0 & DS_PCV1) ⊻ (t1 & 0x0000000000000001)
    for s in (32, 16, 8, 4, 2, 1)
        inner ⊻= inner >> s
    end
    (inner & 1) == 1 && return nothing
    unsafe_store!(st, unsafe_load(st, 2DS_N + 2) ⊻ 0x0000000000000001, 2DS_N + 2) # (the bit of PCV2 that is set)
    return nothing
end

@inline ds_state(v::Vector{Int32}) = Ptr{UInt64}(pointer(v))

function ds_init_gen_rand!(v::Vector{Int32}, seed::UInt32)
    GC.@preserve v begin
        p32 = Ptr{UInt32}(pointer(v))
        unsafe_store!(p32, seed, 1)
        for i in 1:(DS_N + 1) * 4 - 1
            prev = unsafe_load(p32, i)
            unsafe_store!(p32, UInt32(1812433253) * (prev ⊻ (prev >> 30)) + UInt32(i), i + 1)
        end
        st = ds_state(v)
        ds_initial_mask!(st)
        ds_period_certification!(st)
        v[4 * (DS_N + 1) + 1] = Int32(DS_N64)
    end
    return nothing
end

ds_func1(x::UInt32) = (x ⊻ (x >> 27)) * UInt32(1664525)
ds_func2(x::UInt32) = (x ⊻ (x >> 27)) * UInt32(1566083941)

function ds_init_by_array!(v::Vector{Int32}, key::AbstractVector{UInt32})
    GC.@preserve v key begin
        p = Ptr{UInt32}(pointer(v))
        size = (DS_N + 1) * 4
        lag = 11 # (the state is longer than 623 words)
        mid = (size - lag) ÷ 2
        for i in 1:size
            unsafe_store!(p, 0x8b8b8b8b, i)
        end
        # (the C code indexes from 0: `a(i)` is the word at `i`)
        a(i) = unsafe_load(p, i + 1)
        set!(i, x) = unsafe_store!(p, x, i + 1)
        len = length(key)
        count = len + 1 > size ? len + 1 : size
        r = ds_func1(a(0) ⊻ a(mid % size) ⊻ a((size - 1) % size))
        set!(mid % size, a(mid % size) + r)
        r += UInt32(len)
        set!((mid + lag) % size, a((mid + lag) % size) + r)
        set!(0, r)
        count -= 1
        i = 1
        j = 0
        while j < count && j < len
            r = ds_func1(a(i) ⊻ a((i + mid) % size) ⊻ a((i + size - 1) % size))
            set!((i + mid) % size, a((i + mid) % size) + r)
            r += unsafe_load(Ptr{UInt32}(pointer(key)), j + 1) + UInt32(i)
            set!((i + mid + lag) % size, a((i + mid + lag) % size) + r)
            set!(i, r)
            i = (i + 1) % size
            j += 1
        end
        while j < count
            r = ds_func1(a(i) ⊻ a((i + mid) % size) ⊻ a((i + size - 1) % size))
            set!((i + mid) % size, a((i + mid) % size) + r)
            r += UInt32(i)
            set!((i + mid + lag) % size, a((i + mid + lag) % size) + r)
            set!(i, r)
            i = (i + 1) % size
            j += 1
        end
        for _ in 1:size
            r = ds_func2(a(i) + a((i + mid) % size) + a((i + size - 1) % size))
            set!((i + mid) % size, a((i + mid) % size) ⊻ r)
            r -= UInt32(i)
            set!((i + mid + lag) % size, a((i + mid + lag) % size) ⊻ r)
            set!(i, r)
            i = (i + 1) % size
        end
        st = ds_state(v)
        ds_initial_mask!(st)
        ds_period_certification!(st)
        v[4 * (DS_N + 1) + 1] = Int32(DS_N64)
    end
    return nothing
end

# `n` numbers of [1, 2) into `A` (an even number, at least 382), and the state moved on
function ds_fill_c1o2!(v::Vector{Int32}, A::Ptr{Float64}, n::Int)
    size = n ÷ 2
    GC.@preserve v begin
        st = ds_state(v)
        ar = Ptr{UInt64}(A)
        lung = ds_load(st, DS_N)
        i = 0
        while i < DS_N - DS_POS1
            r, lung = ds_step(ds_load(st, i), ds_load(st, i + DS_POS1), lung)
            ds_store!(ar, i, r)
            i += 1
        end
        while i < DS_N
            r, lung = ds_step(ds_load(st, i), ds_load(ar, i + DS_POS1 - DS_N), lung)
            ds_store!(ar, i, r)
            i += 1
        end
        while i < size - DS_N
            r, lung = ds_step(ds_load(ar, i - DS_N), ds_load(ar, i + DS_POS1 - DS_N), lung)
            ds_store!(ar, i, r)
            i += 1
        end
        j = 0
        while j < 2 * DS_N - size
            ds_store!(st, j, ds_load(ar, j + size - DS_N))
            j += 1
        end
        while i < size
            r, lung = ds_step(ds_load(ar, i - DS_N), ds_load(ar, i + DS_POS1 - DS_N), lung)
            ds_store!(ar, i, r)
            ds_store!(st, j, r)
            i += 1
            j += 1
        end
        ds_store!(st, DS_N, lung)
    end
    return nothing
end

function ds_fill_c0o1!(v::Vector{Int32}, A::Ptr{Float64}, n::Int)
    ds_fill_c1o2!(v, A, n)
    for i in 1:n
        unsafe_store!(A, unsafe_load(A, i) - 1.0, i)
    end
    return nothing
end

function static_init_gen_rand(s::Random.DSFMT.DSFMT_state, seed::UInt32)
    ds_init_gen_rand!(s.val, seed)
    return nothing
end

function static_init_by_array(s::Random.DSFMT.DSFMT_state, seed::StridedVector{UInt32})
    strides(seed) == (1,) || throw(ArgumentError("seed must have its stride equal to 1"))
    ds_init_by_array!(s.val, seed)
    return nothing
end

function static_fill_close1_open2!(s::Random.DSFMT.DSFMT_state, A::Ptr{Float64}, n::Int)
    @assert Csize_t(A) % 16 == 0 # the underlying array must be 16-byte aligned
    @assert DS_MIN_ARRAY <= n && iseven(n)
    ds_fill_c1o2!(s.val, A, n)
    return nothing
end

function static_fill_close_open!(s::Random.DSFMT.DSFMT_state, A::Ptr{Float64}, n::Int)
    @assert Csize_t(A) % 16 == 0
    @assert DS_MIN_ARRAY <= n && iseven(n)
    ds_fill_c0o1!(s.val, A, n)
    return nothing
end

static_min_array_size() = Int32(DS_MIN_ARRAY)
static_idstring() = DS_IDSTRING

function __init__()
    for (f, g) in ((Random.DSFMT.dsfmt_init_gen_rand, static_init_gen_rand), (Random.DSFMT.dsfmt_init_by_array, static_init_by_array),
                   (Random.DSFMT.dsfmt_fill_array_close1_open2!, static_fill_close1_open2!), (Random.DSFMT.dsfmt_fill_array_close_open!, static_fill_close_open!),
                   (Random.DSFMT.dsfmt_get_min_array_size, static_min_array_size), (Random.DSFMT.dsfmt_get_idstring, static_idstring))
        StaticRuntime.replace_on_target!(:replace, f, g)
        StaticRuntime.replace_on_target!(:cross, f, g) # (a target that is not the host's has no library to load either)
    end
end

end # module
