# Random numbers, with one state for all tasks.
#
# Julia's default RNG (`Random.default_rng()`, a `TaskLocalRNG`) keeps its xoshiro256++ state in
# fields of the current task. We keep one state for the program instead (a single stream, as if there were no
# tasks, so seeded numbers differ from Julia's where tasks use them): state in the tasks would need the main
# task to be a `Task` object, and with it the heap and the collector in a program that does not otherwise allocate, seeded from the operating system's
# entropy source the first time it is used, as Julia seeds each new process randomly.
# `Random.seed!` works as usual, since it only goes through `setstate!`.
module StaticRuntimeRandomExt

using StaticRuntime: StaticRuntime
using StaticRuntime: @device_override
using StaticRuntime.StaticTools: @symbolcall
using Random: Random, TaskLocalRNG

# xoshiro256++ state (s0..s3) and the splitmix state `s4`. All zero means "not seeded yet",
# which is not a valid xoshiro state.
mutable struct RandomState
    words::NTuple{5,UInt64}
end
RandomState() = RandomState((0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000))
random_state() = StaticRuntime.per_program(RandomState)

# four words of entropy from libc. If the system can't provide it that is an error: a generator with a fixed seed would
# give the same numbers each time that the program runs, which is not what `rand()` is. (`Random.seed!` makes one that
# is meant to be fixed.)
function entropy_state()
    buf = Ref{NTuple{4,UInt64}}((0x9e3779b97f4a7c15, 0xbf58476d1ce4e5b9, 0x94d049bb133111eb, 0x2545f4914f6cdd1d))
    ok = GC.@preserve buf @symbolcall getentropy(Ptr{UInt64}(pointer_from_objref(buf))::Ptr{UInt64}, UInt(32)::UInt)::Int32
    ok == 0 || error("could not get entropy from the system to seed the default random number generator: use `Random.seed!(seed)`")
    s0, s1, s2, s3 = buf[]
    return (s0, s1, s2, s3, s0 + 3s1 + 5s2 + 7s3)
end

@device_override @inline function Random.getstate(::TaskLocalRNG)
    s = random_state().words
    if (s[1] | s[2] | s[3] | s[4]) == 0x0000000000000000
        s = entropy_state()
        random_state().words = s
    end
    return s
end

@device_override @inline function Random.setstate!(x::TaskLocalRNG, (s0, s1, s2, s3, s4))
    old = random_state().words
    # `nothing` leaves the splitmix state as it is
    random_state().words = (s0, s1, s2, s3, s4 === nothing ? old[5] : s4)
    return x
end

# `seed!(seed)` also records the seed in `task_local_storage()` (an `IdDict` on the current
# task), for `@testset` to restore. Record it in an object of the program (one for all tasks).
struct TlsSeed end
StaticRuntime.new_program_object(::Type{Random.Xoshiro}, c) = Random.Xoshiro(0, 0, 0, 0, 0)
@device_override Random.get_tls_seed() = StaticRuntime.per_program(Random.Xoshiro, TlsSeed)

end # module
