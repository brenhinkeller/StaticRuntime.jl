module StaticRuntime

using Reexport: @reexport
using StaticCompiler: StaticCompiler
using GPUCompiler: GPUCompiler
using LLVM: LLVM
using InteractiveUtils: subtypes
# (the libraries of MinGW-w64 that a program for Windows is linked with, which StaticCompiler's extension for them fetches for any host, when both of these are loaded: it is what
# `cross_target("x86_64-w64-mingw32")` uses, and a Windows host's own programs)
using Mingw_jll: Mingw_jll
using Glibc_jll: Glibc_jll # (with `Pkg`, these load the extensions of StaticCompiler that fetch the C libraries of Windows and Linux targets, so that programs link by `lld` by default)
using Binaryen_jll: Binaryen_jll
using Pkg: Pkg
# StaticCompiler's own entry points (and `@override`) are replaced by ones of ours that use our method table
@reexport using StaticCompiler: StaticTarget
@reexport using StaticTools

# What is registered (the types that calls are made over, what is stated of types): one value, that a compilation takes
# a copy of
include("registry.jl")

# What a program is made for: the systems and the targets, as types
include("targets.jl")
public System, MacOS, Linux, Windows, WebAssembly, Posix, program_system, program_arch, program_nthreads, program_wide_rng

# The runtime that is linked into programs (a module of its own), our method table, and our LLVM passes
include("runtime/runtime.jl")
using .Runtime: attempt, rethrow_interrupt, link_runtime!, UnsupportedCodeError, LibraryCallError
include("method_table.jl")   # our method table, `@override`, and the parameters of our compilations
include("llvm.jl")           # the type tags of the objects that a program allocates, and the LLVM pipeline of our compilations: vectorizers, tags

# The overrides of Base that make what it does compile, by what they are for
include("overrides/strings.jl")    # building strings, CRC32c, `LazyString`
include("overrides/unicode.jl")     # Unicode without utf8proc: the properties of characters, grapheme breaks and normalization, from tables made from it
include("overrides/collections.jl") # vector literals, tuples, `prod`, `splice!`, `unsafe_wrap`, `Dict` of pairs
include("overrides/system.jl")     # time, `sleep`, locks, `exit` and `atexit`, libraries
include("overrides/io.jl")         # streams of libc, files, and `IOContext`
include("overrides/windows.jl")    # what files, directories, the environment and the system are on Windows
include("overrides/printing.jl")   # print, println, show, display, sprint, repr, and color
include("overrides/symbols.jl")    # Symbols that are made when the program runs
include("overrides/objectid.jl")   # objectid, so that a struct can be the key of a Dict
include("overrides/iddict.jl")     # IdDict, and with it deepcopy
include("overrides/deepcopy.jl")   # deepcopy of any struct
include("overrides/bignum.jl")     # BigInt and BigFloat
include("overrides/regex.jl")      # Regex
include("overrides/filesystem.jl") # The file system, the environment, the process
include("overrides/paths.jl")      # the paths of a program made on a Windows host
include("overrides/process.jl")    # Starting other programs: run, success, read of a Cmd
include("overrides/logging.jl")    # @warn, @info and @error, to the standard error
include("overrides/gc.jl")         # The garbage collector, from the program, and finalizers
include("overrides/tasks.jl")      # Tasks that run to completion: @async, Channel, wait, fetch
include("overrides/threads.jl")    # OS threads: `start_thread`, `threadid`
include("overrides/wide_rng.jl")   # `wide_rng`: eight generators of random numbers side by side, as vector instructions
include("overrides/vector_math.jl") # `vector_math`: `exp` made of a polynomial that the vectorizer of LLVM can use
include("overrides/timers.jl")     # `Timer`: a task that sleeps until the time, and wakes those that wait

# Inference: what the compiler does with what Julia's inference leaves to the runtime. The state of a compilation, and
# the interpreter, come first: the others extend them.
include("inference/compilation.jl")     # the state of a compilation, the key of what it infers, and what is found while a method is inferred, kept with its result
include("inference/interpreter.jl")     # our interpreter: its method table, limits, and the small hooks
include("inference/redirect.jl")        # calls replaced by other calls while they are inferred
include("inference/dispatch.jl")        # calls on abstract types, split over the types that values can have
include("inference/tuples.jl")          # tuples of a few kinds, splats, fields by an index that is not known
include("inference/closures.jl")        # calls of functions that are not known: candidates, callbacks, listeners; and `@cfunction`: C functions that call functions of the program
include("inference/noted.jl")           # types that the program notes, for the code that reads a value of any of them (`deserialize`)
include("inference/boxes.jl")           # the types of what the boxes of closures hold
include("inference/slots.jl")           # the types of what slots of abstract types (`Vector{Any}`, `x::Any`) hold
include("inference/types_as_values.jl") # slots that hold types (`Vector{Type}`), and keywords that are types
include("inference/objects.jl")         # the objects that the program has as constants, known one by one
include("inference/object_calls.jl")    # code of its own for each such object (`object_call`, `keyed_method`)
include("inference/assume.jl")          # types that are stated: `@assume f(::A)::R`, `@assume_field S.x::T`
include("inference/optimize.jl")        # the hooks of the optimizer, and the rewrites of the optimized code
include("inference/sincos.jl")          # `sin` and `cos` of the same number, made by one `sincos`
include("inference/passes.jl")          # the passes of a compilation, and what each takes from the one before
include("inference/diagnostics.jl")     # why an entry point does not infer to a concrete type
include("overrides/regex_replace.jl")   # Regex without PCRE2, for `libraries = :replace`: what replaces the functions of `Base.PCRE`

# Testing programs: differential testing against Julia, and what the code of a program needs
include("testing.jl")    # Differential testing: compiled executable vs. ordinary Julia

