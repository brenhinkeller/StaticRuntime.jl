# What a compilation is asked for: the options of `compile_executable` (and of the other entry points that look at the code of a program) as one value, what they come to for a target, and the checks of them.
#
# `CompilationOptions` is what the caller says, with `:auto` where the compiler is to decide. It is not changed: `CompilationOptions(options; optimize = :O3)` is a copy with the one option another. An entry point
# takes the options as keywords (`compile_executable(f, types; optimize = :O3)`), or as the first argument (`compile_executable(options, f, types)`, with keywords that are the options of a call that
# take the place of the ones in it), and `run_front_end` is where the keywords become one: `split_options` takes those that are options, and what is left is for the entry point (`output`, `llvm_to_clang`, ...).
# `Settings` (see inference/compilation.jl) is what they are for a target: booleans, the tuple of functions of `vector_math`, the stages of optimization. `resolve_options` makes it, with the `Target` that the code is made for
# (with the vector width, the threads and the optimizer of its own), and they are what the passes, the link and the code of the program are given.

"""
    CompilationOptions(; target, cpu, gc, libraries, nthreads, allow_unsafe, small, optimize, merge_functions, ffp_contract, reassoc,
                       align_loops, wide_rng, vector_math, vector_width, split_limit, dispatch_limit, slot_limit, regexes, strip, llvm_postprocess, inspect_llvm)
    CompilationOptions(options; kwargs...)

The options of a compilation, as the keywords of [`compile_executable`](@ref) that are not about what is made of it (see there for what each is, and what its default `:auto` is for a target). It is an immutable value: the second form
is a copy of `options` with the keywords changed. Pass it as the first argument of an entry point, `compile_executable(options, f, types)`, or as its `options` keyword, to compile several programs with the same options (a keyword of the call replaces the one in it).
"""
Base.@kwdef struct CompilationOptions
    # (`nothing` is the host's own target; `:cosmopolitan`, and a vector of targets, are those of an executable of cosmopolitan)
    target::Union{Nothing, Symbol, AbstractString, Target, StaticCompiler.StaticTarget, AbstractVector, Tuple} = nothing
    cpu::Union{Symbol, AbstractString} = :auto
    gc::Union{Bool, Symbol, Integer} = default_gc()
    libraries::Union{Symbol, Nothing} = nothing
    nthreads::Union{Nothing, Integer} = nothing
    allow_unsafe::Union{Nothing, Bool, AbstractString, Tuple, AbstractVector, AbstractSet} = nothing
    small::Bool = false
    optimize::Union{Bool, Symbol} = default_optimize()
    merge_functions::Bool = true
    ffp_contract::Union{Bool, Symbol} = :auto
    reassoc::Union{Bool, Symbol} = :auto
    align_loops::Union{Bool, Integer, Symbol} = :auto
    wide_rng::Union{Bool, Symbol} = :auto
    vector_math::Union{Bool, Symbol} = :auto
    vector_width::Union{Integer, Symbol} = :auto
    split_limit::Int = DEFAULT_SPLIT_LIMIT
    dispatch_limit::Int = DEFAULT_DISPATCH_LIMIT
    slot_limit::Int = DEFAULT_SLOT_LIMIT
    regexes::Union{AbstractString, Regex, Tuple, AbstractVector, AbstractSet} = ()
    strip::Bool = true
    llvm_postprocess::Union{Nothing, Function} = nothing
    inspect_llvm::Union{Nothing, Function} = nothing
end

# The options that are one of a few names (`:auto`, `:O2`, `:system`, ...) may be given as strings (`optimize = "O2"`) where options are merged with the keywords of a call, and are symbols from there on. A string
# for `cpu` is the name of a CPU (`"skylake"`), except where it is one of the three that are not (`"auto"`, `"native"`, `"generic"`). (`CompilationOptions(; optimize = "O2")` is not: the types of the fields say what they are.)
const NAMED_OPTIONS = (:libraries, :gc, :optimize, :ffp_contract, :reassoc, :align_loops, :wide_rng, :vector_math, :vector_width)
named_option(name::Symbol, value::AbstractString) = name in NAMED_OPTIONS || (name === :cpu && value in ("auto", "native", "generic")) ? Symbol(value) : value
named_option(name::Symbol, value) = value

