# Random calls of a compiled library, made in Julia and in the library, and compared.
#
# A library is compiled from Julia code that can be run as it is, so the answer that it should give is there to ask: the function of the
# signature, called in this process. `compare_library` makes arguments at random, calls the function here, and calls the function of the
# compiled library with the same arguments, and says where the two differ (the value that it gives, and what it wrote in the arrays
# that it was given). What the arguments are is not said by a type alone (which integer is the length of which pointer), so the defaults are
# small numbers and buffers that are longer than them, and a function that needs more says it with `inputs`.
#
# The cases are handed to the program that runs the library as text, one call on each line (`name kind:value kind:value ...`), and what it gives
# comes back as text, one line for each call (the value, and each array, separated by tabs): so that neither side needs a package that reads JSON.
# A library for WebAssembly is run by Node (`REPLAY_SCRIPT`), and a library for this machine by a Julia of its own (`replay_child`), so that a library
# that crashes does not take the session with it. What differs between the two is `replay_runner` (the command) and `replay_output` (how it is run).

import Libdl

# how many elements the arrays that are made have; the integers that are made are from 0 to this (a length that is given with an array fits in it)
const REPLAY_LENGTH = 32

# The numbers are from a generator of our own (splitmix64), as `Random` is not a dependency of the package, and the same for a seed in every version of Julia
mutable struct ReplayStream
    state::UInt64
end
function next_bits!(r::ReplayStream)
    r.state += 0x9e3779b97f4a7c15
    z = r.state
    z = (z ⊻ (z >> 30)) * 0xbf58476d1ce4e5b9
    z = (z ⊻ (z >> 27)) * 0x94d049bb133111eb
    return z ⊻ (z >> 31)
end
next_unit!(r::ReplayStream) = (next_bits!(r) >> 11) * 2.0^-53          # in [0, 1)
next_normal!(r::ReplayStream) = sqrt(-2 * log(1 - next_unit!(r))) * cos(2π * next_unit!(r))
next_below!(r::ReplayStream, n::Integer) = Int(next_bits!(r) % UInt64(n + 1)) # 0:n

replay_random(r, ::Type{Bool}) = isodd(next_bits!(r))
replay_random(r, ::Type{T}) where {T <: Integer} = T(next_below!(r, min(REPLAY_LENGTH, Int(typemax(T)))))
replay_random(r, ::Type{T}) where {T <: AbstractFloat} = T(10 * next_normal!(r))
replay_random(r, ::Type{Ptr{E}}) where {E <: Union{Bool, Integer, AbstractFloat}} = E[replay_random(r, E) for _ in 1:REPLAY_LENGTH]
replay_random(r, T::Type) = throw(ArgumentError("`compare_library` does not know what arguments of the type `$T` are: give the arguments of the function with `inputs`"))

# the arguments of one call: a value for each type (an array for a pointer)
replay_arguments(stream, types) = Any[replay_random(stream, T) for T in types]

# What is handed to Node (the text of an argument), and what comes back
replay_token(x::Bool) = "b:$x"
replay_token(x::Integer) = "i:$x"
replay_token(x::AbstractFloat) = "f:$(isfinite(x) ? repr(Float64(x)) : isnan(x) ? "NaN" : x > 0 ? "Infinity" : "-Infinity")"
replay_token(x::Vector{E}) where {E} = string("p:", nameof(E), ":", join((replay_token(e)[3:end] for e in x), ","))

replay_value(::Type{Bool}, text::AbstractString) = text == "true"
replay_value(::Type{T}, text::AbstractString) where {T <: Integer} = parse(T, text)
replay_value(::Type{T}, text::AbstractString) where {T <: AbstractFloat} = text == "Infinity" ? T(Inf) : text == "-Infinity" ? -T(Inf) : parse(T, text)
replay_value(::Type{Nothing}, ::AbstractString) = nothing

# whether two values are the same, or agree to `rtol` (relative to the larger, and absolute for those near zero)
replay_same(a, b, rtol) = a == b
replay_same(a::AbstractFloat, b::AbstractFloat, rtol) = (isnan(a) && isnan(b)) || a == b || isapprox(a, b; rtol, atol = rtol)
replay_same(a::AbstractVector, b::AbstractVector, rtol) = length(a) == length(b) && all(replay_same(x, y, rtol) for (x, y) in zip(a, b))

# the names that the functions of a library have (in JavaScript, for one for WebAssembly: from the host that was written), in the order that they were given in
library_function_names(library::NativeLibrary) = library.names
function library_function_names(library::WasmLibrary)
    host = read(joinpath(library.directory, library.name * ".mjs"), String)
    return String[m.captures[1] for m in eachmatch(r"^  \"([^\"]+)\": \{ args:"m, host)]
end