# What a process finds out about itself (the addresses of its objects, its worlds, which of its modules are Julia's) is
# the process's: when this package is loaded from its compiled image it is found out again, and not taken from the
# process that compiled it (which a workload, see `precompile.jl`, has filled it in). The registrations (`REGISTRY`) are
# the package's, and are kept. What the analysis of the slots found of a method is kept with the result of its inference
# (`SlotFactsResult`), which is in the cache, and goes with it. A compilation changes no table of the process that
# another one looks at.
function __init__()
    COMPILING.value[] = nothing
    LAST_COMPILATION[] = nothing
    return nothing
end

# The entry points: StaticCompiler's (`compile_executable`, `compile_shlib`, `static_code_*`), with our method table,
# our runtime linked into the code they make (`link_runtime!`), and the passes of a compilation (inference/passes.jl)
# around them; and the `main` of an executable, which gives a program its command line.

# The target: the host, as StaticCompiler's own default, but, on macOS, with a version in the triple. StaticCompiler's
# triple for it has none (`aarch64-apple-darwin`), so the object files have no "platform load command", which says what
# system they are for, and the linker of recent versions of macOS warns about each (`no platform load command found in
# 'x.o', assuming: macOS`). The oldest version that exists for the architecture is used, which is what the binary says
# that it needs at least.
# The host's target with the generic CPU of its architecture, for the code of a program that is made for another target (or only as an object): Julia's code generation chooses the vectors and the
# instructions by the CPU, and the machine code is made after by the target's own generic machine, which has not the host's extensions (the scalable vectors of SVE, for one, are not made
# into machine code without it: "Don't know how to legalize this scalable vector type").
# (Not `retarget = true` of `StaticTarget`, which takes the generic CPU with the triple that LLVM has for the host, `aarch64-apple-darwin22.6.0` on a Mac: the code that Julia's code generation makes with it
# is not the same, and a program for WebAssembly was left without the `showerror` of a caught error, as the types of its slots came out differently. This is the triple that the programs for the host are made with.)
function generic_host_target()
    triple = StaticCompiler.target_triple(default_static_target())
    return StaticCompiler.StaticTarget(triple, "generic", "")
end

# what StaticCompiler is given of a target for the checks of the code: the host's generic one for a target that is made by retargeting (its code is the host's, with its own CPU left out: see `cross_target`)
checking_target(target::Target) = is_cross(target) ? generic_host_target() : static_target(target)

# the host's own target (a `HostTarget`, see cross.jl), as the host's C compiler links it (on Windows, with the `Float16` conversions of the program: `host_own_target`)
default_target() = host_own_target(Target(default_static_target()))

function default_static_target()
    Sys.isapple() || return StaticCompiler.StaticTarget()
    arch, minimum = Sys.ARCH === :x86_64 ? ("x86_64", "10.13.0") : ("aarch64", "11.0.0")
    features = LLVM.host_cpu_features()
    # On Apple Silicon, without `fuse-literals`: the CPU model of the Apple cores has it, and with it the code generator
    # makes every floating-point constant that is not tiny from four integer instructions (`mov`, three `movk`) and a
    # `fmov`, in place of one load from the constant pool, which is what it does for the generic CPU, and what the C
    # library does. The math functions of Julia (`log`, `exp`, `atan`, `pow`, ...) have tens of constants each, and are
    # 15% to 35% slower with it; nothing else changes, in speed or size.
    arch == "aarch64" && (features = isempty(features) ? "-fuse-literals" : features * ",-fuse-literals")
    return StaticCompiler.StaticTarget(string(arch, "-apple-macosx", minimum), LLVM.host_cpu_name(), features)
end

# StaticCompiler's entry points, with our method table as the default, and the runtime of this package installed in the
# code that they generate (`llvm_postprocess`). The check that an entry point infers to a concrete type is made before
# the code is: when a call over the types that the program makes was seen and what the slots of the program hold is not
# analyzed yet, or not settled, an entry that is `Union{}` may be so because the types of what is read from the slots
# are not known (`attr.inputs[key]` is an `Input` that is not known to be an `Input{ComputeGraph}`, and what is called
# on its fields has no method for the types that are tried). The analysis is made where the code that is compiled is
# inferred (`drive_inference!`, not the inference that the check is made of), so that is done for it, of the entry that
# is compiled (`rooted`: the one that has the targets of the `@cfunction`s), without making its code: if the types of
# the slots are others then, the pass is made again with them (`SlotsChanged`, which is thrown from there), and if they
# are what they were, the check is made again, and says what it found.
function early_entry_check(c, @nospecialize(args), @nospecialize(rooted); method_table, params, target)
    started = time()
    try
        check_entry(args[1], args[2]; method_table, params, target)
        note_time!(:entry_check, started)
        trace_on() && trace("check of the entry point: ", round(time() - started; digits = 1), " s")
        return
    catch e
        # (in any pass that the slots are still analyzed in: what one pass finds of them can make what is read from
        # others be known in the next, `model.moi_backend` of JuMP, a `CachingOptimizer` that is made of what is read
        # from the one that was there)
        # (and the types that the program makes, which are kept up when the slots are given up: see `analyze_universe!`)
        slots_settling = c.slots.mode === :on && c.slots.passes < SLOT_PASS_LIMIT
        universe_kept = c.slots.mode === :off && c.settings.universe
        (e isa InferenceError && (slots_settling || universe_kept)) || rethrow()
    end
    note_time!(:entry_check, started)
    trace_on() && trace("check of the entry point (not settled): ", round(time() - started; digits = 1), " s")
    job = StaticCompiler.static_job(rooted[1], rooted[2]; method_table, params, target)
    precompile(job)
    started = time()
    check_entry(args[1], args[2]; method_table, params, target)
    note_time!(:entry_check, started)
    trace_on() && trace("check of the entry point, again: ", round(time() - started; digits = 1), " s")
    return
end