function CompilationOptions(options::CompilationOptions; kwargs...)
    current = (name => getfield(options, name) for name in fieldnames(CompilationOptions))
    given = (name => named_option(name, value) for (name, value) in kwargs)
    return CompilationOptions(; current..., given...)
end

# The options of a call, and what is left of its keywords. An entry point is given them as keywords (`optimize = :O3`), as an `options` keyword (`options = CompilationOptions(; optimize = :O3)`), or as its first argument
# (`compile_executable(options, f, types)`), which is that keyword: the wrappers that an entry point is made of pass the keywords on as they are, until the one that does the work, which parses them once (`parse_options`)
# and gives the options on, as an argument, to what it calls. They are those of `options` with the keywords that are options in place of the ones in it (`options` itself, if there are none). What is not an option is
# the entry point's (`output`, `llvm_to_clang`, ...) or StaticCompiler's, and is left.
function split_options(kwargs)
    given = NamedTuple(kwargs)
    base = get(given, :options, CompilationOptions())
    base isa CompilationOptions || throw(ArgumentError("`options` is a `CompilationOptions`, not `$(typeof(base))`"))
    names = fieldnames(CompilationOptions)
    mine = NamedTuple{filter(in(names), keys(given))}(given)
    return isempty(mine) ? base : CompilationOptions(base; mine...), Base.structdiff(given, NamedTuple{(names..., :options)})
end

# A keyword that is not an option is passed on (to the entry point, or to StaticCompiler and GPUCompiler, which have keywords that will be new), so that a keyword that nothing knows is an error of whatever is
# last to be given it. One that is a few letters from the name of an option, or of a keyword that the entry points have, is a misspelling of it: that is said here, with the name that it is near.
const PASSED_KEYWORDS = (:kind, :output, :llvm_to_clang, :llvm_finalize, :filename, :demangle, :cflags, :also_expose, :method_table, :params)

# the number of insertions, deletions and substitutions of a letter that make `a` into `b`
function edit_distance(a::AbstractString, b::AbstractString)
    a, b = collect(a), collect(b)
    previous = collect(0:length(b))
    for (i, x) in enumerate(a)
        current = [i; zeros(Int, length(b))]
        for (j, y) in enumerate(b)
            current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (x == y ? 0 : 1))
        end
        previous = current
    end
    return previous[end]
end

function check_keywords(rest)
    known = (fieldnames(CompilationOptions)..., :options, PASSED_KEYWORDS...)
    for key in keys(rest)
        key in known && continue
        # (one letter of a short name, two of a longer: `optmize`, `vector_wdith`)
        reach = length(string(key)) >= 6 ? 2 : 1
        near = sort!([(edit_distance(string(key), string(name)), name) for name in known if edit_distance(string(key), string(name)) <= reach])
        isempty(near) && continue
        throw(ArgumentError("`$key` is not an option of a compilation: did you mean `$(last(first(near)))`? " *
                            "(a keyword that is not an option is passed on to the entry point and to StaticCompiler, which do not have `$key` either)"))
    end
    return rest
end

# the options of a call, and the keywords that are left, which are checked for a misspelling of an option
function parse_options(kwargs)
    options, rest = split_options(kwargs)
    return options, check_keywords(rest)
end

# The target that a call is for (its `target` option, or the host's own)
target_of(options::CompilationOptions) = options.target === nothing ? default_target() : options.target

for entry_point in (:compile_executable, :compile_shlib, :compile_script, :compile_script_string,
                    :static_code_typed, :static_code_llvm, :static_code_native, :static_llvm_module)
    @eval $entry_point(options::CompilationOptions, args...; kwargs...) = $entry_point(args...; options, kwargs...)
end

