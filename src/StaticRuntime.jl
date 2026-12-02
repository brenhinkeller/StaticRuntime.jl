module StaticRuntime

using Reexport: @reexport
using StaticCompiler: StaticCompiler
using GPUCompiler: GPUCompiler
using LLVM: LLVM
using InteractiveUtils: subtypes
# (the libraries of MinGW-w64 that a program for Windows is linked with, which StaticCompiler's extension for them fetches for any host, when both of these are loaded: it is what
# `cross_target("x86_64-w64-mingw32")` uses, and a Windows host's own programs)
using Mingw_jll: Mingw_jll
using Pkg: Pkg
# StaticCompiler's own entry points (and `@device_override`) are replaced by ones of ours that use our method table
@reexport using StaticCompiler: StaticTarget
@reexport using StaticTools

# What is registered (the types that calls are made over, what is stated of types): one value, that a compilation takes
# a copy of
include("registry.jl")

# The runtime that is linked into programs (a module of its own), our method table, and our LLVM passes
include("runtime/runtime.jl")
using .Runtime: link_runtime!, UnsupportedCodeError, LibraryCallError, target_system, target_arch, target_macos, target_windows, target_wasm, target_ucrt, target_choice, target_value, with_target, TARGET_SYSTEM, TARGET_ARCH, TARGET_CROSS, TARGET_UCRT
include("method_table.jl")   # our method table, `@device_override`, and the parameters of our compilations
include("extensions.jl")     # functions that package extensions add methods to (Makie)
include("llvm/tags.jl")      # the type tags of the objects that a program allocates
include("llvm/pipeline.jl")  # the LLVM pipeline of our compilations: vectorizers, tags

# The overrides of Base that make what it does compile, by what they are for
include("overrides/strings.jl")    # building strings, CRC32c, `LazyString`, properties of characters
include("overrides/graphemes.jl")   # grapheme breaks (`graphemes`, `titlecase`), tabulated from utf8proc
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

# Inference: what the compiler does with what Julia's inference leaves to the runtime. The state of a compilation, and
# the interpreter, come first: the others extend them.
include("inference/compilation.jl")     # the state of a compilation and the key of what it infers
include("inference/interpreter.jl")     # our interpreter: its method table, limits, and the small hooks
include("inference/findings.jl")        # what is found while a method is inferred, kept with its result
include("inference/redirect.jl")        # calls replaced by other calls while they are inferred
include("inference/dispatch.jl")        # calls on abstract types, split over the types that values can have
include("inference/tuples.jl")          # tuples of a few kinds, splats, fields by an index that is not known
include("inference/closures.jl")        # calls of functions that are not known: candidates, callbacks, listeners
include("inference/noted.jl")           # types that the program notes, for the code that reads a value of any of them (`deserialize`)
include("inference/boxes.jl")           # the types of what the boxes of closures hold
include("inference/slots.jl")           # the types of what slots of abstract types (`Vector{Any}`, `x::Any`) hold
include("inference/types_as_values.jl") # slots that hold types (`Vector{Type}`), and keywords that are types
include("inference/objects.jl")         # the objects that the program has as constants, known one by one
include("inference/object_calls.jl")    # code of its own for each such object (`object_call`, `keyed_method`)
include("inference/assume.jl")          # types that are stated: `@assume f(::A)::R`, `@assume_field S.x::T`
include("inference/cfunctions.jl")      # `@cfunction`: C functions that call functions of the program
include("inference/optimize.jl")        # the hooks of the optimizer, and the rewrites of the optimized code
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
    Runtime.forget_process_state!()
    CURRENT_COMPILATION[] = nothing
    LAST_COMPILATION[] = nothing
    return nothing
end

# The entry points: StaticCompiler's (`compile_executable`, `compile_shlib`, `static_code_*`), with our method table,
# our runtime linked into the code they make (`link_runtime!`), and the passes of a compilation (inference/passes.jl)
# around them; and the `main` of an executable, which gives a program its command line.

# `gc` is `:auto`, where the collector is available (it needs to know where the stack of the program starts): the
# program has the collector if it needs it (see `allocation_is_finite`), and not otherwise. The environment variable
# `STATIC_RUNTIME_GC` (`auto`, `false`, `true`, or a number of allocations: see `gc`) is for running all the tests (or
# any program that is compiled) with another, for finding bugs in the collector
function default_gc()
    setting = get(ENV, "STATIC_RUNTIME_GC", "")
    if !isempty(setting)
        setting == "auto" && return :auto
        n = tryparse(Int, setting)
        return n === nothing ? parse(Bool, setting) : n
    end
    return Sys.isapple() || Sys.islinux() || Sys.iswindows() ? :auto : false
