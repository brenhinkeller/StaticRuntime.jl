# The wide generator of random numbers (`wide_rng`, on by default with `optimize`): the `rand()` of a thread is made of four xoshiro256++ generators side by side (the lanes), which make four numbers in one step of vector instructions,
# and are handed out one at a time. The one generator of `Random` is made of a chain of operations on the state, a few cycles long, and a loop that asks for numbers one after another waits for the end of each; four lanes are four chains
# that go on together, and the vector units do the work of the four of them for less than that of two scalar ones (a loop of `rand()` that is 80 million turns of two numbers takes 0.169 s for 0.193 s).
#
# The numbers are not Julia's: the lanes are made from the four words of the state of the task (`rngState0` to `rngState3`, see `ext/StaticRuntimeRandomExt.jl`), by a hash of them, the first time that the task asks for a number after
# the state has been set, or after the task has been away, and the state of the lanes is folded into the four words when anything else looks at them (`getstate`, which `rand!` of an array and `seed!` and `copy` do, a task that is
# made, a task that stops). So the numbers are reproducible: a task's numbers follow from its seed, and from where it was put away, and not from the other tasks or the threads. They are as good as the generator is, each lane being
# a xoshiro256++ of its own (hashed from the words, as `seed!` makes a state from a number).
#
# The lanes are in a block of the thread (the last 24 words of the dummy task, in runtime/shims.jl), which is at an address that does not change, so the optimizer keeps what it can of them in registers over a loop.
# Words 1 to 16: the four words of each lane (`s0` of the four lanes, then `s1`, `s2`, `s3`), 17 to 20: the numbers that were made, 21: how many of those are left, 22: whether the lanes have a state, or the next step is to make it.
const LANES = 4
const LANE_OUT = 16
const LANE_LEFT = 21
const LANE_LIVE = 22
const GOLDEN = 0x9e3779b97f4a7c15

# (the dummy task of the thread is `Runtime.DUMMY_TASK_TYPE` of runtime/shims.jl, and the task begins 49 words, less the offset of `scope`, into it: the lanes are the last words of it)
const LANES_OFFSET = 8 * (Runtime.DUMMY_TASK_WORDS.before + Runtime.DUMMY_TASK_WORDS.nothing_pointer + Runtime.DUMMY_TASK_WORDS.task + Runtime.DUMMY_TASK_WORDS.ptls + Runtime.DUMMY_TASK_WORDS.after) -
                     (8 * Runtime.DUMMY_TASK_WORDS.before - fieldoffset(Task, findfirst(==(:scope), fieldnames(Task))))
@assert Runtime.DUMMY_TASK_WORDS.lanes >= LANE_LIVE
@inline lanes_block() = Ptr{UInt64}(pointer_from_objref(thread_task())) + LANES_OFFSET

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

# One step of the four lanes of xoshiro256++ together, as vectors of LLVM (the vectorizer does not make one of a rotation, which it has no instruction for: `fshl` is that of the vector), and the numbers that the step makes from
# the state that it began with. A vector of four is two of two, as the processor has them.
const LANES_STEP_IR = """
    declare <4 x i64> @llvm.fshl.v4i64(<4 x i64>, <4 x i64>, <4 x i64>)

    define void @step(ptr %b) alwaysinline {
      %p1 = getelementptr i64, ptr %b, i64 4
      %p2 = getelementptr i64, ptr %b, i64 8
      %p3 = getelementptr i64, ptr %b, i64 12
      %po = getelementptr i64, ptr %b, i64 $LANE_OUT
      %s0 = load <4 x i64>, ptr %b, align 8
      %s1 = load <4 x i64>, ptr %p1, align 8
      %s2 = load <4 x i64>, ptr %p2, align 8
      %s3 = load <4 x i64>, ptr %p3, align 8
      %sum = add <4 x i64> %s0, %s3
      %rot = call <4 x i64> @llvm.fshl.v4i64(<4 x i64> %sum, <4 x i64> %sum, <4 x i64> splat (i64 23))
      %out = add <4 x i64> %rot, %s0
      %t = shl <4 x i64> %s1, splat (i64 17)
      %n2 = xor <4 x i64> %s2, %s0
      %n3 = xor <4 x i64> %s3, %s1
      %n1 = xor <4 x i64> %s1, %n2
      %n0 = xor <4 x i64> %s0, %n3
      %m2 = xor <4 x i64> %n2, %t
      %m3 = call <4 x i64> @llvm.fshl.v4i64(<4 x i64> %n3, <4 x i64> %n3, <4 x i64> splat (i64 45))
      store <4 x i64> %n0, ptr %b, align 8
      store <4 x i64> %n1, ptr %p1, align 8
      store <4 x i64> %m2, ptr %p2, align 8
      store <4 x i64> %m3, ptr %p3, align 8
      store <4 x i64> %out, ptr %po, align 8
      ret void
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
        unsafe_store!(b, h, 4 * word + lane + 1)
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
    t = thread_task()
    w0, w1, w2, w3 = fold(1) + GOLDEN, fold(2) + 2GOLDEN, fold(3) + 3GOLDEN, fold(4) + 4GOLDEN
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