# `name` is the entry point, `kind` what it is (see `EntryKind`) and `llvm_to_clang` that keyword of the call (`nothing`: not given)
function resolve_options(options::CompilationOptions, name::Symbol, kind::EntryKind, llvm_to_clang)
    product = kind.product
    target = options.target === nothing ? default_target() : options.target
    # (before the target is looked at: what the toolchain is says which C library a program for Windows has)
    llvm_to_clang === true && target isa Target && (target = ir_target(target))
    (; target, libraries, replace_libs, nthreads) = check_options(options, name, kind; target)
    register_custom_deepcopy!() # (this can change the registry, which the compilation takes a copy of when it starts)
    target = with_vector_width(target, options.vector_width)
    stages = optimize_stages(resolve_optimize(options.optimize, target))
    # (an object of a program for a target that Julia's LLVM has no code generator for is optimized for its CPU by the `opt` of the `llc`, if there is one)
    # (not the IR, which is for something else to make into code, and not an executable that is made through IR, which a C compiler makes into code)
    through_ir = product === :executable && (llvm_to_clang === nothing ? StaticCompiler.needs_ir(target.static) : llvm_to_clang) === true
    # (an `opt` that was given to a target does not run for them either, and the optimizer is told the generic machine, as it is for any target without one)
    target = product === :llvmir || through_ir ? without_external_optimizer(target) : with_external_optimizer(target, stages.llvm, stages.level)
    (; strict, allow) = unsafe_options(options.allow_unsafe)
    settings = Settings(; strict, replace_libs, options.split_limit, options.dispatch_limit, options.slot_limit,
                        nthreads, libraries, stages, through_ir, allow,
                        # (the patterns that the program makes when it runs: of this compilation, and of no other)
                        regexes = regex_keys_of(options.regexes),
                        ffp_contract = resolve_ffp_contract(options.ffp_contract, stages, target),
                        reassoc = resolve_reassoc(options.reassoc, stages, target),
                        align_loops = resolve_align_loops(options.align_loops, stages, target, options.small),
                        wide_rng = resolve_wide_rng(options.wide_rng, stages, target),
                        vector_math = resolve_vector_math(options.vector_math, stages, target))
    return target, settings
end

## The defaults and what each option comes to
#
# The environment variables that set a default for running all the tests another way, what `:auto` is for each option (it needs the target and the stages of optimization: `resolve_options` calls these), and what
# the options that are not just a boolean are checked to be.

# `gc` is `:auto`, where the collector is available (it needs to know where the stack of the program starts): the
# program has the collector if it needs it (see `allocation_is_finite`), and not otherwise. The environment variable
# `STATIC_RUNTIME_GC` (`auto`, `false`, `true`, or a number of allocations: see `gc`) is for running all the tests (or
# any program that is compiled) with another, for finding bugs in the collector
function default_gc()
    setting = get(ENV, "STATIC_RUNTIME_GC", "")
    if !isempty(setting)
        setting == "auto" && return :auto
        n = tryparse(Int, setting)
        n === nothing || return n
        value = tryparse(Bool, setting)
        value === nothing && throw(ArgumentError("`STATIC_RUNTIME_GC` is `$setting`, which is not one of `auto`, `true`, `false` or a number of allocations"))
        return value
    end
    return Sys.isapple() || Sys.islinux() || Sys.iswindows() ? :auto : false
end

# Whether the program is optimized once more after it is linked, and whether the options that change what it computes come with that. `optimize = :O2` is the pipeline `O2` of the optimizer on the whole program (see
# `inline_internal_functions!`) and, for WebAssembly, `wasm-opt` on the module; `:O3` is the pipeline `O3` of it in its place (and `wasm-opt` as well). Neither changes what the program computes: what Julia gives, it gives.
# `optimize = true` is `:O2` and the options that do (`reassoc`, `ffp_contract`, `vector_math`, `wide_rng`: those that are `:auto`). `optimize = :llvm` or `:wasm` is only one of the two stages of `:O2` (`:llvm` is `O2`, without
# the options that change the result either). The default is `:auto`: `:O2`, and for WebAssembly `:llvm` (`wasm-opt` is a program that has to be there, and is for whoever asks for it). The environment variable
# `STATIC_RUNTIME_OPTIMIZE` (`auto`, `true`, `false`, `llvm`, `wasm`, `O2` or `O3`) sets the default, for running all of the tests with it.
function default_optimize()
    setting = lowercase(get(ENV, "STATIC_RUNTIME_OPTIMIZE", "auto"))
    return setting in ("true", "1", "yes") ? true : setting in ("false", "0", "no") ? false : setting in ("llvm", "wasm") ? Symbol(setting) : setting in ("o2", "o3") ? Symbol(uppercase(setting)) : :auto
end