# What an entry point is, for what `front_end` does with the code (each entry point says it in `kind`): `program` (what is linked: its entry point is checked first, and its libraries are bundled), `foreign` (it can be made
# for another system or architecture than the host's, which only a program can: not what looks at the code, or a library), `bounded` (the runtime is linked to it as a whole program: see `link_step`), and `product`
# (`:executable`, `:object` or `:llvmir`: what is made of a program, see `compile_executable`).
Base.@kwdef struct EntryKind
    program::Bool = false
    foreign::Bool = false
    bounded::Bool = false
    product::Symbol = :executable
end

include("options.jl")                      # the options of a compilation: `CompilationOptions` (what the caller says), what each comes to for a target (`Settings`), and the checks of them

include("cross.jl")                       # programs for another architecture or system: `target = "x86_64-apple-macosx11.0.0"`
include("wasm.jl")                        # what is particular to WebAssembly

# the `Regex`es that are constants of the program: each is given a program (see `overrides/regex_replace.jl`)
function register_regex_constants!(mod, c)
    table = program_object(c, RegexTable)
    for re in Runtime.regex_constants(mod)
        key = (String(re.pattern), UInt32(re.compile_options))
        haskey(table.index, key) || add_regex!(table, key, build_regex_program(key...)::RegexProgram)
    end
    return nothing
end

# The entry points (`compile_executable`, `compile_shlib`, `static_code_typed`, `static_llvm_module`) each say what they make of the code of the program, in their own body, and
# `front_end` does what they share. What it does, in order:
#   1. `check_options`: what the keywords can be, and the target and libraries that follow from them
#   2. `link_step`: what is done to the code when it is made (the runtime is linked to it)
#   3. the passes of a compilation (inference/passes.jl) around `make`, the function that makes the code (for the entry point), which is given the entry point, the options for StaticCompiler, and the other keywords
#   4. the libraries that the program needs are bundled with it, where they are (`program`)
# Which of what it does is for the entry point is said by its `kind` (see `EntryKind`).


# What is done to the code of a program when it has been made, as a function of the module (`llvm_postprocess`): the runtime is linked to it (`link_runtime!`).
# The code keeps its debug information until it has been accepted, which is what says where in the Julia code the calls of the runtime that it refuses are:
# `link_runtime!` removes it then, as `strip` says. (The code was made without it, and made again with it when it was refused: that was twice the time of what is
# refused.) `inspect_llvm`, for the tests, is given the module as it is before the runtime is linked to it, and does not change it (see `input_dependent_cases` in testing.jl).
# Whether the program reaches the random number generator that the extension for `Random` keeps in the dummy task: it has inferred the methods of the extension that read or write the state (`getstate`, `setstate!`) or make a number (`rand`: with `wide_rng`). Then, and only
# then, the runtime seeds the generator before `main` (`rng_seed_ir`)
function uses_random_numbers(c::Compilation)
    ext = Base.get_extension(@__MODULE__, :StaticRuntimeRandomExt)
    ext === nothing && return false
    return any(((mi, _),) -> mi.def isa Method && mi.def.module === ext && mi.def.name in (:getstate, :setstate!, :rand), c.inferred)
end

# The machine that the optimizer is told of: the target's own, and where Julia's LLVM has no code generator for it (x86-64 on Apple Silicon, say) the host's generic one that the IR is made for, as
# a pass of the optimizer vectorizes nothing without one
function optimizer_machine(static::StaticCompiler.StaticTarget)
    machine = static.machine
    StaticCompiler.julia_llvm_has(machine.triple) && return machine
    isnothing(static.opt) || return nothing # (the `opt` of the target optimizes for its CPU after, which is what the generic machine would only stand in for)
    return something(static.codegen, machine)
end

# (the IR that a C compiler makes into code is not for the CPU of this host: its compiler is told a generic one, and a vector of the host's (scalable ones, of SVE) is one that it can not select)
portable_machine(machine) = (; triple = machine.triple, cpu = "generic", features = "")

# (what the link of a program is told: the options as they are for the target, and the kind of entry point. `portable`: the IR is made into code by a C compiler, which is told a generic CPU)
function link_step(options::CompilationOptions, settings::Settings, kind::EntryKind)
    (; gc, merge_functions, strip, inspect_llvm) = options
    (; libraries, replace_libs, nthreads, ffp_contract, reassoc, align_loops, strict, allow) = settings
    (; bounded) = kind
    optimize = settings.stages.llvm ? settings.stages.level : false
    portable = settings.through_ir
    return function (mod)
        comp = compilation()
        report_registered_dispatch(comp)
        inspect_llvm === nothing || inspect_llvm(mod)
        # (the functions that are the same code, which are the specializations of one method for types that are laid out alike: `print` of each kind of number. One stands for the others. This is before the runtime
        # is linked and the code inlined, which make them different, and after the tests' look at the code, which is of the functions of the cases)
        Runtime.inline_vector_math!(mod)
        merge_functions && Runtime.merge_functions!(mod)
        reassoc && Runtime.allow_reassociation!(mod)
        ffp_contract && Runtime.allow_contraction!(mod)
        replace_libs && register_regex_constants!(mod, comp)
        started = time()
        linked = link_runtime!(mod; system = system_of(comp.target), arch = comp.target.arch, nthreads, strict, allow, gc, libraries, optimize, align_loops, strip, bounded, machine = portable ? portable_machine(comp.target.static.machine) : optimizer_machine(comp.target.static),
                               cfunctions = comp.closures.cfunction_roots, libraries_used = comp.libraries,
                               known_objects = vcat(comp.objects.keyed_objects, collect(Any, keys(comp.slots.scan_cache))), random_numbers = uses_random_numbers(comp))
        note_time!(:link_runtime, started)
        trace_on() && trace("linking the runtime (and embedding the constants): ", round(time() - started; digits = 1), " s")
        return linked
    end
end