end

# Whether the program is optimized once more after it is linked (`optimize = true`: the pipeline `O2` of the optimizer,
# on the whole program, see `inline_internal_functions!`). Not by default. The environment variable
# `STATIC_RUNTIME_OPTIMIZE` (`true` or `false`) sets the default, for running all of the tests with it.
default_optimize() = get(ENV, "STATIC_RUNTIME_OPTIMIZE", "false") in ("true", "1", "yes")

# what `gc` can be: `true` (the collector is always in the program), `false` (never), `:auto` (it is if the program
# needs it), or a number of allocations (the collector is always in, and runs that often)
check_gc(gc) = (gc isa Bool || gc === :auto || gc isa Integer) ||
    throw(ArgumentError("`gc` is `true`, `false`, `:auto`, or a number of allocations, not `$(repr(gc))`"))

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
    triple = StaticCompiler.target_triple(default_target())
    return StaticCompiler.StaticTarget(triple, "generic", "")
end

function default_target()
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
function early_entry_check(c, args, rooted; method_table, params, target)
    started = time()
    try
        check_entry(args[1], args[2]; method_table, params, target)
        trace_on() && trace("check of the entry point: ", round(time() - started; digits = 1), " s")
        return
    catch e
        # (in any pass that the slots are still analyzed in: what one pass finds of them can make what is read from
        # others be known in the next, `model.moi_backend` of JuMP, a `CachingOptimizer` that is made of what is read
        # from the one that was there)
        (e isa InferenceError && c.slots.mode === :on && c.slots.passes < SLOT_PASS_LIMIT) || rethrow()
    end
    trace_on() && trace("check of the entry point (not settled): ", round(time() - started; digits = 1), " s")
    job = StaticCompiler.static_job(rooted[1], rooted[2]; method_table, params, target)
    Base.invokelatest(precompile, job)
    started = time()
    check_entry(args[1], args[2]; method_table, params, target)
    trace_on() && trace("check of the entry point, again: ", round(time() - started; digits = 1), " s")
    return
end

include("cross.jl")                       # programs for another architecture or system: `target = "x86_64-apple-macosx11.0.0"`

# What a compilation is made inside of: the target, and whether the libraries are replaced (`libraries = :replace`)
with_libraries(f, replace_libs::Bool, target) = Base.ScopedValues.with(REPLACE_LIBRARIES => replace_libs) do
    with_target_of(f, target)
end
# the `Regex`es that are constants of the program: each is given a program (see `overrides/regex_replace.jl`)
register_regex_constants!(mod) = (for re in Runtime.regex_constants(mod); register_regex!(re.pattern, re.compile_options); end; nothing)