# what `optimize = :auto` is for a target
resolve_optimize(optimize, target) = optimize === :auto ? (system_of(target) isa WebAssembly ? :llvm : :O2) : optimize

# What `optimize` asks for: the optimizer of LLVM after the link (`llvm`, and `level`, its pipeline: `:O2` or `:O3`), `wasm-opt` after that (for a target that has one), and the options that follow it that change
# what the program computes (`numerics`: `optimize = true` alone, which is `:O2` and those)
function optimize_stages(optimize)
    optimize isa Bool || optimize in (:llvm, :wasm, :O2, :O3) || throw(ArgumentError("`optimize` is `:auto` (the default: `:O2`, and `:llvm` for WebAssembly), `true` (`:O2` and the options that change the results), `false`, `:O2`, `:O3`, `:llvm` (the optimizer of LLVM only) or `:wasm` (`wasm-opt` only), not `$(repr(optimize))`"))
    return Stages((llvm = optimize === true || optimize in (:llvm, :O2, :O3), wasm = optimize === true || optimize in (:wasm, :O2, :O3), level = optimize === :O3 ? :O3 : :O2, numerics = optimize === true))
end

# Whether the multiplications and additions of the code of the author may be fused (`ffp_contract`): `true` or `false` as it is asked, and `:auto` (the default) is whether the program is optimized by
# LLVM with the options that change the results (`optimize = true`), and never for WebAssembly, which has no scalar `fma`: the `relaxed_madd` of a vector of one value stands in for it, and measured no faster than the
# multiplication and the addition (a loop of a polynomial was 7% slower). It is made where it is asked for.
function resolve_ffp_contract(ffp_contract, stages, target)
    ffp_contract isa Bool || ffp_contract === :auto || throw(ArgumentError("`ffp_contract` is `true`, `false` or `:auto`, not `$(repr(ffp_contract))`"))
    ffp_contract === :auto && return stages.numerics && !(system_of(target) isa WebAssembly)
    return ffp_contract
end

# Whether the operations of the code of the author may be reordered (`reassoc`): `true` or `false` as it is asked, and `:auto` (the default) is whether the program is optimized with the options that change the results (`optimize = true`).
# (For WebAssembly as well: the engine does not reorder a sum, and a loop of one is three to five times as fast when it is vectorized, for a module that is a little larger)
function resolve_reassoc(reassoc, stages, target)
    reassoc isa Bool || reassoc === :auto || throw(ArgumentError("`reassoc` is `true`, `false` or `:auto`, not `$(repr(reassoc))`"))
    return reassoc === :auto ? stages.numerics : reassoc
end

# How many bytes the innermost loops are aligned to (`align_loops`; 0 for not at all): `true` is `LOOP_ALIGNMENT`, a number is that many (a power of two), and `:auto` (the default) is `true` when the optimizer of
# LLVM runs after the link (`optimize = true`, `:O2`, `:O3` or `:llvm`), and `false` when it does not, and on WebAssembly, where the code is not what is run (the engine makes its own), and with `small = true`, which
# the padding that aligns a loop makes larger. A number, or `true`, is as it is asked.
const LOOP_ALIGNMENT = 32
function resolve_align_loops(align_loops, stages, target, small::Bool = false)
    align_loops isa Union{Bool, Integer} || align_loops === :auto || throw(ArgumentError("`align_loops` is `true`, `false`, `:auto` or a power of two (bytes), not `$(repr(align_loops))`"))
    align_loops isa Integer && !(align_loops isa Bool) && !(align_loops == 0 || ispow2(align_loops)) && throw(ArgumentError("`align_loops` is a power of two, not $align_loops"))
    system_of(target) isa WebAssembly && return 0
    align_loops === :auto && return stages.llvm && !small ? LOOP_ALIGNMENT : 0
    align_loops === true && return LOOP_ALIGNMENT
    align_loops === false && return 0
    return Int(align_loops)
end

# Whether `rand()` is made of eight lanes (`wide_rng`, see overrides/wide_rng.jl): `:auto` (the default) is `true` with `optimize = true`, and `false` without it, and on WebAssembly
# (where the vectors have no conversion of 64-bit integers to floats, and the eight lanes took 70% longer than one in a loop of `rand()`; `true` makes them there)
function resolve_wide_rng(wide_rng, stages, target)
    wide_rng isa Bool || wide_rng === :auto || throw(ArgumentError("`wide_rng` is `true`, `false` or `:auto`, not `$(repr(wide_rng))`"))
    wide_rng === :auto && return stages.numerics && !(system_of(target) isa WebAssembly)
    return wide_rng
