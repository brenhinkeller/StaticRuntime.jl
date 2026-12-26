# The wide generator of random numbers (`wide_rng`, on by default with `optimize`): the `rand()` of a thread is made of eight xoshiro256++ generators side by side (the lanes), which make eight numbers in one step of vector instructions,
# and are handed out one at a time. The one generator of `Random` is made of a chain of operations on the state, a few cycles long, and a loop that asks for numbers one after another waits for the end of each; eight lanes are eight chains
# that go on together, and the vector units do the work of the eight of them for less than that of three scalar ones (a loop of `rand()` that is 80 million turns of two numbers takes 0.131 s for 0.193 s). Eight, and not four, as the chain through memory of the state, which each step loads from where the last stored it, is what a loop of four waits for: two vectors of four have two chains that go on together (sixteen are no faster).
#
# The numbers are not Julia's: the lanes are made from the four words of the state of the task (`rngState0` to `rngState3`, see `ext/StaticRuntimeRandomExt.jl`), by a hash of them, the first time that the task asks for a number after
# the state has been set, or after the task has been away, and the state of the lanes is folded into the four words when anything else looks at them (`getstate`, which `rand!` of an array and `seed!` and `copy` do, a task that is
# made, a task that stops). So the numbers are reproducible: a task's numbers follow from its seed, and from where it was put away, and not from the other tasks or the threads. They are as good as the generator is, each lane being
# a xoshiro256++ of its own (hashed from the words, as `seed!` makes a state from a number).
#
# The lanes are in a block of the thread (the last 48 words of the dummy task, in runtime/shims.jl), which is at an address that does not change, so the optimizer keeps what it can of them in registers over a loop.
# Words 1 to 32: the four words of each lane (`s0` of the eight lanes, then `s1`, `s2`, `s3`), 33 to 40: the numbers that were made, 41: how many of those are left, 42: whether the lanes have a state, or the next step is to make it.
const VECTORS = 2 # (the lanes are vectors of four: the chains of the vectors are independent, so their steps go on together)
const LANES = 4 * VECTORS
const LANE_OUT = 4 * LANES
const LANE_LEFT = LANE_OUT + LANES + 1
const LANE_LIVE = LANE_LEFT + 1
const GOLDEN = 0x9e3779b97f4a7c15

# The address of the lanes, from `static_lanes` of runtime/shims.jl (a function that has no effects on memory, which the optimizer calls once for a loop of draws)
const LANES_ADDRESS_IR = """
    declare ptr @static_lanes() nounwind willreturn memory(none) speculatable

    define ptr @address() alwaysinline {
      %p = call ptr @static_lanes()
      ret ptr %p
    }
    """
@inline lanes_block() = Base.llvmcall((LANES_ADDRESS_IR, "address"), Ptr{UInt64}, Tuple{})
@assert Runtime.DUMMY_TASK_WORDS.lanes >= LANE_LIVE # (the words of the lanes are in the dummy task: see runtime/shims.jl)

# a hash of a word: the mixing of the generator that Java and Julia seed others with (splitmix64), a number of which has all of the bits of its input in each of its own
@inline function mix64(z::UInt64)
    z = (z ⊻ (z >> 30)) * 0xbf58476d1ce4e5b9
    z = (z ⊻ (z >> 27)) * 0x94d049bb133111eb
    return z ⊻ (z >> 31)
end

# the next number: one of those that the last step made, or a step if they are all given out (or the lanes have no state yet)
@inline function wide_rand_uint64()
    b = lanes_block()
    left = unsafe_load(Ptr{Int}(b), LANE_LEFT)
    if left == 0
        refill_lanes!(b)
        left = LANES
    end
    unsafe_store!(Ptr{Int}(b), left - 1, LANE_LEFT)
    return unsafe_load(b, LANE_OUT + LANES + 1 - left)
end