for f in (:compile_executable, :compile_shlib, :static_code_typed, :static_llvm_module)
    @eval begin
        function $f(args...; method_table = method_table, params = nothing, strict::Bool = true, stub_errors::Bool = true, allow = (), gc = default_gc(), target = default_target(),
                    libraries::Union{Symbol,Nothing} = nothing, small::Bool = false, optimize::Bool = default_optimize(), strip::Bool = true, llvm_postprocess = nothing, inspect_llvm = nothing, kwargs...)
            libraries === nothing || libraries in (:system, :bundle, :replace, :error) || throw(ArgumentError("`libraries` is `:system`, `:bundle`, `:replace` or `:error`, not `$(repr(libraries))`"))
            target = resolve_target(target)
            $(f === :compile_executable ? :(output = get(kwargs, :output, :executable)) : :(output = :executable))
            output in (:executable, :object, :llvmir) || throw(ArgumentError("`output` is `:executable`, `:object` or `:llvmir`, not `$(repr(output))`"))
            # (another system or architecture than the host's: the code is made for the host and the last steps are the target's, see cross.jl. Only a program is made for it, and not what looks at the code or a library)
            is_foreign(target) && $(QuoteNode(f)) !== :compile_executable && throw(ArgumentError("`target` is not the host's: only `compile_executable` can make a program for it (not `$($(QuoteNode(f)))`)"))
            # (`output = :object` or `:llvmir` is made by the same steps as for another target, with the host's: the code of the generic CPU)
            output === :executable || is_cross(target) || (target = cross_target(StaticCompiler.target_triple(target)))
            # (the code for a target that is made by retargeting does not use what only the host's CPU has)
            made_for = target
            is_cross(target) && (target = generic_host_target())
            # (`libraries` is `:system` where the program can load the libraries that are on this machine, and `:replace` where it cannot: WebAssembly, another system or architecture than the host's)
            libraries === nothing && (libraries = can_load_libraries(made_for) ? :system : :replace)
            replace_libs = libraries === :replace
            # (the libraries that are not replaced are bundled, where there are some for the program to load)
            replace_libs && (libraries = can_load_libraries(made_for) ? :bundle : :system)
            check_gc(gc)
            register_custom_deepcopy!() # (this can change the registry, which the compilation takes a copy of when it starts)
            explicit_params = params
            # (The code keeps its debug information until it has been accepted, which is what says where in the Julia
            # code the calls of the runtime that it refuses are: `link_runtime!` removes it then, as `strip` says. The
            # code was made without it, and made again with it when it was refused: that was twice the time of what is
            # refused. With a postprocess of the caller's, the code is given to it as `strip` says.)
            ours = llvm_postprocess === nothing
            # (`inspect_llvm`, for the tests: a function that is given the module as it is before the runtime is linked
            # to it, and does not change it; see `input_dependent_cases` in testing.jl)
            postprocess = ours ? (mod -> (comp = compilation(); report_registered_dispatch(comp); inspect_llvm === nothing || inspect_llvm(mod); replace_libs && register_regex_constants!(mod); started = time(); linked = link_runtime!(mod; strict, stub_errors, allow, gc, libraries, optimize, strip, bounded = $(f in (:compile_executable, :static_llvm_module)), cfunctions = comp.closures.cfunction_roots, libraries_used = comp.libraries, known_objects = vcat(comp.objects.keyed_objects, collect(Any, keys(comp.slots.scan_cache)))); trace_on() && trace("linking the runtime (and embedding the constants): ", round(time() - started; digits = 1), " s"); linked)) : llvm_postprocess
            result, c = with_libraries(replace_libs, made_for) do
            compile_passes(; strict) do c
                job_params = explicit_params === nothing ? OverridesParams(c) : explicit_params
                entry_args = rooted_arguments(c, args)
                $(f in (:compile_executable, :compile_shlib) ?
                    :(length(args) >= 2 && args[1] isa Function && args[2] isa Tuple && early_entry_check(c, args, entry_args; method_table, params = job_params, target)) : :nothing)
                $(f === :compile_executable ?
                    :(Base.invokelatest(output === :executable ? make_executable : make_object, entry_args...; method_table, params = job_params, target = made_for, llvm_postprocess = postprocess, strip = !ours && strip,
                                        small, NamedTuple(kwargs)...)) :
                  f === :compile_shlib ?
                    :(Base.invokelatest(StaticCompiler.compile_shlib, entry_args...; method_table, params = job_params, target = made_for, llvm_postprocess = postprocess, strip = !ours && strip,
                                        merge(library_hooks(made_for), (; cflags = link_flags(made_for, small; shared = true)), NamedTuple(kwargs))...)) :
                  f === :static_code_typed ?
                    # (the typed code is what inference makes: nothing is made of it that a hook or the stripping of debug information is for)
                    :(Base.invokelatest(StaticCompiler.$f, entry_args...; method_table, params = job_params, target = made_for, NamedTuple(kwargs)...)) :
                    :(Base.invokelatest(StaticCompiler.$f, entry_args...; method_table, params = job_params, target = made_for, llvm_postprocess = postprocess, strip = !ours && strip, NamedTuple(kwargs)...)))
            end
            end
            $(f in (:compile_executable, :compile_shlib) ? :(libraries === :bundle && result isa AbstractString && Runtime.bundle_libraries(result, c.libraries[])) : :nothing)
            return result
        end
        @doc """
            $($f)(args...; method_table = StaticRuntime.method_table, strict = true, allow = (), kwargs...)

        `StaticCompiler.$($f)`, using the method table of StaticRuntime by default, and with its
        runtime (allocation, exceptions, ...) added to the code that is generated.

        By default (`strict = true`) the code is rejected with an [`UnsupportedCodeError`](@ref) if
        it contains something that can't work in a standalone binary: calls that need the Julia runtime
        (most often, dynamic dispatch), or references to Julia objects by their address. `strict = false`
        compiles it anyway, with calls that need the runtime aborting the program if they are reached.
        `allow` is a collection of names of runtime functions (as in the error message) to accept even
        in strict mode. A call on a value of `Any` (or of an abstract type that can't be listed) is made over the registered types (see
        [`add_dispatch_candidates!`](@ref)), and compiling says so in a debug message (`JULIA_DEBUG=StaticRuntime`).

        `libraries` is where a program looks for the libraries that it calls functions of (BigInt, Regex, a JLL, a library of yours): `:system` (the default)
        at the path that they have when compiling, or `:bundle`, in the folder `lib` next to the program, where they are copied (those that they need as
        well), and, if they are not there, at that path. The default is `:system`, but `:replace` for the targets that cannot load a library (WebAssembly, another system or architecture than the host's: a call of
        a function of a library that has no replacement in Julia is then an error when it is reached, which says so). `:error` allows no library: compiling a program that calls a function of one fails with a [`LibraryCallError`](@ref) that says which functions of which libraries, where in the Julia code they are called from, and what to do instead. `:replace` replaces the libraries that have a replacement in Julia by it, and bundles the others. So far that is
        PCRE2 (`Regex`): the matcher is in Julia, over automata that are made when the program is compiled with [Automa.jl](https://github.com/BioJulia/Automa.jl) (`using Automa` first), so only
        the patterns that are in the program then (literals, `r"..."`) can be used, and what they accept is in the section on Regex of the manual.

        `gc` says whether the program has a garbage collector. By default (`gc = :auto`, where the collector is available) it has one if it needs it: a program that allocates only a finite amount of memory in all
        (nothing that is allocated is in a loop, or in a function that is called from one or that calls itself, or that a library calls; what makes the arguments of the command line, and what is allocated only to
        stop with an error, are not counted) never frees anything, and has the allocator that does not collect (see [Binary size](@ref)). A library, `compile_shlib`, can be called any number of
        times, so there only what is allocated to stop with an error is not counted. `gc = true` always has the collector: memory that is not used any more is freed (see the section on memory in the manual).
        `gc = false` never has it, and never frees memory. A number (`gc = 100`) is `true` that also collects every that many allocations and overwrites what it frees, which is for finding bugs
        in the collector.

        `optimize = true` optimizes the program once more after it is linked (the pipeline `O2` of LLVM on the whole program): recursion and allocation can be faster. The program can add up a reduction in `@simd`
        (or the elements of a `Float16` sum) in another order than Julia does, and so give another result in the last digits. It is `false` by default.

        `small = true` makes a smaller file, where that can be done without a difference in what the program does: the linker leaves out what the program does not look at (the names of its functions, a
        segment of constants on macOS).
        """ $f
    end