# `make(entry_args, job, kw)` makes the code of the entry point: `job` is what StaticCompiler is asked with (`method_table`, `params`, `target` (a `Target`: see cross.jl), `llvm_postprocess`, `strip`, `small`), and `kw` the other keywords.
function front_end(make, name::Symbol, options::CompilationOptions, @nospecialize(args...);
                   kind::EntryKind = EntryKind(), method_table = method_table, params = nothing, kwargs...)
    (; program, foreign, bounded, product) = kind
    target, settings = resolve_options(options, name, kind, get(kwargs, :llvm_to_clang, nothing))
    (; libraries, stages) = settings
    checked_for = checking_target(target)
    # With a postprocess of the caller's, the code is given to it as `strip` says.
    (; small, strip) = options
    ours = options.llvm_postprocess === nothing
    postprocess = ours ? link_step(options, settings, kind) : options.llvm_postprocess
    kw = NamedTuple(kwargs)
    # (the closures below take the arguments from `entry`: a closure has the types of what it captures, so that one that captured the function of the program would be compiled again
    # for each program, and `Ref{Any}` is the same type for all of them)
    entry = Ref{Any}(args)
    result, c = compile_passes(settings; target) do c
        job_params = params === nothing ? OverridesParams(c) : params
        entry_args = rooted_arguments(c, entry[])
        # (in the latest world once more: `rooted_arguments` defines the functions that the `@cfunction`s of the program call, which are what the code of this pass is made of)
        Base.invokelatest(c, Ref{Any}(entry_args), job_params) do c, entry_ref, job_params
            entry_args = entry_ref[]
            given = entry[]
            if program && length(given) >= 2 && given[1] isa Function && is_signature(given[2])
                early_entry_check(c, given, entry_args; method_table, params = job_params, target = checked_for)
            end
            job = (; method_table, params = job_params, target, llvm_postprocess = postprocess,
                   strip = !ours && strip, small, optimize = stages.wasm)
            make(entry_args, job, kw)
        end
    end
    program && libraries === :bundle && result isa AbstractString && Runtime.bundle_libraries(result, c.libraries[])
    return result
end

# The one place that the compilation is entered in the latest world: the function that is compiled may have been defined after the call that
# this is called from began (in a test, a script, a function that defines it), and what is called from here, which looks at the methods of it, sees them
function run_front_end(make, name::Symbol, @nospecialize(args...); kwargs...)
    options, rest = parse_options(kwargs)
    return run_front_end(make, name, options, args...; rest...)
end
function run_front_end(make, name::Symbol, options::CompilationOptions, @nospecialize(args...); kwargs...)
    return Base.invokelatest(front_end, make, name, options, args...; kwargs...)
end

## The entry points of a program: the signatures that `compile_executable` is given
#
# What the program runs is `f(args::Vector{String})` (`CommandLine`), `f()` (`NoArguments`), or anything else, which is the `main(argc, argv)` of C: `f` is what StaticCompiler is given, as it is, and so are the other arguments (which
# are also those of a vector of functions). The `types` that are given say which, as a tuple of types, or the type of a tuple, which is what they are made into (`Base.to_tuple_type`), and StaticCompiler takes both. The first two are made
# into a `main(argc, argv)` of their own.
const CommandLine = Tuple{Vector{String}}
const NoArguments = Tuple{}
const CMain = Tuple{Int, Ptr{Ptr{UInt8}}}

"The arguments of the command line, without the name of the program, as in `Base.ARGS`. (Not inlined: the allocations in its loop are as many as the arguments, which `allocation_is_finite` has to know.)"
@noinline function command_line_arguments(argc::Int, argv::Ptr{Ptr{UInt8}})
    args = Vector{String}(undef, max(argc - 1, 0))
    for i in 2:argc
        args[i - 1] = unsafe_string(unsafe_load(argv, i))
    end
    return args
end

# The exit status of the program is the integer that `f` returns, and 0 if it returns something else (`nothing`, for
# one): the entry point that StaticCompiler makes of `f` itself has whatever is in the register of the result, when `f`
# does not return an integer.
exit_status(status) = status isa Integer ? Int(status) : 0

# what the entry point of `f` does
run_entry(::Type{CommandLine}, f, argc::Int, argv::Ptr{Ptr{UInt8}}) = exit_status(f(command_line_arguments(argc, argv)))
run_entry(::Type{NoArguments}, f, argc::Int, argv::Ptr{Ptr{UInt8}}) = exit_status(f())

# A function `main(argc::Int, argv::Ptr{Ptr{UInt8}})` that runs `f` as the signature says, named `name`. The entry point of the
# executable has the name of the function, so it is made in a module of its own.
function entry_point(types::Type{<:Union{CommandLine, NoArguments}}, f, name::AbstractString)
    entry = Module(:StaticEntryPoint)
    Core.eval(entry, :(function $(Symbol(name))(argc::Int, argv::Ptr{Ptr{UInt8}})
        return $run_entry($types, $f, argc, argv)
    end))
    return Core.eval(entry, Symbol(name)) # (evaluated in the latest world, where the function is defined)
end
entry_point(f, name::AbstractString) = entry_point(CommandLine, f, name)