end

# The width of the vectors that the vectorizer uses on x86-64 (`vector_width`): `:auto` leaves it to the CPU, whose tuning prefers 256 bits on the CPUs that have 512 (the vectors are 4 numbers wide, not 8), and
# 128, 256 or 512 asks for that many bits, as features of the CPU. (A number of bits that the CPU does not have is no more than it has.) It is for x86-64 only: the other architectures have their own width.
function with_vector_width(target::Target, width)
    width === :auto && return target
    width in (128, 256, 512) || throw(ArgumentError("`vector_width` is `:auto`, `128`, `256` or `512`, not `$(repr(width))`"))
    StaticCompiler.triple_arch(target.triple) == "x86_64" ||
        throw(ArgumentError("`vector_width` is for programs for x86-64, which choose among vectors of 128, 256 and 512 bits (not for `$(target.triple)`)"))
    features = width == 128 ? "+prefer-128-bit" : width == 256 ? "-prefer-128-bit,+prefer-256-bit" : "-prefer-128-bit,-prefer-256-bit"
    static = StaticCompiler.StaticTarget(target.static) # (a copy: the target that was given is as it was)
    machine = static.machine
    static.machine = typeof(machine)(machine.triple, machine.cpu, isempty(machine.features) ? features : string(machine.features, ",", features))
    return with_static(target, static)
end

# Which of the functions are made of the polynomials that vectorize (`vector_math`, see overrides/vector_math.jl): `true` is all of them and `false` none. `:auto` (the default) is none without `optimize = true`, and with it
# the functions that are faster that way on the target (`auto_vector_math`: a tuple of their names, where not all of them are)
# without it. (The results are within one unit in the last place of the true ones, and are not Julia's.)
function resolve_vector_math(vector_math, stages, target)
    vector_math isa Bool || vector_math === :auto || throw(ArgumentError("`vector_math` is `true`, `false` or `:auto`, not `$(repr(vector_math))`"))
    vector_math === :auto && return stages.numerics ? auto_vector_math(system_of(target), vector_bits(target)) : false
    return vector_math
end

# The functions that `vector_math = :auto` makes of polynomials, by how many numbers the vectors that the program uses hold. Where there is no `libm` to call (WebAssembly: a call is an import of the host) all of them. Elsewhere
# the functions that are faster than Julia's own, which have a table or a short path for the numbers that they are asked of most, where the polynomials do more work for a number and win only when the vectors are wide enough.
# Of 128 bits (two `Float64`: NEON, SSE2) these are the functions that Julia is slow at: measured, as a loop over an array of numbers up to 10, on an Apple M1 (0.46 to 0.82 of Julia's time, and at most 1.08 for numbers up to 1e-3).
# Of 256 and 512 bits they are predicted, not measured: the time of a number is a part that vectors do not shorten and a part that they do (`s + p/L` for `L` numbers), which two measurements on the M1 (the polynomial
# one number at a time and two) give for each function. The functions that are predicted to be at least 1.1 times as fast as Julia's are those. `asin` and `acos` are none of them (the vectorizer does not make a loop of them as they are called), nor are `tanh` and `exp10`. `vector_math = true` is all of them, where they are asked for.
const VECTOR_MATH_128 = (:log, :log2, :log10, :sincos, :tand, :asinh, :acosh, :atanh, :sqrt)
const VECTOR_MATH_256 = (VECTOR_MATH_128..., :atan, :log1p, :tanpi, :sind, :cosd, :exp, :cos, :expm1, :cosh)
const VECTOR_MATH_512 = (VECTOR_MATH_256..., :tan, :sin, :^, :exp2, :sinh, :sinpi, :cospi)
auto_vector_math(::WebAssembly, bits::Int) = true
auto_vector_math(::System, bits::Int) = bits >= 512 ? VECTOR_MATH_512 : bits >= 256 ? VECTOR_MATH_256 : VECTOR_MATH_128