end

"""
    static_code_llvm(f, types; io = stdout, kwargs...)

Write the LLVM IR of the compiled `f(types...)`, as it is when the program is made (with the runtime of this package,
and the objects that it refers to in it), to `io`. The options are those of [`static_llvm_module`](@ref).
"""
function static_code_llvm(f, types; io::IO = stdout, kwargs...)
    tt = Base.to_tuple_type(types)
    StaticCompiler.GPUCompiler.JuliaContext() do ctx
        mod = static_llvm_module(f, tt; kwargs...)
        try
            print(io, string(mod))
        finally
            LLVM.dispose(mod)
        end
    end
    return nothing
end

"""
    static_code_native(f, types; io = stdout, kwargs...)

Write the assembly of the compiled `f(types...)` to `io`. The options are those of [`static_llvm_module`](@ref).
"""
function static_code_native(f, types; io::IO = stdout, target = default_target(), method_table = method_table, params = nothing, kwargs...)
    tt = Base.to_tuple_type(types)
    StaticCompiler.GPUCompiler.JuliaContext() do ctx
        mod = static_llvm_module(f, tt; target, method_table, params, kwargs...)
        try
            job = StaticCompiler.static_job(f, tt; target, method_table, params = params === nothing ? OverridesParams() : params)
            asm, _ = StaticCompiler.GPUCompiler.emit_asm(job, mod, LLVM.CodeGenFileType.Assembly)
            print(io, asm isa AbstractString ? asm : String(asm))
        finally
            LLVM.dispose(mod)
        end
    end
    return nothing
end

## Entry points that take the arguments of the command line

