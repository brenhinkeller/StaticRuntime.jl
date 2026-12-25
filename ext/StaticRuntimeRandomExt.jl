# Random numbers: one state for all tasks (`nthreads = 0`), or one for each task (`nthreads = 1`).
#
# Julia's default RNG (`Random.default_rng()`, a `TaskLocalRNG`) keeps its xoshiro256++ state in
# fields of the current task. With `nthreads = 1` so do we, and a task takes its state from the one that makes it, as in Julia, so seeded numbers are Julia's.
# With `nthreads = 0` we keep one state for the program instead (a single stream, as if there were no
# tasks, so seeded numbers differ from Julia's where tasks use them): state in the tasks would need the main
# task to be a `Task` object, and with it the heap and the collector in a program that does not otherwise allocate, seeded from the operating system's
# entropy source the first time it is used, as Julia seeds each new process randomly.
# `Random.seed!` works as usual, since it only goes through `setstate!`.
module StaticRuntimeRandomExt

using StaticRuntime: StaticRuntime
using StaticRuntime: @override
using StaticRuntime.StaticTools: @symbolcall
using Random: Random, TaskLocalRNG

# xoshiro256++ state (s0..s3) and the splitmix state `s4`. All zero means "not seeded yet",
# which is not a valid xoshiro state.
mutable struct RandomState
    words::NTuple{5, UInt64}
end
RandomState() = RandomState((0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000))
random_state() = StaticRuntime.per_program(RandomState)

# four words of entropy from libc. If the system can't provide it that is an error: a generator with a fixed seed would
# give the same numbers each time that the program runs, which is not what `rand()` is. (`Random.seed!` makes one that
# is meant to be fixed.)
function entropy_state()
    buf = Ref{NTuple{4, UInt64}}((0x9e3779b97f4a7c15, 0xbf58476d1ce4e5b9, 0x94d049bb133111eb, 0x2545f4914f6cdd1d))
    ok = GC.@preserve buf @symbolcall getentropy(Ptr{UInt64}(pointer_from_objref(buf))::Ptr{UInt64}, UInt(32)::UInt)::Int32
    ok == 0 || error("could not get entropy from the system to seed the default random number generator: use `Random.seed!(seed)`")
    s0, s1, s2, s3 = buf[]
    return (s0, s1, s2, s3, s0 + 3s1 + 5s2 + 7s3)
end

# With `nthreads = 0` there is one state for the program; with `nthreads = 1` each task has its own, in its fields (`rngState0` to `rngState4`), made from its parent's when it is made, as in Julia
# (`split_rng!`, in src/overrides/tasks.jl), and seeded from the system the first time that it is asked for, if it has none (the main task, or one of a parent that had none).
@override @inline function Random.getstate(::TaskLocalRNG)
    StaticRuntime.program_nthreads() >= 1 && return task_state()
    s = random_state().words
    if (s[1] | s[2] | s[3] | s[4]) == 0x0000000000000000
        s = entropy_state()
        random_state().words = s
    end
    return s
end

@override @inline function Random.setstate!(x::TaskLocalRNG, (s0, s1, s2, s3, s4))
    if StaticRuntime.program_nthreads() >= 1
        t = StaticRuntime.thread_task()
        t.rngState0 = s0
        t.rngState1 = s1
        t.rngState2 = s2
        t.rngState3 = s3
        s4 === nothing || (t.rngState4 = s4)
        return x
    end
    old = random_state().words
    # `nothing` leaves the splitmix state as it is
    random_state().words = (s0, s1, s2, s3, s4 === nothing ? old[5] : s4)
    return x
end

# the state of the task that runs (it is in the dummy task of the thread: see `thread_task`), seeded if it has none (the seeding is out of the line, so that what a call of `rand()` is is a few loads and stores, and it is inlined into the loop that calls it)
@noinline function seed_task!(t::Task)
    t.rngState0, t.rngState1, t.rngState2, t.rngState3, t.rngState4 = entropy_state()
    return nothing
end
@inline function task_state()
    t = StaticRuntime.thread_task()
    (t.rngState0 | t.rngState1 | t.rngState2 | t.rngState3) == 0x0000000000000000 && seed_task!(t)
    return (t.rngState0, t.rngState1, t.rngState2, t.rngState3, t.rngState4)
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
