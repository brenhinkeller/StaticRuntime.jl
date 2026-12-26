## Targets
#
# What the rest of the package, the runtime included, knows a target by. How one is made, and what is done for it, is in `cross.jl`.

# A target is what a program is made for, with what that takes: the system and the architecture it has (as type and field, which the methods below choose by, so that nothing parses a triple again), how the
# machine code is made, and how the program is linked. It wraps StaticCompiler's `StaticTarget` (`static`: the machine, the toolchain and the `llc`), which is what StaticCompiler is given. `HostTarget` is
# the host's own system and architecture, made for as StaticCompiler does; `CrossTarget` is made for by retargeting (see `cross_target`), whether or not it is the host's own system and architecture: it is
# then what the program finds where it runs that the host does not know (the libraries that BLAS is in).
abstract type System end
struct MacOS         <: System end
# (the C library, as `Windows` has its: `:glibc` is Linux as it is, and `:cosmo` is a program that is linked statically with the C library of cosmopolitan, which has the numbers and layouts of Linux and runs on other systems too)
struct Linux{LIBC}   <: System end
struct Windows{CRT}  <: System end
struct WebAssembly   <: System end
struct UnknownSystem <: System end
Windows() = Windows{:unknown}()
Linux() = Linux{:glibc}()

system_symbol(::MacOS) = :macos
system_symbol(::Linux) = :linux
system_symbol(::Windows) = :windows
system_symbol(::WebAssembly) = :wasm
system_symbol(::UnknownSystem) = :unknown

system_of(triple::AbstractString) = occursin("apple", triple) ? MacOS() : occursin("linux", triple) ? Linux() : startswith(triple, "wasm") ? WebAssembly() :
                                    occursin("windows", triple) || occursin("mingw", triple) ? Windows() : UnknownSystem()
canonical_arch(a::AbstractString) = a in ("arm64", "aarch64") ? "aarch64" : a in ("x86_64", "amd64", "x64") ? "x86_64" : String(a)
triple_arch(triple::AbstractString) = canonical_arch(first(split(triple, '-')))
host_arch() = canonical_arch(string(Sys.ARCH))
system_from_symbol(s::Symbol) = s === :macos ? MacOS() : s === :linux ? Linux() : s === :windows ? Windows() : s === :wasm ? WebAssembly() : UnknownSystem()
# the system of the host (the one place that it is found out). A function, and not a constant: a second `const` of a name replaces the first without a word, which made a Windows host `:other`; a second method is an
# error when the package is precompiled
host_system_symbol() = Sys.isapple() ? :macos : Sys.islinux() ? :linux : Sys.iswindows() ? :windows : :unknown
host_system() = system_from_symbol(host_system_symbol())
# whether the triple is of the host's own system and architecture
is_host(triple::AbstractString) = triple_arch(triple) == host_arch() && system_symbol(system_of(triple)) == system_symbol(host_system())

abstract type Target{S<:System} end

struct HostTarget{S<:System} <: Target{S}
    static::StaticCompiler.StaticTarget
    triple::String
    arch::Symbol
end

struct CrossTarget{S<:System} <: Target{S}
    static::StaticCompiler.StaticTarget
    triple::String
    arch::Symbol
    foreign::Bool # another system or architecture than the host's
end

system_of(::Target{S}) where S = S()
static_target(target::Target) = target.static
Base.show(io::IO, t::Target) = print(io, typeof(t).name.name, "(", repr(t.triple), ")")

# whether the target is made for by retargeting (the code is the host's, with its own CPU left out: see `cross_target`), which a target that is not the host's is
is_cross(::HostTarget) = false
is_cross(::CrossTarget) = true

# whether the target is another system or architecture than the host's: what the host has is not what the program finds where it runs (the libraries that BLAS is in, the names that the packages chose their code by)
is_foreign(::HostTarget) = false
is_foreign(t::CrossTarget) = t.foreign

# For a program for Windows, whether its C library is the universal one (see `windows_crt`)
uses_ucrt(::Target) = false
uses_ucrt(::Target{Windows{:ucrt}}) = true

# the systems that have the functions of POSIX, or a host that gives them (that of WebAssembly takes the values of Linux where they differ: see `runtime/wasm/core.js`)
const Posix = Union{MacOS, Linux, WebAssembly}

## What the program is made for, in the code of the program

"""
    program_system() -> System
    program_arch() -> Symbol
    program_nthreads() -> Int
    program_wide_rng() -> Bool
    program_vector_math() -> Bool

The system, the architecture, the number of threads (`nthreads` of `compile_executable`) and whether `rand()` is made of lanes (`wide_rng`) and `exp` of the polynomial that vectorizes (`vector_math`) that the program is made for, in code that is compiled into a program: constants while it is compiled, so the code for other systems is not looked at, and not in the program. Code that
differs between systems dispatches on the system, or asks with `isa`:

    open_flags(::StaticRuntime.Posix) = ...
    open_flags(::StaticRuntime.Windows) = ...
    flags = open_flags(StaticRuntime.program_system())

and not `Sys.iswindows()`, which is the host's. Outside of a compilation they are the host's.
"""
program_system() = host_system()
@doc (@doc program_system) program_arch() = Sys.ARCH
@doc (@doc program_system) program_nthreads() = 0
@doc (@doc program_system) program_wide_rng() = false
@doc (@doc program_system) program_vector_math() = false

# The architecture that the layout of the C structures (`struct stat`, ...) is that of: the program's, except for cosmopolitan, whose C library has its own structures, which are those of x86-64 Linux on both architectures
layout_arch() = program_system() isa Linux{:cosmo} ? :x86_64 : program_arch()