# One step of the eight lanes of xoshiro256++ together, as vectors of LLVM (the vectorizer does not make one of a rotation, which it has no instruction for: `fshl` is that of the vector), and the numbers that the step makes from
# the state that it began with. A vector of four is two of two, as the processor has them.
# (`half` is which vector of four of the lanes; the words of a half are `LANES` words from each other, as the words of a lane are)
function lanes_step_half(half::Int)
    word(w) = LANES * w + 4half
    return """
      %p$(half)_0 = getelementptr i64, ptr %b, i64 $(word(0))
      %p$(half)_1 = getelementptr i64, ptr %b, i64 $(word(1))
      %p$(half)_2 = getelementptr i64, ptr %b, i64 $(word(2))
      %p$(half)_3 = getelementptr i64, ptr %b, i64 $(word(3))
      %po$half = getelementptr i64, ptr %b, i64 $(LANE_OUT + 4half)
      %s$(half)_0 = load <4 x i64>, ptr %p$(half)_0, align 8
      %s$(half)_1 = load <4 x i64>, ptr %p$(half)_1, align 8
      %s$(half)_2 = load <4 x i64>, ptr %p$(half)_2, align 8
      %s$(half)_3 = load <4 x i64>, ptr %p$(half)_3, align 8
      %sum$half = add <4 x i64> %s$(half)_0, %s$(half)_3
      %rot$half = call <4 x i64> @llvm.fshl.v4i64(<4 x i64> %sum$half, <4 x i64> %sum$half, <4 x i64> splat (i64 23))
      %out$half = add <4 x i64> %rot$half, %s$(half)_0
      %t$half = shl <4 x i64> %s$(half)_1, splat (i64 17)
      %n2_$half = xor <4 x i64> %s$(half)_2, %s$(half)_0
      %n3_$half = xor <4 x i64> %s$(half)_3, %s$(half)_1
      %n1_$half = xor <4 x i64> %s$(half)_1, %n2_$half
      %n0_$half = xor <4 x i64> %s$(half)_0, %n3_$half
      %m2_$half = xor <4 x i64> %n2_$half, %t$half
      %m3_$half = call <4 x i64> @llvm.fshl.v4i64(<4 x i64> %n3_$half, <4 x i64> %n3_$half, <4 x i64> splat (i64 45))
      store <4 x i64> %n0_$half, ptr %p$(half)_0, align 8
      store <4 x i64> %n1_$half, ptr %p$(half)_1, align 8
      store <4 x i64> %m2_$half, ptr %p$(half)_2, align 8
      store <4 x i64> %m3_$half, ptr %p$(half)_3, align 8
      store <4 x i64> %out$half, ptr %po$half, align 8
    """
end

const LANES_STEP_IR = """
    declare <4 x i64> @llvm.fshl.v4i64(<4 x i64>, <4 x i64>, <4 x i64>)

    define void @step(ptr %b) alwaysinline {
    $(join(lanes_step_half.(0:VECTORS-1)))  ret void
    }
    """

@inline function refill_lanes!(b::Ptr{UInt64})
    unsafe_load(b, LANE_LIVE) == 0 && make_lanes!(b)
    Base.llvmcall((LANES_STEP_IR, "step"), Cvoid, Tuple{Ptr{UInt64}}, b)
    unsafe_store!(Ptr{Int}(b), LANES, LANE_LEFT)
    return nothing
end

# the state of the lanes, from the four words of the task that runs: the word of each lane is a hash of all that came before it (the words and the places)
@noinline function make_lanes!(b::Ptr{UInt64})
    t = thread_task()
    words = (t.rngState0, t.rngState1, t.rngState2, t.rngState3)
    h = GOLDEN
    for lane in 0:LANES-1, word in 0:3
        h = mix64(h + words[word + 1] + UInt64(4 * lane + word + 1) * GOLDEN)
        unsafe_store!(b, h, LANES * word + lane + 1)
    end
    unsafe_store!(b, UInt64(1), LANE_LIVE)
    unsafe_store!(b, UInt64(0), LANE_LEFT)
    return nothing
end

# Put the state of the lanes in the four words of the task, which are what everything else (`getstate`, a task that is put away or that makes another) looks at, and have the lanes made again from them when a number is
# asked for next. The numbers that were made and not given out are not (the same ones are not given again). Nothing to do if the lanes have no state: the words are the state.
function flush_lanes!()
    b = lanes_block()
    unsafe_load(b, LANE_LIVE) == 0 && return nothing
    word(w, lane) = unsafe_load(b, LANES * w + lane)
    fold(lane) = mix64(word(0, lane) + bitrotate(word(1, lane), 17) + bitrotate(word(2, lane), 34) + bitrotate(word(3, lane), 51))
    # (each of the four words is made of the lanes that are in the same place in each vector)
    both(lane) = sum(v -> bitrotate(fold(lane + 4v), 64 ÷ VECTORS * v), 0:VECTORS-1)
    t = thread_task()
    w0, w1, w2, w3 = both(1) + GOLDEN, both(2) + 2GOLDEN, both(3) + 3GOLDEN, both(4) + 4GOLDEN
    # (a state of all zeros is the one that does not move)
    (w0 | w1 | w2 | w3) == 0x0000000000000000 && (w0 = UInt64(1))
    t.rngState0 = w0
    t.rngState1 = w1
    t.rngState2 = w2
    t.rngState3 = w3
    invalidate_lanes!()
    return nothing
end

# The words of the task were set (or the task is another): the lanes are made from them when a number is asked for
@inline function invalidate_lanes!()
    b = lanes_block()
    unsafe_store!(b, UInt64(0), LANE_LIVE)
    unsafe_store!(b, UInt64(0), LANE_LEFT)
    return nothing
end

# where the four words are read or put away by the runtime: only a program that is made with `wide_rng`
@inline flush_wide_rng!() = program_wide_rng() ? flush_lanes!() : nothing
@inline invalidate_wide_rng!() = program_wide_rng() ? invalidate_lanes!() : nothing