# How wide the vectors of a program are, in bits: of 128 on AArch64 (NEON, and the SVE of most CPUs) and on x86-64 without AVX2, 256 with it, and 512 where the CPU has AVX-512 and `vector_width = 512` has asked for it (`:auto` leaves 256
# there: see `with_vector_width`). `prefer-128-bit` is 128 for any CPU. The CPU is its name (`cpu = :native` is that of the host) or the features that are given.
vector_bits(target::Target) = vector_bits(Val(target.arch), target.static.machine)
vector_bits(::Val, machine) = 128
vector_bits(::Val{:x86_64}, machine) = x86_vector_bits(machine)
vector_bits(::Val{:aarch64}, machine) = sve_vector_bits(machine.cpu)
# (the CPUs of AArch64 whose scalable vectors, SVE, are wider than 128 bits: the others that have them, such as `neoverse-n2` and `neoverse-v2`, have 128, and the width is the hardware's, which is known at run time)
sve_vector_bits(cpu::AbstractString) = cpu == "neoverse-v1" ? 256 : cpu == "a64fx" ? 512 : 128
const AVX512_CPUS = ("skylake-avx512", "skx", "cascadelake", "cooperlake", "cannonlake", "icelake-client", "icelake-server", "tigerlake", "rocketlake", "sapphirerapids",
                     "graniterapids", "emeraldrapids", "znver4", "znver5", "knl", "knm", "x86-64-v4")
const AVX2_CPUS = ("haswell", "core-avx2", "broadwell", "skylake", "alderlake", "raptorlake", "meteorlake", "arrowlake", "lunarlake", "sierraforest", "grandridge", "gracemont",
                   "znver1", "znver2", "znver3", "bdver4", "x86-64-v3")
function x86_vector_bits(machine)
    features = split(machine.features, ',')
    has(f) = ("+" * f) in features
    off(f) = ("-" * f) in features
    "+prefer-128-bit" in features && return 128
    avx512 = has("avx512f") || machine.cpu in AVX512_CPUS
    avx2 = has("avx2") || avx512 || machine.cpu in AVX2_CPUS
    avx512 && "-prefer-256-bit" in features && !off("avx512f") && return 512
    return avx2 && !off("avx2") ? 256 : 128
end

# What `allow_unsafe` says: `nothing` (the default) refuses code that can't work in a standalone binary, `true` accepts all of it (the calls that need the
# runtime abort the program if they are reached), and a name or a collection of names of runtime functions (as in the error message) accepts only those.
unsafe_options(::Nothing) = (; strict = true, allow = ())
unsafe_options(allowed::Bool) = (; strict = !allowed, allow = ())
unsafe_options(name::AbstractString) = (; strict = true, allow = (String(name),))
unsafe_options(names::Union{Tuple, AbstractVector, AbstractSet}) = all(n -> n isa AbstractString, names) ? (; strict = true, allow = Tuple(String.(names))) : bad_unsafe(names)
unsafe_options(other) = bad_unsafe(other)
bad_unsafe(other) = throw(ArgumentError("`allow_unsafe` is `nothing`, `true`, or the names of runtime functions (strings), not `$(repr(other))`"))

# what `gc` can be: `true` (the collector is always in the program), `false` (never), `:auto` (it is if the program
# needs it), or a number of allocations (the collector is always in, and runs that often)
# `nthreads`: how the tasks of the program run. 0: each runs to its end, on the stack of the one that waits (the default: no stacks, no table for the collector, the smallest programs). 1: each has a stack of its own and
# switches with the others on one thread (where the program can switch stacks: see `can_switch_stacks`). 2 or more: there are that many threads, where the program can start them (see `can_start_threads`; a program, not a library), the collector
# stops them for a collection, and each has a scheduler of its own (see `Schedulers` in overrides/tasks.jl).
function check_nthreads(nthreads, target::Target)
    (nthreads isa Integer && nthreads >= 0) || throw(ArgumentError("`nthreads` is a number of threads (0 or 1: how the tasks run on one thread), not `$(repr(nthreads))`"))
    nthreads <= 1 || can_start_threads(target.arch, system_of(target)) || throw(ArgumentError("`nthreads = $nthreads` (threads) is not made for `$(target.triple)` (AArch64 and x86-64 on macOS and Linux, except cosmopolitan, x86-64 on Windows, and WebAssembly): use `nthreads = 1`"))
    nthreads != 1 || can_switch_stacks(target.arch, system_of(target)) || throw(ArgumentError("`nthreads = 1` (tasks that have a stack of their own) is not made for `$(target.triple)` (AArch64 and x86-64, but not AArch64 on Windows): use `nthreads = 0`"))
    return Int(nthreads)