"""
    compile_executable(f::Function, [types], [path], [name]; kwargs...)
    compile_executable([(f::Function, types), ...], [path], [name]; kwargs...)

Compile the function `f` to a standalone executable, and return the path to it. `path` is the directory that it is made in (the current directory), and `name` its name (that of `f`).

The argument `types` may be specified as a tuple of types, or as the equivalent tuple type, but must fit one of three scenarios
1. `f()`, with `types` omitted or empty (`()`): the function has no arguments; the function needs no arguments. May return an integer exit code; anything else will be replaced by `0`
2. `f(args::Vector{String})`, with `types` as `(Vector{String}): a Julia-style entry, with `args` as in `ARGS` of a Julia script. May return an integer exit code; anything else will be replaced by `0`
3. `f(argc::Int, argv::Ptr{Ptr{UInt8}})`, with `types` as `(Int, Ptr{Ptr{UInt8}})` : a C-style entry. Must return an `Int` or `Int32` by law.

# Keywords

* `target`: what the program is made for, a triple (`"aarch64-unknown-linux-gnu"`) or a [`cross_target`](@ref): the host's own system and architecture by default (see [Cross-compiling](@ref)).
* `output`: `:executable` (the default), or `:object` or `:llvmir`, which give the object file or the IR for the target instead of the executable, to link some other way.
* `allow_unsafe = nothing` (the default) rejects code that can't work in a standalone binary with an [`UnsupportedCodeError`](@ref): calls that need the Julia runtime (most often, dynamic dispatch), or references to Julia objects by their address
  (code that is only on the way to an error is not rejected: it is replaced by a stop with a message). `allow_unsafe = true` compiles it anyway, with the calls that need the runtime aborting the program if they are reached, and a name or a collection of names of runtime functions
  (as in the error message) accepts only those (see [Code that needs the Julia runtime is rejected](@ref)).
  A call on a value of `Any`, or of an abstract type that can't be listed, is made over the registered types (see [`add_dispatch_candidates!`](@ref)).
* `options` is a [`CompilationOptions`](@ref) that has the options below (all but `output`), which a keyword of the call replaces; it is also the first argument that the entry point can be given (`compile_executable(options, f, types)`), for compiling several programs the same way.
* `libraries` is where the program looks for the libraries that it calls functions of (`BigInt`, `Regex`, a JLL, a library of yours): `:system`, at the path that they have when compiling (the default), `:bundle`, in the folder `lib` next to the program, `:replace`, with the replacements
  in Julia for those that have them (and `:system` or `:bundle` for the rest), the default for the targets that can't load a library (WebAssembly, another system or architecture than the host's), or `:error`, which allows none and fails with a [`LibraryCallError`](@ref) (see [Libraries: `BigInt`, `BigFloat`, `Regex`, JLLs and libraries of your own](@ref)).
* `regexes` is a collection of the patterns (strings, `Regex`es or `(pattern, options)`) of the `Regex`es that the program makes when it runs, for `libraries = :replace`, which makes a program for each pattern when it compiles: the ones that are constants of the program need no mention (see [Regex without PCRE2](@ref)). It is for this compilation, and for no other.
* `gc` says whether the program has a garbage collector: `:auto` (the default, where the collector is available) has one only if the program needs it, `true` always, `false` never, and a number (`gc = 100`) is `true` that also collects every that many allocations, for finding bugs in the collector (see [Memory and the garbage collector](@ref)).
* `nthreads` says how the tasks of the program run: `0` (the default; the environment variable `STATIC_RUNTIME_NTHREADS` is for running all the tests with another) each task runs to its end, on the stack of the one that waits, with no stacks and the smallest programs; `1`, each task has a stack of its own and the scheduler is that of Julia on one thread (AArch64 and x86-64 programs, but AArch64 not for Windows). `2` or more is experimental: that many OS threads (macOS, Linux and Windows, not cosmopolitan; for programs, not libraries), with the collector stopping them, each with a scheduler of its own: `Threads.@spawn`, `Threads.@threads`, locks and channels run on them (see [Tasks](@ref)).
* `cpu` is the CPU that the program is made for: `:auto` (the default) is the host's own for a program for the host, and the generic one of the architecture for any other target and for `output = :object` and `:llvmir`; `:native` is the host's CPU for those too, `:generic` the generic CPU, and a name (`"skylake"`) that CPU (see [The CPU of a target](@ref)). It is not for a target that was made already (`cross_target(triple; cpu = ...)`).
* `optimize` (`:auto` by default, which is `:O2`, and `:llvm` for WebAssembly) optimizes the program once more after it is linked, which can make recursion and allocation faster; `optimize = false` does not. `:O2`, `:O3` and `true` have `wasm-opt` of [Binaryen](https://github.com/WebAssembly/binaryen) optimize the module of a program for WebAssembly too (see [WebAssembly](@ref)). `optimize = :O2` is that and nothing that changes what the program computes (what Julia gives, it gives, in the same digits), `optimize = true` is `:O2` and the options below that do (`reassoc`, `ffp_contract`, `vector_math` and `wide_rng`: they are the ones that are `:auto`), and `optimize = :O3` runs the pipeline `O3` of LLVM in place of `O2`, with none of them (they can be asked for, each as a keyword): `:O2` already has the one thing of it that was found to matter (loops of a few iterations, such as those over the five bodies of an n-body program, are unrolled completely, which makes that program twice as fast), and the rest of `O3` made no program faster in the benchmarks and `fib` 15% slower. `optimize = :llvm` is the first only (with `O2`), and `optimize = :wasm` the second only. The options that are `:auto` (`reassoc`, `ffp_contract`, `vector_math` and `wide_rng`) are on with `true` and off with `false`, `:O2`, `:O3`, `:llvm` and `:wasm`: the sum of a loop of floating-point numbers is in the order of the program, and the results are Julia's. And `small = true` makes a smaller file, by leaving out what the program does not look at (see [Binary size](@ref)).
* `merge_functions` (`true` by default; `false` leaves them) merges the functions that are the same code before the runtime is linked (LLVM's `MergeFunctions`): the specializations of one method for types that are laid out alike (`print` of each kind of number) become one. A program that prints and shows many types is up to a fifth smaller; one that does not is as it was.
* `ffp_contract` (`:auto` by default) lets the multiplications and additions of your code be fused: `a * b + c` is one `fma` instruction where the CPU has it (all of AArch64, and x86-64 with `cpu = :native` on a CPU that has `fma`), which is faster for loops of arithmetic (the same as C compiled by `clang`, which does this by default: 1.2 to 1.3 times for an ensemble of ODEs and a molecular dynamics) and rounds once instead of twice, so the result is not the last digit that Julia gives. `:auto` is `true` with `optimize = true` and `false` without it (`:O2`, `:O3` and `:llvm` too), and always `false` for WebAssembly (which has no scalar `fma`, and the instruction that stands in for it is no faster: `true` makes it there); `true` and `false` are as they say. It is what `muladd` and `@fastmath` do for the code that they are in, for all of the code that is yours: not `Base`, the standard libraries, or the code of this package (functions such as `x^y` are exact only if each operation is rounded). Where the sum of a loop is a chain that is made in the order of the program and the product is not in it (`s += a[i] * b[j]`), it is not fused: the `fma` takes longer than the addition, and makes the loop slower.
* `wide_rng` (`:auto` by default) makes `rand()` of eight xoshiro256++ generators side by side (eight numbers for one step of vector instructions: a loop of random numbers is about 30% faster): `:auto` is on with `optimize = true` and off without it (`:O2`, `:O3` and `:llvm` too), and off for WebAssembly, where the eight lanes are slower (`true` makes them there). The numbers are not Julia's, for the same seed, but they are reproducible: the same for a seed, in each task, whatever the threads do. A task that stops, `getstate` (`rand!` of an array, `copy` and `seed!` ask for it) and a task that is made put the state of the lanes in the four words of the task, and the lanes are made again from them.
* `vector_math` (`:auto` by default, which is on with `optimize = true`, for the functions that are faster that way for the vectors that the program uses: on vectors of 128 bits (AArch64, x86-64 without AVX2) `log`, `log2`, `log10`, `sincos`, `tand`, `asinh`, `acosh`, `atanh` and `sqrt`, with 256 bits (AVX2) 9 more, with 512 (AVX-512, `vector_width = 512`) 7 more again, and all of them for WebAssembly; `true` is all of them) makes `exp`, `exp2`, `exp10`, `log`, `log2`, `log10`, `sin`, `cos`, `sincos`, `tan`, `sinpi`, `cospi`, `sincospi`, `tanpi`, `sinh`, `cosh`, `tanh`, `atan` (of one number and of two), `asin`, `acos`, `asinh`, `acosh`, `atanh`, `sind`, `cosd`, `tand`, `log1p`, `expm1`, `sqrt` and `^` of two numbers (the power of a `y` that is not an integer) of `Float64` (and the same of `Float32`, by rounding those) of polynomials of the argument and no table, which the vectorizer of LLVM can use: a loop over an array of random numbers takes about 1.4 times less time for `exp` (1.9 for WebAssembly), 2 times less for `log`, 3 times less for `sin`, `cos` and `tan`, 5 times for `sinh` and `cosh`, 3 times for `sqrt`, 2 to 4 times for `tanh`, the inverse trigonometric and hyperbolic functions, 4 for `sind`, `cosd` and `tand` of large angles, and 4 to 5 for `log1p` and `expm1`. With SpecialFunctions.jl loaded, `erfc` of a `Float64` or `Float32` is made so as well (with `libraries = :replace` too, which does without the math library that it calls) (2 times less for a loop on a CPU and 20 times less on WebAssembly, which is what the cumulative distribution of a normal distribution is made of), within 6 units in the last place, and so is `erf` (1.2 times less on a CPU and 1.3 on WebAssembly), within 1.5. `x^y` is within 0.83 (Julia's own, 0.52), and takes 1.14 times as long as Julia's on this CPU, and 0.72 times as long on WebAssembly: it gains where a vector has more than two numbers in it. The other results are within 0.65 to 1.8 units in the last place of the true ones (Julia's are within 0.5 to 0.8: `src/overrides/vector_math.jl` has each), so a digit can differ from Julia's. Two things are not as Julia has them, as a branch that throws keeps a loop from being vectorized: `log`, `log2`, `log10` and `sqrt` of a negative number are `NaN` and not a `DomainError`, and `sin`, `cos`, `sincos` and `tan` of an infinity, or of a number of more than 1e8 (`sinpi`, `cospi`, `sincospi`, `sind`, `cosd` and `tand`: 1e15), are `NaN`, and so are `asin`, `acos`, `acosh`, `atanh` and `log1p` outside of their domains, and `x^y` of a negative `x` and a `y` that is not an integer. `:auto` is on with `optimize = true` and off without it (`:O2`, `:O3` and `:llvm` too).
* `align_loops` (`:auto` by default) starts the innermost loops at a multiple of 32 bytes (`true`, or a power of two of bytes), by the metadata `llvm.loop.align`: the same loop can be a few percent faster or slower for where it is in memory. `:auto` is on with `optimize` (`true`, `:O2`, `:O3` or `:llvm`) and off without it, off with `small = true` (the padding makes the file larger), and always off for WebAssembly. The padding is at most that many bytes for a loop.
* `vector_width` (`:auto` by default) is the width of the vectors that LLVM makes of loops, for a program for x86-64: `128`, `256` or `512` bits, and `:auto` is what the CPU prefers, which on those that have 512 is 256 (4 numbers of 64 bits, where 512 is 8). `vector_width = 512` has the program use them, where the CPU of the program has them (see `cpu`); it is not always faster, as some CPUs run more slowly while they do (which is why LLVM prefers 256). Other architectures are not asked: it is an `ArgumentError`.
* `reassoc` (`:auto` by default, which is on with `optimize = true`, and off with `:O2`, `:O3` and `:llvm`) lets the additions, subtractions, multiplications and divisions of your code be reordered, as `@fastmath` does but without `nnan` and `ninf` (numbers that are not finite are as they are): the sum of a loop is vectorized or made in several sums that are done together, a division by a constant is a multiplication by its reciprocal (the sign of a zero is kept). The result is not always the last digit that Julia gives (the sum of a loop is in another order). It is for the code that is yours only, as `ffp_contract` is, and it is marked before the first optimization of LLVM, which vectorizes, so the sums of loops are vectorized with no other option (`nbody` 47% and `cg` 23% faster). A recursion that adds up floats (`x + f(n - 1)`, which is not a tail call) is made a loop, where it is not with `:O2` (it overflows the stack for a large `n`): LLVM does that only for an operation that may also ignore the sign of a zero (`nsz`), which these instructions have, and the sums of loops do not. Only a function that calls itself is looked at, not a pair of functions that call each other.
* `split_limit` (`64`), `dispatch_limit` (`16`) and `slot_limit` (`64`) are how far calls on abstract types and on `Any` are expanded: `split_limit` is the most calls that one call is split into, `dispatch_limit` the most subtypes of an abstract type that a call is made over without being asked, and `slot_limit` the most types that a slot holds before it is given up. They bound compile time and size (see [Dynamic dispatch on abstract types and on `Any`](@ref)).
* `method_table` is the table of overrides that is compiled with ([`StaticRuntime.method_table`](@ref) by default, see [`@override`](@ref)).
"""
compile_executable(f::Function; kwargs...) = compile_executable(f, NoArguments; kwargs...)
compile_executable(f::Function, types::Tuple, args...; kwargs...) = compile_executable(f, Base.to_tuple_type(types), args...; kwargs...)
function compile_executable(f::Function, types::Type{<:Union{CommandLine, NoArguments}}, path::AbstractString = pwd(), name::AbstractString = string(nameof(f)); kwargs...)
    return compile_executable(entry_point(types, f, name), CMain, path, String(name); kwargs...)