"The arguments of the command line, without the name of the program, as in `Base.ARGS`. (Not inlined: the allocations in its loop are as many as the arguments, which `allocation_is_finite` has to know.)"
@noinline function command_line_arguments(argc::Int, argv::Ptr{Ptr{UInt8}})
    args = Vector{String}(undef, max(argc - 1, 0))
    for i in 2:argc
        args[i-1] = unsafe_string(unsafe_load(argv, i))
    end
    return args
end

# The exit status of the program is the integer that `f` returns, and 0 if it returns something else (`nothing`, for
# one): the entry point that StaticCompiler makes of `f` itself has whatever is in the register of the result, when `f`
# does not return an integer.
exit_status(status) = status isa Integer ? Int(status) : 0

# what the entry point of `f(args::Vector{String})` does:
function run_entry(f, argc::Int, argv::Ptr{Ptr{UInt8}})
    args = command_line_arguments(argc, argv)
    return exit_status(f(args))
end

# what the entry point of `f()` does
function run_entry_without_arguments(f, argc::Int, argv::Ptr{Ptr{UInt8}})
    return exit_status(f())
end

# A function `main(argc::Int, argv::Ptr{Ptr{UInt8}})` that runs `f(args)` (or `f()`, with `arguments = false`), named
# `name`. The entry point of the executable has the name of the function, so it is made in a module of its own.
function entry_point(f, name::AbstractString; arguments::Bool = true)
    entry = Module(:StaticEntryPoint)
    runner = arguments ? run_entry : run_entry_without_arguments
    Core.eval(entry, :(function $(Symbol(name))(argc::Int, argv::Ptr{Ptr{UInt8}})
        return $runner($f, argc, argv)
    end))
    return Base.invokelatest(getproperty, entry, Symbol(name))
end

"""
    compile_executable(f, (Vector{String},), [path], [name]; kwargs...)
    compile_executable(f, (), [path], [name]; kwargs...)
    compile_executable(f; kwargs...)

Compile an executable that runs `f(args)`, where `args` are the arguments of the command line, 
as `ARGS` is in a Julia script, or `f()`, for a program that takes no arguments. 
If `f` returns an integer, it is the exit status of the program, 
and it is 0 if `f` returns anything else (`nothing`, for example). 
This is the convention of Julia's `main(args)`:

```julia
function main(args::Vector{String})
    println("Hello, ", isempty(args) ? "world" : args[1], "!")
end
compile_executable(main, (Vector{String},))
```

The third form of the entry point is C's: `compile_executable(f, (Int, Ptr{Ptr{UInt8}}))` 
compiles `f(argc, argv)` to the `main` of a C program,
with the arguments as C has them. The exit status is then what `f` returns, 
which has to be an integer (`Int` or `Int32`): for anything else it is not defined.
"""
function compile_executable(f::Function, types::Tuple{DataType}, args...; kwargs...)
    # (the type of a tuple of types is a tuple of `DataType`s: it is the value that tells)
    types == (Vector{String},) || return invoke(compile_executable, Tuple{Vararg{Any}}, f, types, args...; kwargs...)
    return compile_executable_with_arguments(f, args...; kwargs...)
end

compile_executable(f::Function, types::Tuple{}, args...; kwargs...) = compile_executable_with_arguments(f, args...; arguments = false, kwargs...)

compile_executable(f::Function; kwargs...) = compile_executable(f, (); kwargs...)

function compile_executable_with_arguments(f::Function, path::String = pwd(), name::AbstractString = string(nameof(f)); arguments::Bool = true, kwargs...)
    entry = entry_point(f, name; arguments)
    # (the entry point was just defined, so look at the latest world)
    return Base.invokelatest(compile_executable, entry, (Int, Ptr{Ptr{UInt8}}), path, String(name); kwargs...)
end

export compile_script, compile_script_string, cross_target
export compile_executable, compile_shlib, static_code_llvm, static_code_typed, static_code_native,
       static_llvm_module, @device_override
export UnsupportedCodeError, LibraryCallError, InferenceError, add_dispatch_candidates!, add_deserialize_types!, @assume, @assume_field, @assume_field_embedded
export StaticIO, StaticFile, STDIN, STDOUT, STDERR
export static_result, static_status, static_status_batch, undefined_symbols, allocation_sites, @static_test
export gc_live_bytes, gc_collections, gc_heap_bytes

include("script.jl")

# Precompilation: what every compilation runs is compiled with the package (`PrecompileTools`)
include("precompile.jl")

end # module StaticRuntime