# the program that Node runs: loads the library, makes each call of the file, and prints what it gave
const REPLAY_SCRIPT = raw"""
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const [, , library, cases] = process.argv;
const { load } = await import(pathToFileURL(library));
const lib = await load();
const number = (text) => Number(text);
const arrays = { Float64: Float64Array, Float32: Float32Array, Int8: Int8Array, UInt8: Uint8Array, Int16: Int16Array, UInt16: Uint16Array,
                 Int32: Int32Array, UInt32: Uint32Array, Int64: BigInt64Array, UInt64: BigUint64Array };
const text = (x) => (typeof x === 'bigint' ? x.toString() : String(x));
const lines = [];
for (const line of readFileSync(cases, 'utf8').split('\n')) {
  if (line === '') continue;
  const [name, ...tokens] = line.split(' ');
  const pointers = [];
  try {
    const args = tokens.map((token) => {
      const [kind, ...rest] = token.split(':');
      if (kind === 'b') return rest[0] === 'true';
      if (kind === 'i' || kind === 'f') return number(rest[0]);
      const array = arrays[rest[0]];
      const values = rest[1] === '' ? [] : rest[1].split(',');
      const made = array === BigInt64Array || array === BigUint64Array ? array.from(values, BigInt) : array.from(values, number);
      pointers.push(made);
      return made;
    });
    const result = lib[name](...args);
    lines.push([text(result), ...pointers.map((p) => Array.from(p, text).join(','))].join('\t'));
  } catch (e) {
    lines.push('ERROR\t' + String(e.message).replace(/\s+/g, ' '));
  }
}
console.log(lines.join('\n'));
"""

"""
    compare_library(library::CompiledLibrary; trials = 20, rtol = 1e-9, seed = 1, inputs = Dict(), runner = nothing)

Call each function of a compiled library with random arguments, in Julia and in the library, and return the calls where the two differ, as a vector of
`NamedTuple`s (`function`, `arguments`, `julia`, `library`): an empty vector is a library that does what its Julia code does. A [`WasmLibrary`](@ref) is run by Node, and a
[`NativeLibrary`](@ref) by a Julia process of its own (so that a library that crashes does not take this one with it). What is compared is the value that a function gives
and what it wrote in the arrays that it was given (a pointer is an array of 32 elements, copied for each side). Floating-point numbers agree if they are within `rtol`; a
library compiled with `optimize = true` does not give the same bits, and one without it should with `rtol = 0`.

The arguments are small: integers from 0 to 32 (so that an integer that says how long an array is fits in it), floating-point numbers
from a normal distribution of width 10, and arrays of those. A function that needs others is given a function of the number of the trial
that makes its arguments, in `inputs` (`inputs = Dict(f => trial -> (1 + trial % 5, randn(8)))`, where a `Vector` is what a `Ptr` is). A call that throws in Julia is left out, as what it gives is not what the library is asked to
do. `runner` is the command that runs the library: Node (24 or later, as for the host that is written with the library) for a library for WebAssembly, and Julia for a native one. It is found if not given.
"""
function compare_library(library::CompiledLibrary; trials::Int = 20, rtol::Real = 1e-9, seed::Integer = 1, inputs = Dict(), runner = nothing)
    runner === nothing && (runner = replay_runner(library))
    names = library_function_names(library)
    length(names) == length(library.signatures) || error("the library names $(length(names)) functions, and it has $(length(library.signatures))")
    stream = ReplayStream(UInt64(seed))
    cases = NamedTuple[]
    for ((f, types), name) in zip(library.signatures, names), trial in 1:trials
        types = Base.to_tuple_type(types)
        given = haskey(inputs, f) ? Any[inputs[f](trial)...] : replay_arguments(stream, types.parameters)
        julia = replay_julia(f, types, given)
        julia === nothing && continue
        push!(cases, (; name, f, types, given, julia))
    end
    isempty(cases) && return NamedTuple[]
    directory = mktempdir()
    file = joinpath(directory, "cases.txt")
    write(file, join((string(c.name, " ", join(map(replay_token, c.given), " ")) for c in cases), "\n"), "\n")
    output = replay_output(library, runner, cases, file, directory)
    lines = split(output, '\n')
    length(lines) >= length(cases) || error("the library gave ", length(lines), " lines for ", length(cases), " calls: ", output)
    different = NamedTuple[]
    for (case, line) in zip(cases, lines)
        fields = split(line, '\t'; keepempty = true)
        got = if first(fields) == "ERROR"
            (; value = "error: " * get(fields, 2, ""), arrays = Vector{Any}[])
        else
            value = replay_value(typeof(case.julia.value), first(fields))
            arrays = [[replay_value(eltype(a), x) for x in split(text, ','; keepempty = false)] for (a, text) in zip(case.julia.arrays, fields[2:end])]
            (; value, arrays)
        end
        same = got.value isa AbstractString && !(case.julia.value isa AbstractString) ? false :
               replay_same(case.julia.value, got.value, rtol) && length(got.arrays) == length(case.julia.arrays) &&
               all(replay_same(a, b, rtol) for (a, b) in zip(case.julia.arrays, got.arrays))
        same || push!(different, (; var"function" = case.name, arguments = case.given, julia = case.julia, library = got))
    end
    return different