end
function compile_executable(@nospecialize(args...); output::Symbol = :executable, kwargs...)
    options, rest = parse_options(kwargs)
    cosmopolitan = resolve_cosmopolitan(options.target)
    cosmopolitan === nothing || return make_cosmopolitan(cosmopolitan, options, args...; output, rest...)
    return compile_program(options, args...; output, rest...)
end
# (the program for one target: for the host, another system or architecture, or one architecture of an executable of cosmopolitan)
function compile_program(options::CompilationOptions, @nospecialize(args...); output::Symbol = :executable, kwargs...)
    kind = EntryKind(; program = true, foreign = true, bounded = true, product = output)
    return run_front_end(:compile_executable, options, args...; kind, kwargs...) do (@nospecialize entry_args), job, kw
        (output === :executable ? make_executable : make_object)(entry_args...; job..., output, kw...)
    end
end

"""
    compile_script(path, [dir], [name]; evaluate = :init, globals = :promote, scope = :soft, kwargs...)
    compile_script_string(code, [dir], [name]; filename = "script.jl", kwargs...)

Compile the Julia script in the file `path` (or the code in `code`) to an executable that does what `julia script.jl args...` does, and give the path of it. The program has
`ARGS`, the arguments of the command line. See `docs/src/scripts.md`: what the compiler works out when compiling, and what is left for the program.

`dir` is where the executable is made (the current directory) and `name` its name (that of the file). The other keywords are those of [`compile_executable`](@ref).
"""
function compile_script(path::AbstractString, args...; kwargs...)
    isfile(path) || throw(ArgumentError("there is no file $path"))
    return compile_script_string(read(path, String), args...; filename = path, kwargs...)
