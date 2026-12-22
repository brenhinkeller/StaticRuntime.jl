# The method table of this package, and the parameters of our compilations.
#
# StaticCompiler compiles with an overlay method table (`StaticCompiler.method_table`), whose overrides include
# replacements of Base's error helpers with functions that print and exit (from its `overrides.jl`): they prevent errors
# from being caught. A compilation uses exactly one overlay table (overlays do not stack), with Base as the fallback, so
# this package has a table of its own, holding only its overrides (`@override`), and compiles with it by default:
# Julia's own error helpers, which throw, are used. Pass `method_table = StaticCompiler.method_table` for
# StaticCompiler's.

# The parameters of the compilations of this package. GPUCompiler's functions that we specialize (`inference_params`,
# `optimize!`, ...) are for this type, which is ours, and so they don't change what StaticCompiler's own compilations
# do.
#
# GPUCompiler keeps what it infers apart for each value of the parameters (they are part of the token that owns the code
# instances, which is the same token if they are the same values), and what it asks of a job for inference
# (`inference_params`, ...) has to be made of them. So they are all that inference can depend on, and what they hold is
# all that it does depend on: `key`, a number made of the state of the compilation in the pass that is made (see
# `inference_key`: the settings, what is registered, and what the passes found), and the limit that is asked for by the
# job (`split_limit`). Two compilations at the same state have the same parameters, and what is inferred for one is used
# for the other.
struct OverridesParams <: GPUCompiler.AbstractCompilerParams
    key::Int
    split_limit::Int
    id::Int          # the cache of the compilation (`Compilation.id`): its own, so that what another compilation inferred is not found
end

OverridesParams(c) = OverridesParams(cache_key(c), c.settings.split_limit, c.id) # (the compilation `c`: see compilation.jl and passes.jl)

OverridesParams() = OverridesParams(Compilation())                 # (of a compilation that has just begun)

Base.Experimental.@MethodTable(method_table)

# An object of the program that is being compiled, one for each `key` (the type of the object if none is given): what the code of the program keeps something in, and what the compiler may put something in before the program is made. It belongs to the
# compilation (`Compilation.program_objects`), and is a constant of the code that asks for it (see `inference/dispatch.jl`); no other program has it. It is only there in a program.
@noinline per_program(::Type{T}, ::Type{key}) where {T, key} = Base.inferencebarrier(error("per_program is only for the code of a program"))::T
# (the one object of a type that needs no other key)
per_program(::Type{T}) where {T} = per_program(T, T)
# (what an object is when the program starts: `T()`, unless there is a method that makes it of what the compilation `c` has)
new_program_object(::Type{T}, c) where {T} = T()

@doc """
    StaticRuntime.method_table

The overlay method table of this package, which `@override` adds methods to, and which the functions
that compile (`compile_executable` and the others) use by default.
""" method_table

"""
    @override old_bad_method(args...) = new_good_method(args...)

Override a non-static-compilable method (e.g. `old_bad_method(::Type1, ::Type2)`)
with a more compileable replacement, in the StaticRuntime method table.

It is important to note that overrides replace any existing method that they match, 
even if the existing method was more specific.
For example an `@overide foo(x::Number)` will be preferred during compilation 
not only to any existing `foo(x::Number)`, but even to an existing more specific method such as `foo(x::Float64)`.

Implemented via `Base.Experimental.@overlay`, onto the `StaticCompiler.method_table`.
See `Base.Experimental.@overlay` for more information.
"""
macro override(ex)
    return esc(:($Base.Experimental.@overlay($(GlobalRef(@__MODULE__, :method_table)), $ex)))
end

"""
    @device_override old_bad_method(args...) = new_good_method(args...)

Deprecated in favor of [`@override`](@ref) and [`@consistent_override`](@ref), 
but kept as an alias forwarding to [`@override`](@ref) so that most all code that uses it keeps working.
"""
macro device_override(ex)
    @warn "`@device_override` is deprecated: use `@override`" _file = String(__source__.file) _line = __source__.line maxlog = 1
    return esc(Expr(:macrocall, GlobalRef(@__MODULE__, Symbol("@override")), __source__, ex))
end

"""
    @consistent_override old_bad_method(args...) = new_good_method(args...)

Like [`@override`](@ref), but with the additional promise that your replacement is `:consistent` with the original method,
including that its return values must be egal, and that the manner of termination is the same 
(i.e., if one throws an error, the other must too; only the type of error may differ).
    
Use only where needed; for example, for constant-folding.
"""
macro consistent_override(ex)
    return esc(:($Base.Experimental.@consistent_overlay($(GlobalRef(@__MODULE__, :method_table)), $ex)))
end