end

# `nthreads = nothing` (the default) is 0, or what the environment variable `STATIC_RUNTIME_NTHREADS` says (for running all the tests, or any program that is compiled, with tasks that have stacks) where the target
# can switch stacks, and 0 where it can not (WebAssembly): the variable is a default, and not a request that a target would refuse
function resolve_nthreads(nthreads::Nothing, target::Target)
    setting = get(ENV, "STATIC_RUNTIME_NTHREADS", "")
    wanted = isempty(setting) ? 0 : tryparse(Int, setting)
    (wanted isa Int && wanted >= 0) || throw(ArgumentError("`STATIC_RUNTIME_NTHREADS` is the number of threads (`0`, `1`, or more), not `$(repr(setting))`"))
    # (as many as the target can have: threads where it can start them, else tasks that have stacks, else none)
    # (not WebAssembly, whose threads are workers that an environment variable of the machine that makes the program does not ask for: the page that runs it has to be isolated from other origins)
    wanted >= 2 && can_start_threads(target.arch, system_of(target)) && !(system_of(target) isa WebAssembly) && return Int(wanted)
    return wanted >= 1 && can_switch_stacks(target.arch, system_of(target)) ? 1 : 0
end
resolve_nthreads(nthreads, target::Target) = check_nthreads(nthreads, target)

check_gc(gc) = (gc isa Bool || gc === :auto || gc isa Integer) ||
    throw(ArgumentError("`gc` is `true`, `false`, `:auto`, or a number of allocations, not `$(repr(gc))`"))

## The target of the options
#
# What `target` and `cpu` come to: the checks of the options that name a target or the machine, and the target that is made of them (`check_options`, which `resolve_options` calls first).

# What the keywords say, checked, and the target that the code is made for (see `checking_target` for the one that it is made with). `libraries` is what the program does with the libraries that it calls (`:system`, `:bundle`, `:error`) and `replace_libs`
# whether those with a replacement in Julia are replaced.
function check_options(options::CompilationOptions, name::Symbol, kind::EntryKind; target = options.target === nothing ? default_target() : options.target)
    (; foreign, product) = kind
    (; libraries, gc, cpu, nthreads) = options
    libraries === nothing || libraries in (:system, :bundle, :replace, :error) || throw(ArgumentError("`libraries` is `:system`, `:bundle`, `:replace` or `:error`, not `$(repr(libraries))`"))
    # (a cosmopolitan target is a program for the architecture that it is of, which `compile_executable` makes, and merges with those of the others, in one file: a library, or the code of a program, is not made for it)
    name === :compile_executable || !(target === :cosmopolitan || target isa Union{AbstractVector, Tuple} || is_cosmopolitan(target)) ||
        throw(ArgumentError("$COSMOPOLITAN_ONLY (not `$name`)"))
    # (`cpu` is for a program that is made for a triple, or the host: a `StaticTarget` or a `Target` that was made already has the CPU that it was made with)
    check_cpu(cpu)
    cpu === :auto || !(target isa StaticCompiler.StaticTarget) || throw(ArgumentError(CPU_OF_TARGET))
    if target isa AbstractString && !is_host(target)
        target = cross_target_for_cpu(target, cpu)
        cpu = :auto # (made with it)
    else
        target = resolve_target(target)
    end
    product in (:executable, :object, :llvmir) || throw(ArgumentError("`output` is `:executable`, `:object` or `:llvmir`, not `$(repr(product))`"))
    # (another system or architecture than the host's: the code is made for the host and the last steps are the target's, see cross.jl. Only a program is made for it, and not what looks at the code or a library)
    is_foreign(target) && !foreign && throw(ArgumentError("`target` is not the host's: only `compile_executable` can make a program for it (not `$name`)"))
    # (the CPU: the host's own for a program that is made for the host, and the generic one for what is made by the steps of another target: see `with_cpu`)
    target = with_cpu(target, cpu, product)
    # (`libraries` is `:system` where the program can load the libraries that are on this machine, and `:replace` where it cannot: WebAssembly, another system or architecture than the host's)
    libraries === nothing && (libraries = can_load_libraries(target) ? :system : :replace)
    replace_libs = libraries === :replace
    # (the libraries that are not replaced are bundled, where there are some for the program to load)
    replace_libs && (libraries = can_load_libraries(target) ? :bundle : :system)
    check_gc(gc)
    explicit = nthreads !== nothing
    nthreads = resolve_nthreads(nthreads, target)
    target = with_threads(target, nthreads)
    # (the threads that call a library are the host's: the collector does not know when they end, so a library has tasks on the thread that calls it, and no more)
    # (a library for WebAssembly is the exception: the threads that it has are workers that it starts itself, and what calls it is the first thread)
    if name === :compile_shlib && nthreads >= 2 && !(system_of(target) isa WebAssembly)
        explicit && throw(ArgumentError("`nthreads = $nthreads` is for programs: the threads that call a library are not the library's, so it has `nthreads = 1` (tasks on the thread that calls it) at most"))
        nthreads = 1
    end
    return (; target, libraries, replace_libs, nthreads)