end

function compile_script_string(code::AbstractString, args...; filename::AbstractString = "script.jl", evaluate::Symbol = :init, globals::Symbol = :promote, scope::Symbol = :soft, kwargs...)
    main = lower_script(code, filename; evaluate, globals, scope)
    return compile_executable(main, (Vector{String},), script_destination(filename, args...)...; kwargs...)
end

"""
    compile_shlib(f, types, [path], [name]; kwargs...)
    compile_shlib([(f, types), ...], [path], [name]; kwargs...)

Compile `f(types...)` (or each of several functions, `[(f, types), ...]`) to a shared library, and give the path of it. Each function is a symbol of the library that C can call, under its name, and `path` and `name` are as for [`compile_executable`](@ref).
`types` is a tuple of types (or the type of a tuple), as `(Float64, Int)`.

The keywords are those of [`compile_executable`](@ref), except that a library is made for the host's own system and architecture, for another system (a Linux or Windows library from any host, with its sysroot; a macOS one needs an SDK or a toolchain without one), or for WebAssembly (see [A library for a page](@ref)), and that it has no `output`. The one that differs in what it does is `gc`: a library can be called any number of times, so only what is allocated to stop with an error is
not counted when `gc = :auto` decides whether it needs the collector, so a library that allocates anywhere else has one (see [Memory and the garbage collector](@ref)).
"""
function compile_shlib(args...; kwargs...)
    options, rest = parse_options(kwargs)
    # (a library for a page is one function that calls the others: see library.jl)
    resolve_target(target_of(options)) isa Target{WebAssembly} && return compile_wasm_library(options, args...; rest...)
    # (several functions are made as one: see library.jl)
    !isempty(args) && !(args[1] isa Function) && length(args[1]) > 1 && return compile_library_of(options, args...; rest...)
    return compile_library_as_given(options, args...; rest...)
end

# (the typed code is what inference makes: nothing is made of it that a hook or the stripping of debug information is for)
"""
    static_code_typed(f, types; kwargs...)

The typed code of `f(types...)` as the compiler of this package infers it, in the form of `Base.code_typed`: a vector of pairs of the `CodeInfo` and the type that the call returns. Nothing is made of it (the runtime is not linked, and nothing is checked), so this is the quick way to see
whether a function infers to a concrete type, and what: with the methods of StaticRuntime, and the types that the program is known to have (see [Dynamic dispatch on abstract types and on `Any`](@ref)), which are not what `Base.code_typed` gives. For why a program does not infer, see [Finding out why a compilation is slow, or does not finish](@ref).

The keywords are those of [`compile_executable`](@ref) that are about what is inferred (`method_table`, `target`).
"""
function static_code_typed(args...; kwargs...)
    return run_front_end(:static_code_typed, args...; kwargs...) do (@nospecialize entry_args), job, kw
        StaticCompiler.static_code_typed(entry_args...; job.method_table, job.params, target = static_target(job.target), kw...)
    end
end