end

# Julia's answer: the function called with copies of the arrays, and the value and the arrays after the call (`nothing` if it threw)
function replay_julia(f, types, given)
    copies = Any[x isa Vector ? copy(x) : x for x in given]
    call = Any[x isa Vector ? pointer(x) : convert(T, x) for (x, T) in zip(copies, types.parameters)]
    value = try
        GC.@preserve copies Base.invokelatest(f, call...)
    catch
        return nothing
    end
    return (; value, arrays = Vector[x for x in copies if x isa Vector])
end

## What runs a library, for each kind: the command that is found, and what it is given

# Node runs a library for WebAssembly, through its host
replay_runner(::WasmLibrary) = replay_node()

function replay_output(library::WasmLibrary, runner, cases, file, directory)
    script = joinpath(directory, "replay.mjs")
    write(script, REPLAY_SCRIPT)
    return read(`$runner $script $(joinpath(library.directory, library.name * ".mjs")) $file`, String)
end

# the command that runs Node: `STATIC_RUNTIME_NODE`, or the one that is found
function replay_node()
    haskey(ENV, "STATIC_RUNTIME_NODE") && return Cmd([ENV["STATIC_RUNTIME_NODE"]])
    found = Sys.which("node")
    found === nothing && throw(ArgumentError("`compare_library` needs Node.js: put `node` in the path, or give the command as `runner = `"))
    return Cmd([found])
end

# Julia runs a native library, in another process with this package in it: the command is that of this one, in the same environment
replay_runner(::NativeLibrary) = `$(Base.julia_cmd()) --startup-file=no --color=no --project=$(Base.active_project())`

function replay_output(library::NativeLibrary, runner, cases, file, directory)
    # (what each function is, for the `ccall`: its name, what it returns, and the types of its arguments, on a line)
    returns = Dict(c.name => typeof(c.julia.value) for c in cases)
    signatures = joinpath(directory, "signatures.txt")
    write(signatures, join((string(c.name, "\t", returns[c.name], "\t", join(c.types.parameters, ",")) for c in unique(c -> c.name, cases)), "\n"), "\n")
    code = "using StaticRuntime; StaticRuntime.replay_child(ARGS...)"
    return read(`$runner -e $code $(only(values(files(library)))) $signatures $file`, String)
end

# What the process for a native library does: load it, make each call of the file with `ccall`, and print what it gave, as Node does
function replay_child(path, signatures, cases)
    handle = Libdl.dlopen(path)
    calls = Dict{String, Any}()
    for line in eachline(signatures)
        name, returns, types = split(line, '\t')
        R = Core.eval(Main, Meta.parse(returns))
        R = R === Nothing ? Cvoid : R
        Ts = [Core.eval(Main, Meta.parse(T)) for T in split(types, ',')]
        arguments = [:(arguments[$i]) for i in eachindex(Ts)]
        calls[name] = (Core.eval(Main, :((pointer, arguments) -> ccall(pointer, $R, ($(Ts...),), $(arguments...)))), Libdl.dlsym(handle, Symbol(name)), Ts)
    end
    lines = String[]
    for line in eachline(cases)
        isempty(line) && continue
        name, tokens... = split(line, ' ')
        call, pointer, Ts = calls[name]
        given = Any[replay_parse(token) for token in tokens]
        arguments = Any[x isa Vector ? Base.unsafe_convert(T, x) : x for (x, T) in zip(given, Ts)]
        value = GC.@preserve given Base.invokelatest(call, pointer, arguments)
        push!(lines, join([replay_text(value); [join(replay_text.(x), ",") for x in given if x isa Vector]], "\t"))
    end
    println(join(lines, "\n"))
    return nothing
end

# the value of the text of an argument (the inverse of `replay_token`), and the text of a value, as Node writes them
function replay_parse(token)
    kind, rest... = split(token, ':')
    kind == "b" && return rest[1] == "true"
    kind == "i" && return parse(Int64, rest[1])
    kind == "f" && return replay_value(Float64, rest[1])
    E = Core.eval(Main, Meta.parse(rest[1]))
    return E[replay_value(E, x) for x in split(rest[2], ','; keepempty = false)]
end
replay_text(::Nothing) = ""
replay_text(x::Bool) = string(x)
replay_text(x::Integer) = string(x)
replay_text(x::AbstractFloat) = isnan(x) ? "NaN" : isinf(x) ? (x > 0 ? "Infinity" : "-Infinity") : repr(Float64(x))