end

# The CPU that a program is made for (`cpu` of `compile_executable` and the others): `:auto` is the host's own CPU, with all of its instructions and vector widths, for a program that is made for the host
# (an executable or a library), and the generic CPU of the architecture for the code that is made by the steps of another target (`output = :object` or `:llvmir`, which are made to be taken to other machines).
# `:native` is the host's CPU for those too; `:generic` is the generic CPU, for a program that is to run on any machine of the architecture; a name (`"skylake"`, `"apple-m1"`) is that CPU. The IR is made for the
# generic CPU where the steps are those of another target (see `generic_host_target`), and the machine code for the CPU that is asked for. The libraries of the machine are not for a program that is not made
# for its own CPU (`can_load_libraries`): `libraries` is `:replace` unless it is given.
check_cpu(cpu::AbstractString) = !isempty(cpu) || throw(ArgumentError("`cpu` is `:auto`, `:native`, `:generic` or the name of a CPU, not an empty string"))
check_cpu(cpu::Symbol) = cpu in (:auto, :native, :generic) || throw(ArgumentError("`cpu` is `:auto`, `:native`, `:generic` or the name of a CPU, not `$(repr(cpu))`"))
function with_cpu(target::HostTarget, cpu, product::Symbol)
    check_cpu(cpu)
    cpu === :auto && return product === :executable ? target : cross_target(target.triple)
    cpu === :native && return product === :executable ? target : native_cross_target(target.triple)
    # (the same system as the host: it is linked as the host is, and not as a target for another system is, which has no C library unless it is given one)
    made = cross_target(target.triple; cpu = cpu === :generic ? "generic" : String(cpu))
    isnothing(target.static.toolchain) && return made
    return with_static(made, StaticCompiler.StaticTarget(made.static; toolchain = target.static.toolchain))
end
function with_cpu(target::CrossTarget, cpu, product::Symbol)
    check_cpu(cpu)
    cpu === :auto || throw(ArgumentError(CPU_OF_TARGET))
    return target
end
const CPU_OF_TARGET = "`cpu` is for a program that is made for the host or for a triple (`target = \"x86_64-unknown-linux-gnu\"`): a target that is made already has its CPU, which `cross_target(triple; cpu = ...)` says"
# the target for a triple that is not the host's, with the CPU that `cpu` says (the generic one unless it is a name: the host's own is for the same architecture, whatever the system)
function cross_target_for_cpu(triple::AbstractString, cpu)
    cpu === :auto && return cross_target(triple)
    cpu === :generic && return cross_target(triple; cpu = "generic")
    cpu === :native && return triple_arch(triple) == host_arch() ? native_cross_target(triple) : throw(ArgumentError("`cpu = :native` is the CPU of the host, which `$triple` is not an architecture of: give the name of a CPU"))
    return cross_target(triple; cpu = String(cpu))
end
# the host's CPU, for the code that is made by the steps of another target
function native_cross_target(triple::AbstractString)
    machine = default_static_target().machine
    return cross_target(triple; cpu = machine.cpu, features = machine.features)
end