# (the module is given the hooks that an object or a program for the target is: `llvm_postprocess`, as the others, and `llvm_finalize` of the target, or the caller's, which StaticCompiler applies
# only where it makes an object or the IR of a file. Not the `main` of the program and the builtins of its toolchain, which are added to a file: the module is that of the function)
"""
    static_llvm_module(f, types; kwargs...)

The `LLVM.Module` of `f(types...)`, as it is when a program is made of it: `llvm_postprocess` has been applied to it (by default the runtime of this package is linked to it, and the objects that it refers to are in it), and then `llvm_finalize`, which is the caller's, or that of the target
(what a program for Windows needs of its module, for one). Use it to look at what is compiled: [`static_code_llvm`](@ref) writes it, and [`static_code_native`](@ref) writes the assembly.

The module belongs to the active LLVM context, so call this in a `GPUCompiler.JuliaContext() do ctx ... end` block, and `LLVM.dispose` the module before the block ends.

What is added to a file is not in it: the `main` of the program and the builtins of the toolchain. The module is that of the code of a program (an executable is), and not of a library (see [`compile_shlib`](@ref)), and for the host's own system and architecture:
a program for another is made in a file (`output = :llvmir` of [`compile_executable`](@ref)). The keywords are those of [`compile_executable`](@ref), with `llvm_postprocess` and `llvm_finalize`.

A `llvm_postprocess` that is given replaces the default one, and what the default does is not done: the runtime is not linked, and `ffp_contract`, `reassoc` and the optimizer of LLVM after the link (`optimize`) are not applied, as they are made by it.
"""
function static_llvm_module(args...; kwargs...)
    return run_front_end(:static_llvm_module, args...; kind = EntryKind(; bounded = true), kwargs...) do (@nospecialize entry_args), job, kw
        target = job.target
        finalize = get(kw, :llvm_finalize, get(target_hooks(target; prepare = false), :llvm_finalize, nothing))
        mod = StaticCompiler.static_llvm_module(entry_args...; job.method_table, job.params, target = static_target(target), job.llvm_postprocess, job.strip, Base.structdiff(kw, NamedTuple{(:llvm_finalize,)})...)
        isnothing(finalize) || finalize(mod)
        return mod
    end
end

# `emit(mod, tt)` of the module of `f(types...)` as `static_llvm_module` makes it, with the tuple type of the types; the module is disposed of when it is done
function with_static_module(emit, f, types; kwargs...)
    tt = Base.to_tuple_type(types)
    return StaticCompiler.GPUCompiler.JuliaContext() do ctx
        mod = static_llvm_module(f, tt; kwargs...)
        try
            return emit(mod, tt)
        finally
            LLVM.dispose(mod)
        end
    end
end

"""
    static_code_llvm(f, types; io = stdout, kwargs...)

Write the LLVM IR of `f(types...)` to `io`, as it is when a program is made of it: with the runtime of this package linked to it, and the objects that it refers to in it (after `llvm_postprocess` and `llvm_finalize`, see [`static_llvm_module`](@ref)).
It is what to look at for what the compiler made of a function: whether a loop was vectorized, whether something allocates (see also [`allocation_sites`](@ref)), what is left of a call.
The `main` that an executable adds is not in it, and a program that has the entry point `f(args::Vector{String})` is that function, and not the one that makes `args` from the command line (see [`compile_executable`](@ref)).
The keywords are those of [`compile_executable`](@ref), as for [`static_llvm_module`](@ref), which this is made of, and which has the module itself.
"""
function static_code_llvm(f, types; io::IO = stdout, kwargs...)
    with_static_module((mod, tt) -> print(io, string(mod)), f, types; kwargs...)
    return nothing
end

"""
    static_code_native(f, types; io = stdout, kwargs...)

Write the assembly of `f(types...)` to `io`: what the code generator of the target makes of the module that [`static_llvm_module`](@ref) gives (see [`static_code_llvm`](@ref) for that module), which is what the object file of a program has of it.
It is for the host's own system and architecture, as `static_llvm_module` is. The executable is also linked, which is not in it: the linker leaves out what the program does not look at (see `small` in [`compile_executable`](@ref), and [Binary size](@ref)).
The keywords are those of [`compile_executable`](@ref), as for [`static_llvm_module`](@ref).
"""
function static_code_native(f, types; io::IO = stdout, method_table = method_table, params = nothing, kwargs...)
    options, rest = parse_options(kwargs)
    target = target_of(options)
    with_static_module(f, types; options, method_table, params, rest...) do mod, tt
        # (the assembly is made as the object of a program is: by the code generator of the target, which the job has)
        job = StaticCompiler.static_job(f, tt; target = static_target(resolve_target(target)), method_table, params = params === nothing ? OverridesParams() : params)
        asm, _ = StaticCompiler.GPUCompiler.emit_asm(job, mod, LLVM.CodeGenFileType.Assembly)
        print(io, asm isa AbstractString ? asm : String(asm))
    end
    return nothing
end

export CompilationOptions, compile_script, compile_script_string, cross_target, cosmopolitan_target, cosmopolitan_targets
export WasmLibrary, NativeLibrary, compare_library
export compile_executable, compile_shlib, static_code_llvm, static_code_typed, static_code_native,
       static_llvm_module, @override, @device_override, @consistent_override
export UnsupportedCodeError, LibraryCallError, InferenceError, add_dispatch_candidates!, record_types!, clear_dispatch_candidates!, clear_assumptions!, add_deserialize_types!, @assume, @assume_field, @assume_field_embedded
export StaticIO, StaticFile, STDIN, STDOUT, STDERR
export static_result, static_status, static_status_batch, undefined_symbols, allocation_sites, @static_test
export gc_live_bytes, gc_collections, gc_heap_bytes

include("script.jl")
include("library.jl")                     # what `compile_shlib` is made of (native and WebAssembly), and `@jsimport`
include("replay.jl")                      # `compare_library`: random calls of a library for WebAssembly, in Julia and in Node
export @jsimport

# Precompilation: what every compilation runs is compiled with the package (`PrecompileTools`)
include("precompile.jl")

end # module StaticRuntime
