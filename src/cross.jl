# Cross-compilation: a program for another architecture or system than the one that compiles it.
#
# The compiler of the program is the host's: Julia's code generation (types, inlining, the layout of objects) is the host's, and the
# runtime of this package is linked in as LLVM IR. What is different for another target is the last step: the code generator that makes the machine
# code from the IR, and the linker. The IR that is made for the host is made for the target by saying so (its `target triple`; its `target datalayout` is
# left out, so that the code generator has the target's: the two have the same alignments for 64-bit little-endian targets, which the objects
# that were embedded depend on, and the layout of objects is the host's, so a target with pointers that are not 8 bytes is not possible).
# The code is made as it is for the host: by the code generator alone, with no more optimization of the IR (which Julia has made: another round of it, as
# `clang -O1` makes, changes what some programs do). That is done in this process, by Julia's own LLVM, when it has the code generator for the target
# (the host's architecture, and WebAssembly), and else by the `llc` of an LLVM of the same version that has it (`STATIC_RUNTIME_CROSS_LLC`).
# The linker is a toolchain of StaticCompiler: the `lld` that Julia has for Linux and WebAssembly, and the system's `clang` as the driver for macOS.
#
# The target is a triple (`target = "x86_64-apple-macosx11.0.0"`), or a `CrossTarget` made by `cross_target`, which also says how the code is made and linked: it has StaticCompiler's `StaticTarget`, with a `Retarget`
# (the triple, the CPU and the features of the target, and the `llc` where Julia's LLVM has not its code generator) and the toolchain that links it.
# A target that is the architecture and the system of the host is the host's (`HostTarget`).
#
# The file goes from what is the same for any target to what is for one system. What differs between systems is a method for each (on `Target{MacOS}` and so on, or on the `System` before there is a target), so that
# everything that a system needs is in its own section, and a new system is the methods that it needs:
#   `cross_target`         making a target
#   `Targets`              the types, and how a triple or a `StaticTarget` becomes one
#   `The code generator`   `llc`, the toolchain, the flags of the link, and the programs and objects that are made (`make_executable`, `make_object`)
#   `The IR for the target` what is done to the module of any target (`finalize_module!`, the hooks), and the names of the C library of the systems
#   `macOS and Linux`, `Windows`, `WebAssembly`   the methods of each system, with the code that only it has


"""
    cross_target(triple; cpu = "generic", features = "", llc = nothing, cc = nothing, cflags = ``, sysroot = nothing)

A `CrossTarget` (a retargeted `StaticTarget` of StaticCompiler, with the toolchain that links it, and the system and the architecture that the methods that differ between targets choose by) for [`compile_executable`](@ref) (`target = cross_target("x86_64-apple-macosx11.0.0")`, or just the triple). The machine code is made by Julia's LLVM if it has the code generator for the
triple (the host's architecture and WebAssembly); else by `llc`, which has to be the one of an LLVM of the version that Julia has, with the code generator for it. If it is not given, the
one in the environment variable `STATIC_RUNTIME_CROSS_LLC`, and the one next to the `clang` in `STATIC_RUNTIME_CROSS_CLANG`, are tried. `cc` is the `clang` that links a program for macOS (the one of `Clang_jll`, or the system's, by default), and
`cflags` are added to its command; `sysroot` is the root of the system's headers and libraries (for macOS, the SDK of `xcrun` is the default; for Linux, `sysroot = :glibc` is the glibc of the platform that
`StaticCompiler.glibc_sysroot` fetches, with `using Glibc_jll, Pkg`).
"""
function cross_target(triple::AbstractString; cpu::AbstractString = "generic", features::AbstractString = "", llc = nothing, cc = nothing, cflags::Cmd = ``, sysroot = nothing)
    triple = String(triple)
    command(x) = x === nothing ? nothing : (x isa Cmd ? x : Cmd([String(x)]))
    sysroot === :glibc && (sysroot = glibc_sysroot(triple))
    sysroot === :mingw && (sysroot = mingw_sysroot(triple))
    features = isempty(features) ? default_features(system_of(triple)) : String(features)
    # (the code is made for the host with its generic CPU, as `generic_host_target` says why, and retargeted)
    return Target(StaticCompiler.StaticTarget(triple, cpu, features; retarget = generic_host_target(), llc = command(llc),
                                              toolchain = cross_toolchain(triple, command(cc), cflags, sysroot === nothing ? nothing : String(sysroot))))
end

# the glibc of the platform of the triple, from StaticCompiler's extension for `Glibc_jll`
function glibc_sysroot(triple::AbstractString)
    hasmethod(StaticCompiler.glibc_sysroot, Tuple{String}) ||
        throw(ArgumentError("`sysroot = :glibc` needs the extension of StaticCompiler that fetches the C library: `using Glibc_jll, Pkg` (or give the directory of a glibc as `sysroot`)"))
    return StaticCompiler.glibc_sysroot(String(triple))
end

# the libraries of MinGW-w64 for the architecture of the triple, from StaticCompiler's extension for `Mingw_jll`
function mingw_sysroot(triple::AbstractString)
    hasmethod(StaticCompiler.mingw_sysroot, Tuple{String}) ||
        throw(ArgumentError("`sysroot = :mingw` needs the extension of StaticCompiler that fetches the libraries of MinGW-w64: `using Mingw_jll, Pkg` (or give the directory of a MinGW-w64 as `sysroot`)"))
    return StaticCompiler.mingw_sysroot(String(triple))
end

# the features of the CPU of a target, if none are given
default_features(::System) = ""

# the target of a `StaticTarget`: a `CrossTarget` if it is retargeted, and else the host's (a target that is not retargeted and not the host's is made for by retargeting first: see `resolve_target`)
function Target(static::StaticCompiler.StaticTarget)
    triple = StaticCompiler.target_triple(static)
    system = typeof(resolve_system(system_of(triple), static))
    arch = Symbol(triple_arch(triple))
    StaticCompiler.is_retargeted(static) || return HostTarget{system}(static, triple, arch)
    foreign = !is_host(triple)
    return CrossTarget{system}(static, triple, arch, foreign)
end
Target(target::Target) = target

# the system of the target, with what its `StaticTarget` says of it: the C library of a program for Windows is that of its toolchain
resolve_system(system::System, static::StaticCompiler.StaticTarget) = system
resolve_system(::Windows, static::StaticCompiler.StaticTarget) = Windows{windows_crt(static)}()

# the same target, with another `StaticTarget` in it (a toolchain, an `llc`): it is made again from it, so that what it says is what the target is
with_static(::Target, static::StaticCompiler.StaticTarget) = Target(static)

# whether a program for the target can load the libraries that are on this machine (`Libdl.dlopen`, and the libraries that BLAS, `BigInt` and the JLLs call): only one for the host's own system and architecture
# that is not made for the generic CPU of the host. For the others `libraries` is `:replace` unless it is given (the functions of libraries that have a replacement in Julia are
# replaced by it, and a call of the others is an error that says so, where there is no library to call)
can_load_libraries(::HostTarget) = true
can_load_libraries(::CrossTarget) = false

# the target that `target` stands for: the host's if it is its architecture and system, and else one that is made for by retargeting (`cross_target`)
resolve_target(target::AbstractString) = is_host(target) ? host_own_target(default_target()) : cross_target(target)
function resolve_target(target::StaticCompiler.StaticTarget)
    StaticCompiler.is_retargeted(target) && return Target(target) # (already made for by retargeting)
    triple = StaticCompiler.target_triple(target)
    is_host(triple) && return host_own_target(Target(target))
    # (a target of another architecture or system that StaticCompiler would make with the code generator of its own: here the code is the host's, and retargeted. What the target says of its toolchain is kept)
    resolved = cross_target(triple)
    return isnothing(target.toolchain) ? resolved : with_static(resolved, StaticCompiler.StaticTarget(resolved.static; toolchain = target.toolchain))
end
resolve_target(target::Target) = target

# The host's own target, as it is linked. On Windows that is by `lld` with the libraries of MinGW-w64 (`Mingw_jll`), as a program for `x86_64-w64-mingw32` is on any host, and not by the C compiler of the host
# (Clang_jll's): that has the `Float16` conversions (`__truncsfhf2`, `__extendhfsf2`) of the libgcc of MinGW-w64, which pass the value as the older ABI does (an integer) where the code generator passes it in a register
# of SSE. The definitions that the program has of its own are weak, and the ones of the library that the C compiler links with are not, so the answers were wrong (the `half` program of the cross-compilation matrix,
# on a Windows host). A target that was given a toolchain is as it was given.
function host_own_target(target::Target)
    (host_system() isa Windows && isnothing(target.static.toolchain)) || return target
    toolchain = cross_toolchain(system_of(target), target.triple, nothing, ``, nothing)
    toolchain isa StaticCompiler.LLDToolchain || return target # (a triple that has no toolchain: it is as it is)
    return with_static(target, StaticCompiler.StaticTarget(target.static; toolchain))
end

## The code generator and the linker (for any target)

# whether `llc` is one of Julia's version of LLVM that has the code generator for `arch`
function llc_supports(llc::Cmd, arch::AbstractString)
    backend = Dict("x86_64" => "x86-64", "aarch64" => "aarch64", "wasm32" => "wasm32", "wasm64" => "wasm64")
    wanted = get(backend, arch, arch)
    text = attempt(() -> read(`$llc --version`, String))
    text === nothing && return false, "`$llc` does not run"
    m = match(r"LLVM version (\d+)\.", text)
    m === nothing && return false, "`$llc` is not an llc"
    major = parse(Int, m.captures[1])
    major == Base.libllvm_version.major || return false, "`$llc` is LLVM $major, and Julia's LLVM is $(Base.libllvm_version.major): its IR is not read by another version"
    occursin(Regex("^\\s+" * wanted * "\\s", "m"), text) || return false, "`$llc` has no code generator for $arch"
    return true, ""
end

# whether Julia's LLVM has the code generator for the triple
# (the code generators of Julia's LLVM and the external `llc` are StaticCompiler's: `emit_object`; what is StaticRuntime's is which `llc` to try, and the preparation of the module for WebAssembly)
const julia_llvm_has = StaticCompiler.julia_llvm_has

# the `llc` that makes the machine code where Julia's LLVM has not the code generator: the one that the environment says (the one given to `cross_target` is in the target)
function discover_llc(triple::AbstractString)
    arch = triple_arch(triple)
    candidates = Cmd[]
    haskey(ENV, "STATIC_RUNTIME_CROSS_LLC") && push!(candidates, Cmd([ENV["STATIC_RUNTIME_CROSS_LLC"]]))
    if haskey(ENV, "STATIC_RUNTIME_CROSS_CLANG")
        next_to = joinpath(dirname(ENV["STATIC_RUNTIME_CROSS_CLANG"]), "llc")
        isfile(next_to) && push!(candidates, Cmd([next_to]))
    end
    problems = String[]
    for llc in candidates
        ok, why = llc_supports(llc, arch)
        ok && return llc
        push!(problems, why)
    end
    isempty(problems) && push!(problems, "there is none to try")
    throw(ArgumentError(string("no way to make code for ", triple, ": Julia's LLVM has no code generator for it, and ", join(unique(problems), "; "),
                               ". Give an `llc` with `cross_target(triple; llc = ...)` or the environment variable `STATIC_RUNTIME_CROSS_LLC` (or `STATIC_RUNTIME_CROSS_CLANG`, the `clang` next to it): it has to be of LLVM ",
                               Base.libllvm_version.major, " and have the code generator for ", arch, " (the `LLVM_full_jll` of the host's other architecture has, and runs under Rosetta on macOS).")))
end

# the target with the `llc` that makes its objects, if Julia's LLVM has not the code generator and none was given (the IR needs none: this is for the objects)
function with_llc(target::Target)
    (julia_llvm_has(target.triple) || !isnothing(target.static.llc)) && return target
    return with_static(target, StaticCompiler.StaticTarget(target.static; llc = discover_llc(target.triple)))
end

# the linker's driver: `clang`, which links for any target that the system has the linker and the libraries of
function cross_cc(cc)
    cc === nothing || return cc
    Sys.isapple() && Sys.which("clang") !== nothing && return `clang` # (the system's: it has the linker's options of the SDK)
    return StaticCompiler.clang()
end

# A toolchain that cannot link, and says why when it is asked to: the target is still one that IR and objects are made for
struct NoLinker <: StaticCompiler.Toolchain
    why::String
end
StaticCompiler.link(tc::NoLinker, args...; kwargs...) = throw(ArgumentError(tc.why))

# How the target is linked: a toolchain of StaticCompiler (see `StaticCompiler.link`). macOS with the system's `clang` and the SDK; Linux and WebAssembly with the `lld` that Julia has, and for Linux the C library
# of the system root. The object of the program has its `main` (`main_wrapper` of `StaticCompiler.generate_obj`), so none is added. What is missing is said when the program is linked, and not when the target is made
# (the IR and the objects need neither the SDK nor the C library).
cross_toolchain(triple::AbstractString, cc, cflags::Cmd, sysroot) = cross_toolchain(system_of(triple), triple, cc, cflags, sysroot)

cross_toolchain(system::System, triple, cc, cflags, sysroot) = NoLinker("programs for $triple ($(system_symbol(system))) can not be linked yet")

small_flags(::Target) = ``

# How the flags of the link are chosen: by the toolchain of the target and the system that it is for, and not by the host. A C compiler driver is given the options of its linker (the libraries that the system has apart,
# `-Wl,` for the linker's own); `lld`, which the toolchain is already given the libraries of, only what makes the program smaller (the stack that a program for Windows has is in the toolchain's flags, see `cross_toolchain`).
# With `small = true`, what the file has that the program does not need is left out. On macOS, the names of the functions that are not exported (all of those of the program, but its entry point; `-x`): a program does
# not look at them, and they are 5 to 25 kB; and the segment of the constants and the table of the addresses of functions, which is made read-only when the program starts (`-no_data_const`): it is a page of 16 kB, and a program of
# a few kilobytes has a few hundred bytes in it. On Linux and Windows, the symbols (`-s`).
function link_flags(target::Target, small::Bool = false; shared::Bool = false)
    tc = target.static.toolchain
    (tc === nothing || tc isa StaticCompiler.CCToolchain) || return small ? small_flags(target) : ``
    return driver_flags(target, small, shared)
end

driver_flags(::Target, small, shared) = ``

# The name of the entry point of an executable: it is called by name from a `main` that the toolchain or the program has, except where a C compiler links the entry point itself (`-e _name` on macOS), so an entry point that is
# named `main` is a second `main` ("multiple definition of `main`"), which would call itself. Its symbol is then `julia_main_...` (`demangle = false`: `julia_`, the name and the types of the arguments), unless the caller chose.
function executable_kwargs(args, kwargs::NamedTuple, target::Target)
    haskey(kwargs, :demangle) && return kwargs
    tc = target.static.toolchain
    llvm_to_clang = get(kwargs, :llvm_to_clang, StaticCompiler.needs_ir(target.static))
    entry_itself = target isa Target{MacOS} && (tc === nothing || tc isa StaticCompiler.CCToolchain) && !llvm_to_clang && isnothing(get(target_hooks(target), :main_prologue, nothing))
    entry_itself && return kwargs
    funcs = args[1] isa Function ? nothing : args[1]
    name = funcs === nothing ? (length(args) >= 4 ? args[4] : StaticCompiler.fix_name(args[1])) :
                               (length(args) >= 3 ? args[3] : StaticCompiler.fix_name(first(first(funcs))))
    return String(name) == "main" ? merge(kwargs, (; demangle = false)) : kwargs
end

# What a program for the target is linked with that the program has not made: the runtime of WebAssembly (the functions of the C library that the code generator calls for `setjmp` and `longjmp` have to be in an object
# of their own: it makes the declarations of them in the module that has the `setjmp`, and the same names in that module are other functions)
extra_objects(::Target, path, filename) = String[]

# What is done around the link, for a system that needs it: before it, after it (`exe` is the file that was made), and when it failed (`err`, with the toolchain that linked)
before_link(::Target) = nothing

after_link(::Target, exe) = nothing

link_failed(::Target, err) = nothing

# A program for another target than the host's, as IR or as an object, not linked (`output = :llvmir` or `:object`): the code is made as for an executable, with the entry point's `main`, and written next to it as
# `filenamebase.<triple>.ll` or `.o`
function make_object(f::Function, types, path::String, filenamebase::String; target::Target, output::Symbol, small::Bool = false, demangle = true, also_expose = Tuple{Function,Tuple{DataType}}[], llvm_postprocess=nothing, kwargs...)
    funcs = vcat([(f, types)], also_expose)
    StaticCompiler.check_signature(f, types; target = target.static, kwargs...)
    main_wrapper = first(StaticCompiler.compiled_names(funcs; demangle, target = target.static)) # (the name of the function, as `demangle` says)
    output === :llvmir || (target = with_llc(target))
    hooks = target_hooks(target; prepare = output !== :llvmir)
    main_prologue = get(hooks, :main_prologue, nothing)
    llvm_finalize = get(hooks, :llvm_finalize, nothing)
    generate = output === :llvmir ? StaticCompiler.generate_ir : StaticCompiler.generate_obj
    return generate(funcs, path, "$filenamebase.$(target.triple)"; target = target.static, demangle, main_wrapper, main_prologue, llvm_postprocess, llvm_finalize, kwargs...)
end

# `lld` links objects and not LLVM IR, so a program that is made through IR (`llvm_to_clang = true`) on a Windows host is linked by the C compiler, with the builtins of the program in it (see `host_own_target`)
function ir_target(target::HostTarget{<:Windows})
    target.static.toolchain isa StaticCompiler.LLDToolchain || return target
    return with_static(target, StaticCompiler.StaticTarget(target.static; toolchain = StaticCompiler.CCToolchain(StaticCompiler.clang(); builtins = true)))
end
ir_target(target::Target) = target

# A toolchain of `lld` that has no sysroot gets that of the artifact that the extensions of StaticCompiler fetch (`Glibc_jll`, `Mingw_jll`), when the program is linked and not when the target is made
function with_default_sysroot(target::Target)
    tc = target.static.toolchain
    (tc isa StaticCompiler.LLDToolchain && isnothing(tc.sysroot) && tc.flavor in (:gnu, :mingw)) || return target
    f = tc.flavor === :gnu ? StaticCompiler.glibc_sysroot : StaticCompiler.mingw_sysroot
    hasmethod(f, Tuple{StaticCompiler.StaticTarget}) || return target # (`link` says what is missing)
    tc = StaticCompiler.LLDToolchain(tc.flavor, f(target.static), tc.dynamic_linker, tc.libs, tc.flags, tc.builtins)
    return with_static(target, StaticCompiler.StaticTarget(target.static; toolchain = tc))
end

# the program for the target, linked: StaticCompiler's `compile_executable` with the hooks of the target (see `target_hooks`), the flags of the link that the toolchain takes, and what is linked with it and what follows
# (the same for the host's own target and for another, which differ in the target and its toolchain)
function make_executable(args...; target::Target, small::Bool = false, cflags = ``, output::Symbol = :executable, kwargs...)
    before_link(target)
    # (the code generator is only needed where the program is made into objects here: not where the IR goes to a C compiler)
    ir = get(kwargs, :llvm_to_clang, StaticCompiler.needs_ir(target.static))
    ir || (target = with_llc(target))
    path = length(args) >= 3 ? args[3] : pwd()
    name = length(args) >= 4 ? args[4] : StaticCompiler.fix_name(args[1])
    filename = String(get(kwargs, :filename, name))
    target = with_default_sysroot(target)
    objects = extra_objects(target, path, filename)
    try
        kw = merge(target_hooks(target), executable_kwargs(args, NamedTuple(kwargs), target))
        exe = try
            StaticCompiler.compile_executable(args...; kw..., target = target.static, cflags = `$(link_flags(target, small)) $cflags $objects`)
        catch err
            link_failed(target, err)
            rethrow()
        end
        after_link(target, exe)
        return exe
    finally
        foreach(o -> rm(o; force = true), objects)
    end
end

## The IR for the target (for any target)

# The module of the program for the target when the code is made (`llvm_finalize` of `StaticCompiler.generate_obj`), for any target, the host's own and another system: the names of the C library of the system (and what the
# program may not have for it) where the host's names are not the target's, the exceptions, the streams and the start of a program for Windows, and for WebAssembly the setjmp, the streams and the top of the stack, and the
# preparation of the module for its code generator (`prepare`: not for the IR that is only written). (For a target that is retargeted, its triple, its data layout and the host's CPU are what `StaticTarget(...; retarget)` gives:
# see `StaticCompiler.retarget!`.)
function finalize_module!(mod::LLVM.Module, target::Target; prepare::Bool = true)
    # (in the context of the module, which is not always the one that is active: `static_llvm_module` is called by a program that has none, and the types that the code of the target makes are of the context that is active)
    LLVM.context!(LLVM.context(mod)) do
        # (what is the host's own is the target's: the names of its C library are right, so what is refused and renamed is for another system, and for Windows, where the host's code may be for another C library)
        uses_ucrt(target) || replace_acrt_streams!(mod) # (the streams of the UCRT are a function of it alone: no other system's C library, and not the MinGW-w64's `msvcrt`, has `__acrt_iob_func`)
        before_renaming!(mod, target)
        (is_foreign(target) || target isa Target{<:Windows}) && rename_system_symbols!(mod, system_of(target))
        after_renaming!(mod, target; prepare)
        prepare && haskey(ENV, "STATIC_RUNTIME_CROSS_DUMP") && write(ENV["STATIC_RUNTIME_CROSS_DUMP"], string(mod)) # (for looking at what the code generator is given)
    end
    return mod
end

# (for Windows the setjmp and longjmp of the host's system are replaced first: glibc's `__sigsetjmp` is a name that Windows has not, and the refusal in `rename_system_symbols!` would find it)
before_renaming!(mod, ::Target) = nothing

after_renaming!(mod, ::Target; prepare) = nothing

# What a target asks of the program that is made for it, as the hooks of StaticCompiler's `compile_executable` and `generate_obj`/`generate_ir` take them: `llvm_finalize`, the module when it is complete, and `main_prologue`, what the `main`
# does first. They are the same for any target and any toolchain: the host's own, another, linked by a C compiler or by `lld`. A target that needs neither (the host's own, on macOS and Linux) has none.
function target_hooks(target::Target; prepare::Bool = true)
    (is_foreign(target) || target isa Target{<:Windows}) || return (;)
    return (; llvm_finalize = mod -> finalize_module!(mod, target; prepare), main_prologue = startup_prologue(target))
end

# what the `main` of a program does first, where the system needs it
startup_prologue(::Target) = nothing

# The hooks for a shared library: what the module is given when it is complete (`llvm_finalize`), and not what a program starts with (`main_prologue`: a library has no `main`)
library_hooks(target::Target) = (hooks = target_hooks(target); haskey(hooks, :llvm_finalize) ? (; llvm_finalize = hooks.llvm_finalize) : (;))


# a function or a global variable of the module
named_value(mod::LLVM.Module, name::AbstractString) = haskey(LLVM.functions(mod), name) ? LLVM.functions(mod)[name] : haskey(LLVM.globals(mod), name) ? LLVM.globals(mod)[name] : nothing

# `from` is called `to`: where the module has `to` as well, the uses of `from` are of it
function rename_symbol!(mod::LLVM.Module, from::AbstractString, to::AbstractString)
    v = named_value(mod, from)
    v === nothing && return
    existing = named_value(mod, to)
    if existing === nothing
        LLVM.name!(v, to)
    else
        LLVM.replace_uses!(v, existing)
        LLVM.erase!(v)
    end
    return
end


# What the C libraries of the systems call the same, and what a system does not have, are methods of the system (`renames`, `unavailable`: in the section of each, with the other things that are only for it); a system
# that has neither has the defaults.
renames(::System) = Pair{String,String}[]
unavailable(::System) = String[]

# the host's own system and architecture, and what a package that chose by the host's system when it was compiled has chosen: flags of `mmap` are Julia's
host_flags() = ["mmap"]

function rename_system_symbols!(mod::LLVM.Module, system::System)
    for (from, to) in renames(system)
        rename_symbol!(mod, from, to)
    end
    wrong = unavailable(system)
    # (a declaration that nothing calls is no use of the function: the module can have those of code that was not kept, and they are not linked)
    used(w) = (v = named_value(mod, w); v !== nothing && (!(v isa LLVM.Function) || LLVM.isdeclaration(v)) && !isempty(collect(LLVM.uses(v)))) # (what the program defines itself is not one that the system has to: see `WINDOWS_LOADER_IR`)
    found = String[w for w in wrong if used(w)]
    system == host_system() || append!(found, String[w for w in host_flags() if used(w)]) # (what the host's packages chose for the host's system is right for the host's system)
    isempty(found) || throw(ArgumentError(string("the program uses ", join(("`$w`" for w in found), ", "), ", which a program for ", system_symbol(system), " does not have, or has other arguments for (the code of the host's system, chosen when a package was compiled)")))
    return mod
end

## macOS and Linux

# What the C libraries of the systems call the same: the standard streams that StaticTools has as globals (it chooses by the host's system when it is compiled), and `sigsetjmp` (glibc has it as a macro of
# `__sigsetjmp`). And what the program may not have for a system that is not the host's: what only the host's system has (the code of this package for it is chosen by the target, so
# these are from what is not: packages that choose by the host's system, as `Mmap` does with the flags of `mmap`, which are Julia's).
# (both directions: the code is made on the host, and the names are those of the host's system, which is Linux on a Linux host, and macOS on a Mac, whichever the target is)
renames(::Linux) = ["__stdoutp" => "stdout", "__stderrp" => "stderr", "__stdinp" => "stdin", "sigsetjmp" => "__sigsetjmp"]
renames(::MacOS) = ["stdout" => "__stdoutp", "stderr" => "__stderrp", "stdin" => "__stdinp", "__sigsetjmp" => "sigsetjmp"]

# what only macOS has, and what only Linux has: the other does not have it, and a program that calls it is refused
macos_only() = ["_NSGetEnviron", "getattrlist", "mach_host_self", "host_statistics", "sysctlbyname", "__error", "pthread_get_stackaddr_np", "pthread_get_stacksize_np", "_NSGetExecutablePath"]
linux_only() = ["__errno_location", "__libc_stack_end", "__sigsetjmp", "sysinfo"]
unavailable(::Linux) = macos_only()
unavailable(::MacOS) = linux_only()

function cross_toolchain(::MacOS, triple, cc, cflags, sysroot)
    # (on a Mac, the system's `clang` links, with Apple's linker and the SDK of Xcode; anywhere else, `lld` does, and it needs an SDK that is given, or `SDKROOT`: `StaticCompiler.macos_sdk`)
    if cc === nothing && !(Sys.isapple() && Sys.which("clang") !== nothing)
        return StaticCompiler.LLDToolchain(:darwin; sysroot, flags = cflags)
    end
    sdk = sysroot === nothing ? (Sys.isapple() && Sys.which("xcrun") !== nothing ? strip(read(`xcrun --show-sdk-path`, String)) : nothing) : sysroot
    sdk === nothing && return NoLinker("a program for macOS needs the SDK: give `sysroot = ...` to `cross_target`")
    flags = String["--target=$triple", "-isysroot", sdk, "-mlinker-version=900"]
    return StaticCompiler.CCToolchain(`$(cross_cc(cc)) $flags $cflags`; builtins = true) # (the SDK has no compiler-rt for the calls that the code generator makes)
end

function cross_toolchain(::Linux, triple, cc, cflags, sysroot)
    sysroot === nothing && return NoLinker("a program for $triple needs the C library of the target: give `sysroot = ...` to `cross_target` (a directory with the `lib` of a glibc: `sysroot = :glibc`, or the `Glibc_jll` artifact for the platform, or a root of the target's)")
    return StaticCompiler.LLDToolchain(:gnu; sysroot, flags = cflags)
end

# A link for Linux that failed can be of a function that the glibc that it is linked with does not have yet: the one that is pinned for `Glibc_jll` (`StaticCompiler.glibc_sysroot`) can be older than the program needs
function warn_glibc_too_old(tc::StaticCompiler.LLDToolchain)
    version = isnothing(tc.sysroot) ? nothing : StaticCompiler.glibc_version(tc.sysroot)
    @warn string("The link failed. If `lld` said that a function is an undefined symbol, it may be one that the glibc that the program is linked with (", version === nothing ? "of a version that is not known" : "version $version",
                 ") does not have yet: `Process` needs 2.29 (`posix_spawn_file_actions_addchdir_np`), and `stat` is a function of the library from 2.33. A newer `Glibc_jll` has them; an older one makes programs that run on older systems.")
end

# what makes a program smaller: the symbols are left out of it (the options of the linker, which the driver of the C compiler is given as `-Wl,`)
small_flags(target::Target{MacOS}) = target.static.toolchain isa StaticCompiler.CCToolchain ? `-Wl,-x -Wl,-no_data_const` : `-x -no_data_const`
small_flags(::Target{Linux}) = `-s`

# (the math library: its functions, which Julia code calls by name, are in `libm`, which is not linked by default, as it is on macOS)
driver_flags(::Target{Linux}, small, shared) = small ? `-lm -ldl -Wl,-s` : `-lm -ldl`
# (clang does not find out which linker it has, and so gives it the version of the system with the option that is the old one, `-macosx_version_min`, which the linker of recent versions says has been
# renamed, once for each program that is made. With the version of the linker said, it gives the new one, `-platform_version`, which linkers have understood since Xcode 11 (version 520))
driver_flags(::Target{MacOS}, small, shared) = small ? `-mlinker-version=900 -Wl,-x -Wl,-no_data_const` : `-mlinker-version=900`

function link_failed(target::Target{Linux}, err::ProcessFailedException)
    tc = StaticCompiler.toolchain(target.static)
    tc isa StaticCompiler.LLDToolchain && warn_glibc_too_old(tc)
end

## Windows

# The functions that a program for Windows must not call: the POSIX ones that the C library of Windows does not have, and those that it has with other arguments or other structures (`open` has other flags, `stat` and `readdir`
# other layouts, `errno` is a function of another name). The code of this package for files, directories, the environment and the clock does not call them for Windows (`overrides/windows.jl` has the wide functions of the C
# library and those of Windows, in their place), so this is what is left of them if one is called, and a program that calls one is refused when it is made, with the name, as it would be a wrong call at run time otherwise: links and `mmap` (processes and libraries loaded when the program runs have their own code for Windows), and anything that is called by a name that is in it.
unavailable(::Windows) = [macos_only(); linux_only(); ["open", "fopen", "fdopen", "stat", "lstat", "access", "mkdir", "rmdir", "chmod", "ftruncate", "symlink", "readlink", "realpath", "mkstemp", "mkdtemp", "opendir", "readdir", "closedir", "pipe", "waitpid",
                    "posix_spawn", "posix_spawnp", "posix_spawn_file_actions_init", "posix_spawn_file_actions_destroy", "posix_spawn_file_actions_addopen", "posix_spawn_file_actions_addclose",
                    "posix_spawn_file_actions_adddup2", "posix_spawn_file_actions_addchdir_np", "mmap", "dlopen", "dlsym", "dlclose", "dlerror", "dladdr", "sysconf", "getpagesize", "getrlimit", "nanosleep",
                    "clock_gettime", "getentropy", "setenv", "unsetenv", "strerror_r", "getcwd", "chdir", "gethostname", "pthread_self", "utimes",
                                                             "sleep", "getppid", "getuid", "geteuid", "getgid", "strcasecmp", "strncasecmp",
                    # (not of the C standard: the CRT of Windows has none of these, or has the `_` names of them)
                    "strtok_r", "strndup", "strlcpy", "strlcat", "stpcpy", "stpncpy", "strsep", "putenv", "rand_r", "random", "srandom", "drand48", "erand48", "srand48", "lrand48",
                    "arc4random", "arc4random_uniform", "posix_memalign", "aligned_alloc", "isascii", "toascii", "timegm", "strptime", "tzset", "asctime_r", "ctime_r", "clock_getres",
                    "clock_settime", "getline", "getdelim", "fileno", "dup", "dup2", "isatty", "fsync", "fdatasync", "truncate", "link", "pread", "pwrite", "fcntl", "ioctl", "pipe2",
                    "umask", "rewinddir", "chown", "fchmod", "fstat", "fchdir", "getlogin", "getpgrp", "setsid", "alarm", "pause", "getrusage", "setrlimit", "uname", "nice", "sched_yield",
                    "nl_langinfo", "sigaction", "sigemptyset", "sigfillset", "sigaddset", "sigprocmask"]]

function cross_toolchain(::Windows, triple, cc, cflags, sysroot)
    occursin("msvc", triple) && return NoLinker("a program for $triple (the runtime of MSVC) can not be linked: programs for Windows are linked with the libraries of MinGW-w64, for `x86_64-w64-mingw32`")
    # (the stack of the main thread is 8 MiB, as it is on Linux and macOS: the linker's own is 1 or 2 MiB, which a program that recurses deeply does not fit in)
    return StaticCompiler.LLDToolchain(:mingw; sysroot, flags = `--stack=8388608 $cflags`) # (without a `sysroot`, the libraries of `Mingw_jll`, when the program is linked: see `StaticCompiler.link`)
end

small_flags(::Target{<:Windows}) = `-s`

# A link that fails on Windows is mostly the machine: the tools are executables of artifacts (`LLD_jll`, `Clang_jll`, `Mingw_jll`), which need their libraries (found through the environment that the JLL sets) and which security software
# may block. So that a report of it says whether they start, the message says how to find out (`Process` of the linker that fails says only `program not executable`, or that it exited with 1)
function link_failed(target::Target{<:Windows}, err::ProcessFailedException)
    tc = StaticCompiler.toolchain(target.static)
    tool, call = tc isa StaticCompiler.CCToolchain ? ("clang", "using Clang_jll; run(`\$(Clang_jll.clang()) --version`)") : ("lld", "using LLD_jll; run(`\$(LLD_jll.lld()) --version`)")
    @warn string("The link failed. If the message above is that a program could not be executed, or is about a library (a `.dll`) that is missing, it is the machine and not the program: the linker (`", tool, "`) is an executable of an artifact that ",
                 "needs its libraries, and security software or the policy of a company computer can block it. To see whether it starts, run `", call, "`; if it does not, ",
                 "`Pkg.build()`, reinstalling the artifact (`Pkg.gc()`, then `Pkg.instantiate()`), or an exception for the folder `.julia/artifacts` in the security software may be needed. The libraries of the program are those of `Mingw_jll` ",
                 "(`using Mingw_jll`, which `Pkg` fetches when the program is linked).")
end

function before_renaming!(mod, target::Target{<:Windows})
    windows_sjlj!(mod, target.arch)
    define_windows_libc!(mod, system_of(target))
end

after_renaming!(mod, target::Target{<:Windows}; prepare) = define_windows_streams!(mod, system_of(target))

startup_prologue(::Target{<:Windows}) = windows_startup_prologue

# The C library that a program for Windows is linked with, which decides what the program finds of the standard streams and of the functions that print: `:msvcrt`, the one that MinGW-w64 links with (`Mingw_jll`, and any
# toolchain that gives `msvcrt` as a library), or `:ucrt`, the universal one (a C compiler driver that has `libucrt` where it looks for libraries; what the standard streams and `printf` of it are is said below). It is asked of the
# toolchain of the target, and of nothing else, so that a toolchain that is given decides it.
function windows_crt(static::StaticCompiler.StaticTarget)
    tc = static.toolchain
    tc isa StaticCompiler.LLDToolchain && return "ucrt" in tc.libs ? :ucrt : :msvcrt
    (tc === nothing || tc isa StaticCompiler.CCToolchain) || return :msvcrt
    cc = tc === nothing ? StaticCompiler.clang() : tc.cc
    triple = StaticCompiler.target_triple(static)
    found = attempt(() -> strip(read(`$cc --target=$triple -print-file-name=libucrt.a`, String)), "")
    return isabspath(found) ? :ucrt : :msvcrt # (a library that is not found is said by its name alone)
end
windows_crt(::Target{Windows{C}}) where C = C

# What the code of the packages asks the C library for, with a name that the C library of Windows has not, and that Windows has a function for: it is defined in the program, by that. (The code of this package for the entropy of the system
# asks Windows for it directly; this is for what some other code asks `getentropy` for.) A function that is not declared is not defined. The universal C library has `printf` and `fprintf` as inline functions of its headers over
# `__stdio_common_vfprintf`, and not as functions of its own, so for it they are defined here as the headers define them (the `va_list` of Windows x64 is the pointer to the arguments).
windows_libc_ir() = Dict(
    # (`localtime_r` and `gmtime_r` are POSIX's, which Julia's `Libc.TmStruct` calls: both C libraries of Windows have them as `_localtime64_s` and `_gmtime64_s`, which take the arguments in the other order and say if it worked)
    "localtime_r" => """
        declare i32 @_localtime64_s(ptr, ptr)
        define linkonce_odr hidden ptr @localtime_r(ptr %time, ptr %result) {
          %status = call i32 @_localtime64_s(ptr %result, ptr %time)
          %failed = icmp ne i32 %status, 0
          %out = select i1 %failed, ptr null, ptr %result
          ret ptr %out
        }
        """,
    "gmtime_r" => """
        declare i32 @_gmtime64_s(ptr, ptr)
        define linkonce_odr hidden ptr @gmtime_r(ptr %time, ptr %result) {
          %status = call i32 @_gmtime64_s(ptr %result, ptr %time)
          %failed = icmp ne i32 %status, 0
          %out = select i1 %failed, ptr null, ptr %result
          ret ptr %out
        }
        """,
    "getentropy" => """
        declare i8 @SystemFunction036(ptr, i32)
        define linkonce_odr hidden i32 @getentropy(ptr %buffer, i64 %size) {
          %n = trunc i64 %size to i32
          %ok = call i8 @SystemFunction036(ptr %buffer, i32 %n)
          %success = icmp ne i8 %ok, 0
          %status = select i1 %success, i32 0, i32 -1
          ret i32 %status
        }
        """,
)
extra_libc_definitions(::Windows) = Dict{String,String}()
extra_libc_definitions(::Windows{:ucrt}) = Dict(
    # (the collector saves the registers of the caller in a buffer, to find the pointers that are in them: `_setjmp` is what it calls, which the UCRT does not export (a program for MinGW-w64's UCRT does not link with it). The
    # callee-saved registers of Windows x64, and the stack pointer: all that the collector looks at. `rcx` is the buffer, which is not one that the caller keeps in a register of its own. Returns 0, once, as `setjmp` does the first time.)
    "_setjmp" => """
        define linkonce_odr hidden i32 @_setjmp(ptr %buffer) noinline nounwind {
          call void asm sideeffect "movq %rbx, 0(%rcx)\0A\09movq %rbp, 8(%rcx)\0A\09movq %rdi, 16(%rcx)\0A\09movq %rsi, 24(%rcx)\0A\09movq %r12, 32(%rcx)\0A\09movq %r13, 40(%rcx)\0A\09movq %r14, 48(%rcx)\0A\09movq %r15, 56(%rcx)\0A\09movq %rsp, 64(%rcx)", "{rcx},~{memory}"(ptr %buffer)
          ret i32 0
        }
        """,
    "printf" => """
        declare void @llvm.va_start.p0(ptr)
        declare void @llvm.va_end.p0(ptr)
        declare ptr @__acrt_iob_func(i32)
        declare i32 @__stdio_common_vfprintf(i64, ptr, ptr, ptr, ptr)
        define linkonce_odr hidden i32 @printf(ptr %format, ...) {
          %list = alloca ptr, align 8
          call void @llvm.va_start.p0(ptr %list)
          %arguments = load ptr, ptr %list, align 8
          %stream = call ptr @__acrt_iob_func(i32 1)
          %status = call i32 @__stdio_common_vfprintf(i64 0, ptr %stream, ptr %format, ptr null, ptr %arguments)
          call void @llvm.va_end.p0(ptr %list)
          ret i32 %status
        }
        """,
    "fprintf" => """
        declare void @llvm.va_start.p0(ptr)
        declare void @llvm.va_end.p0(ptr)
        declare i32 @__stdio_common_vfprintf(i64, ptr, ptr, ptr, ptr)
        define linkonce_odr hidden i32 @fprintf(ptr %stream, ptr %format, ...) {
          %list = alloca ptr, align 8
          call void @llvm.va_start.p0(ptr %list)
          %arguments = load ptr, ptr %list, align 8
          %status = call i32 @__stdio_common_vfprintf(i64 0, ptr %stream, ptr %format, ptr null, ptr %arguments)
          call void @llvm.va_end.p0(ptr %list)
          ret i32 %status
        }
        """,
)
function define_windows_libc!(mod::LLVM.Module, system::Windows)
    for (name, ir) in Iterators.flatten((windows_libc_ir(), extra_libc_definitions(system)))
        v = named_value(mod, name)
        (v isa LLVM.Function && LLVM.isdeclaration(v)) || continue
        Runtime.link_ir!(mod, ir)
    end
    return mod
end

# StaticTools, compiled on a Windows host, gets the standard streams from `__acrt_iob_func(i)` of the UCRT (0 is the standard input, 1 the output, 2 the error), which is not a function of the other systems' C
# libraries. It is made here a function of the module that loads the global of the stream (`stdin`, `stdout`, `stderr`, which the renames and the streams of each system then make what the target has).
function replace_acrt_streams!(mod::LLVM.Module)
    haskey(LLVM.functions(mod), "__acrt_iob_func") || return mod
    old = LLVM.functions(mod)["__acrt_iob_func"]
    LLVM.isdeclaration(old) || return mod
    ptr, i32 = LLVM.PointerType(), LLVM.IntType(32)
    streams = Dict(name => (haskey(LLVM.globals(mod), name) ? LLVM.globals(mod)[name] : LLVM.GlobalVariable(mod, ptr, name)) for name in ("stdin", "stdout", "stderr"))
    for name in ("stdin", "stdout", "stderr")
        LLVM.linkage!(streams[name], LLVM.API.LLVMExternalLinkage)
    end
    getter = LLVM.Function(mod, "_static_acrt_iob_func", LLVM.FunctionType(ptr, [i32]))
    LLVM.linkage!(getter, LLVM.API.LLVMInternalLinkage)
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        entry = LLVM.BasicBlock(getter, "entry")
        out, err = LLVM.BasicBlock(getter, "out"), LLVM.BasicBlock(getter, "err")
        LLVM.position!(builder, LLVM.at_end(entry))
        index = LLVM.parameters(getter)[1]
        LLVM.br!(builder, LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, index, LLVM.ConstantInt(i32, 1)), out, err)
        LLVM.position!(builder, LLVM.at_end(out))
        LLVM.ret!(builder, LLVM.load!(builder, ptr, streams["stdout"]))
        # (the standard error for 2, and the standard input for anything else)
        LLVM.position!(builder, LLVM.at_end(err))
        is_err = LLVM.icmp!(builder, LLVM.API.LLVMIntEQ, index, LLVM.ConstantInt(i32, 2))
        LLVM.ret!(builder, LLVM.select!(builder, is_err, LLVM.load!(builder, ptr, streams["stderr"]), LLVM.load!(builder, ptr, streams["stdin"])))
    end
    LLVM.replace_uses!(old, getter)
    LLVM.erase!(old)
    return mod
end

# `try` of Julia is `sigsetjmp` and `throw` is `siglongjmp` (in the runtime of this package), which the C library of Windows has not: `_setjmp` of it keeps a buffer of 256 bytes (more than the host's `jmp_buf`, which is
# the size of the handler that the program has for it) and `longjmp` unwinds the stack by the information that the frames have, and the buffers are not made for that. LLVM has its own: `llvm.eh.sjlj.setjmp`, which
# keeps where to go in a buffer of five words (the caller keeps the frame in the first and the stack pointer in the third, as `__builtin_setjmp` of C does) and takes the registers as lost (so that what is live is in the
# frame), and `llvm.eh.sjlj.longjmp`, which goes there with the value 1, which is what a `throw` gives.
function windows_sjlj!(mod::LLVM.Module, arch::Symbol = :x86_64)
    arch === :x86_64 || throw(ArgumentError("the exceptions of a program for Windows are made for x86-64 (the register of the frame is `rbp`): not for $arch yet"))
    ptr, i32 = LLVM.PointerType(), LLVM.IntType(32)
    intrinsics = Dict{String,LLVM.Function}()
    intrinsic(name, ret, args) = get!(() -> (haskey(LLVM.functions(mod), name) ? LLVM.functions(mod)[name] : LLVM.Function(mod, name, LLVM.FunctionType(ret, args))), intrinsics, name)
    for name in ("sigsetjmp", "__sigsetjmp", "siglongjmp", "__siglongjmp", "setjmp", "_setjmp_program", "longjmp")
        haskey(LLVM.functions(mod), name) || continue
        old = LLVM.functions(mod)[name]
        setting = name in ("sigsetjmp", "__sigsetjmp", "setjmp", "_setjmp_program")
        for use in collect(LLVM.uses(old))
            call = LLVM.user(use)
            call isa LLVM.CallBase || continue
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.before(call))
                buffer = first(LLVM.operands(call)) # (the buffer; the flag for the signal mask, and the value that `siglongjmp` gives, are dropped)
                if setting
                    # (the intrinsic keeps where to go, in the second word: the frame register is the first and the stack pointer the third, which the caller keeps. The register itself, which the code of the
                    # function addresses its frame by, and not `llvm.frameaddress`, which is what `__builtin_setjmp` of C keeps, and on Windows is not the register but 0x80 below it)
                    stacksave = intrinsic("llvm.stacksave.p0", ptr, LLVM.LLVMType[])
                    frame_register = LLVM.InlineAsm(LLVM.FunctionType(ptr, LLVM.LLVMType[]), "movq %rbp, \$0", "=r,~{dirflag},~{fpsr},~{flags}", true)
                    frame = LLVM.call!(builder, LLVM.FunctionType(ptr, LLVM.LLVMType[]), frame_register, LLVM.Value[])
                    LLVM.alignment!(LLVM.store!(builder, frame, buffer), 8)
                    stack = LLVM.call!(builder, LLVM.function_type(stacksave), stacksave, LLVM.Value[])
                    stack_slot = LLVM.gep!(builder, LLVM.IntType(8), buffer, LLVM.Value[LLVM.ConstantInt(LLVM.IntType(64), 16)])
                    LLVM.alignment!(LLVM.store!(builder, stack, stack_slot), 8)
                    setjmp = intrinsic("llvm.eh.sjlj.setjmp", i32, [ptr])
                    replacement = LLVM.call!(builder, LLVM.function_type(setjmp), setjmp, LLVM.Value[buffer])
                    # (the intrinsic is not marked as one that returns twice: without the mark the code generator gives the stack slot of a value that the `catch` reads to another value in the `try`)
                    LLVM.API.LLVMAddCallSiteAttribute(replacement, reinterpret(LLVM.API.LLVMAttributeIndex, LLVM.API.LLVMAttributeFunctionIndex), LLVM.EnumAttribute("returns_twice"))
                    LLVM.replace_uses!(call, replacement)
                else
                    longjmp = intrinsic("llvm.eh.sjlj.longjmp", LLVM.VoidType(), [ptr])
                    LLVM.call!(builder, LLVM.function_type(longjmp), longjmp, LLVM.Value[buffer])
                end
                LLVM.erase!(call)
            end
        end
        isempty(collect(LLVM.uses(old))) && LLVM.erase!(old)
    end
    return mod
end

# The standard streams of the C library of Windows (`msvcrt`, which MinGW-w64 links with) are the elements of an array that `__iob_func()` returns (`stdin`, `stdout` and `stderr` are `&__iob_func()[0]`, `[1]` and `[2]`, each of
# 48 bytes), and not variables that have the address: where the program has them as the globals of macOS (`__stdoutp`) or of Linux (`stdout`), what it loads from them is the call of a function.
function define_windows_streams!(mod::LLVM.Module, system::Windows)
    ptr, i32, i64 = LLVM.PointerType(), LLVM.IntType(32), LLVM.IntType(64)
    streams = [(name, index) for (name, index) in ("__stdoutp" => 1, "__stderrp" => 2, "__stdinp" => 0, "stdout" => 1, "stderr" => 2, "stdin" => 0) if haskey(LLVM.globals(mod), name)]
    isempty(streams) && return mod
    getter = LLVM.Function(mod, "_static_stdstream", LLVM.FunctionType(ptr, [i64]))
    LLVM.linkage!(getter, LLVM.API.LLVMInternalLinkage)
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(getter, "entry")))
        if system isa Windows{:ucrt}
            # (the universal C library: `__acrt_iob_func(index)` is the stream)
            iob = haskey(LLVM.functions(mod), "__acrt_iob_func") ? LLVM.functions(mod)["__acrt_iob_func"] : LLVM.Function(mod, "__acrt_iob_func", LLVM.FunctionType(ptr, [i32]))
            LLVM.ret!(builder, LLVM.call!(builder, LLVM.function_type(iob), iob, LLVM.Value[LLVM.trunc!(builder, LLVM.parameters(getter)[1], i32)]))
        else
            iob = haskey(LLVM.functions(mod), "__iob_func") ? LLVM.functions(mod)["__iob_func"] : LLVM.Function(mod, "__iob_func", LLVM.FunctionType(ptr, LLVM.LLVMType[]))
            base = LLVM.call!(builder, LLVM.function_type(iob), iob, LLVM.Value[])
            offset = LLVM.mul!(builder, LLVM.parameters(getter)[1], LLVM.ConstantInt(i64, 48))
            LLVM.ret!(builder, LLVM.gep!(builder, LLVM.IntType(8), base, LLVM.Value[offset]))
        end
    end
    for (name, index) in streams
        g = LLVM.globals(mod)[name]
        for use in collect(LLVM.uses(g))
            load = LLVM.user(use)
            load isa LLVM.LoadInst || throw(ArgumentError("the program uses the standard stream `$name` other than by loading it, which a program for Windows can not have: its streams are the elements of an array"))
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.before(load))
                LLVM.replace_uses!(load, LLVM.call!(builder, LLVM.function_type(getter), getter, LLVM.Value[LLVM.ConstantInt(i64, index)]))
                LLVM.erase!(load)
            end
        end
        isempty(collect(LLVM.uses(g))) && LLVM.erase!(g)
    end
    return mod
end

# What a program for Windows does when it starts, before its entry point: its standard streams are put in binary mode. The C library of Windows opens them in text mode, which writes a line feed as a carriage return
# and a line feed, and reads them as one (and an end of file for control-Z): what `println` writes in Julia is the line feed alone, on every system, and so are the files that a program reads and writes.
# (`_setmode(descriptor, _O_BINARY)`, which is 0x8000: of the descriptors 0, 1 and 2.)
function windows_startup_prologue(builder, mod::LLVM.Module)
    i32 = LLVM.IntType(32)
    setmode = haskey(LLVM.functions(mod), "_setmode") ? LLVM.functions(mod)["_setmode"] : LLVM.Function(mod, "_setmode", LLVM.FunctionType(i32, [i32, i32]))
    for descriptor in 0:2
        LLVM.call!(builder, LLVM.function_type(setmode), setmode, LLVM.Value[LLVM.ConstantInt(i32, descriptor), LLVM.ConstantInt(i32, 0x8000)])
    end
    return
end

# (the stack of the main thread is 8 MiB, as it is on Linux and macOS; `advapi32` has the entropy of the system)
function driver_flags(::Target{<:Windows}, small, shared)
    stack = shared ? `` : `-Wl,--stack,8388608`
    return small ? `-ladvapi32 $stack -Wl,-s` : `-ladvapi32 $stack`
end

## WebAssembly (wasm64)

default_features(::WebAssembly) = "+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+exception-handling"

# the code generator for WebAssembly lowers `setjmp` and `longjmp` to its exceptions with these options: they are only for programs of that, so they do not change the others
wasm_code_generator_options() = LLVM.clopts("-wasm-enable-sjlj", "-wasm-use-legacy-eh=false")

# The functions of the C library that the code generator for WebAssembly calls for `setjmp` and `longjmp` (they have to be in an object of their own: the code generator makes the declarations
# of them in the module that has the `setjmp`, and the same names in that module are other functions)
function emit_wasm_runtime_object(cross::Target, path::AbstractString)
    text = "target triple = \"$(cross.triple)\"\n" * sjlj_ir(WebAssembly()) * libc_ir(WebAssembly())
    wasm_code_generator_options()
    write(path, StaticCompiler.emit_object(text, with_llc(cross).static))
    return path
end

cross_toolchain(::WebAssembly, triple, cc, cflags, sysroot) = StaticCompiler.LLDToolchain(:wasm; flags = `--stack-first -z stack-size=4194304 $cflags`)

small_flags(::Target{WebAssembly}) = `--strip-all`

# what follows the link of a program for WebAssembly: the hosts that run it (`node name.mjs`, and `import { run } from "./name.browser.mjs"` for a browser) are written next to the module
function write_wasm_hosts(wasm::AbstractString; signatures = nothing)
    base = endswith(wasm, ".wasm") ? wasm[1:end-5] : wasm
    write(base * ".mjs", wasm_host_source("node"; signatures))
    write(base * ".browser.mjs", wasm_host_source("browser"; signatures))
    return
end

# The host of a program for WebAssembly: the function that has the C library and the system (`wasm_host_core.js`), after the shell of the platform that gives it files, the clock and the streams.
# For a library (`signatures`: see `wasm_signature`), the functions that load it follow, in place of those that run a program.
function wasm_host_source(platform::AbstractString; signatures = nothing)
    part(name) = read(joinpath(@__DIR__, "runtime", name), String)
    parts = [part("wasm_host_$platform.mjs"), part("wasm_host_core.js")]
    if signatures === nothing
        push!(parts, part("wasm_run_$platform.mjs"))
    else
        entries = join(("  $(repr(name)): { args: [$(join(map(repr, args), ", "))], ret: $(repr(ret)) }," for (name, args, ret) in signatures), "\n")
        push!(parts, part("wasm_host_library.js"), "const SIGNATURES = {\n$entries\n};\n", part("wasm_load_$platform.mjs"))
    end
    return join(parts, "\n")
end

# The name in Julia of a type that a function of a library can take or return, which is what the host converts values by. Others are refused: JavaScript would have to know how they are laid out
function wasm_type_name(@nospecialize(T), what::AbstractString)
    T in SLOT_TYPES && return string(nameof(T))
    T === Nothing && what == "return" && return "Nothing"
    is_slot_type(T) && return eltype(T) in SLOT_TYPES ? "Ptr{$(nameof(eltype(T)))}" : "Ptr{Cvoid}"
    throw(ArgumentError("a function of a library for WebAssembly can not $(what == "return" ? "return" : "take") a `$T`: only $(join(SLOT_TYPES, ", ")), pointers, and `nothing` as a result (pass arrays as a pointer and a length)"))
end

# The function that the host calls once when it has loaded a library: what `main` of a program does first
function add_library_initializer!(mod::LLVM.Module)
    LLVM.context!(LLVM.context(mod)) do
        f = LLVM.Function(mod, "__static_init", LLVM.FunctionType(LLVM.VoidType(), LLVM.LLVMType[]))
        LLVM.@dispose builder = LLVM.IRBuilder() begin
            LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(f, "entry")))
            wasm_stack_top_prologue(builder, mod)
            LLVM.ret!(builder)
        end
    end
    return mod
end

# `compile_shlib` for WebAssembly. StaticCompiler has no shared libraries for it: `lld` links a module that has no `main`, and the hosts that load it are written next to it
function compile_wasm_library(args...; target, demangle = true, kwargs...)
    funcs, rest = args[1] isa Function ? ([(args[1], args[2])], args[3:end]) : (collect(args[1]), args[2:end])
    path = length(rest) >= 1 ? String(rest[1]) : pwd()
    name = length(rest) >= 2 ? String(rest[2]) : StaticCompiler.fix_name(first(first(funcs)))
    # (what JavaScript calls them: the names that the symbols of a native library would be, as `demangle` says)
    names = String.(Base.invokelatest(StaticCompiler.compiled_names, funcs; demangle, target = static_target(resolve_target(target))))
    types = library_signatures(funcs; method_table = get(kwargs, :method_table, method_table))
    signatures = [(n, [wasm_type_name(T, "argument") for T in args], wasm_type_name(ret, "return")) for (n, (args, ret)) in zip(names, types)]
    entry = [(library_dispatcher(funcs, types), DISPATCHER_TYPES)]
    return run_front_end(:compile_shlib, entry, path, name; program = true, foreign = true, target, kwargs...) do entry_args, job, kw
        make_wasm_library(entry_args...; signatures, job..., kw...)
    end
end

function make_wasm_library(funcs, path, name; signatures, target::Target{WebAssembly}, small::Bool = false, cflags = ``, kwargs...)
    target = with_llc(target)
    before_link(target)
    mkpath(path)
    hooks = target_hooks(target)
    finalize = mod -> (hooks.llvm_finalize(mod); add_library_initializer!(mod))
    objects = extra_objects(target, path, name)
    try
        StaticCompiler.generate_obj(funcs, path, name; target = target.static, demangle = true, kwargs..., llvm_finalize = finalize)
        object = joinpath(path, "$name.o")
        wasm = joinpath(abspath(path), "$name.wasm")
        exports = ["--export=__static_init", "--export=static_library_call"]
        run(`$(StaticCompiler.lld()) -flavor wasm -mwasm64 --no-entry $exports --export-memory --allow-undefined -o $wasm $object $objects $(target.static.toolchain.flags) $(link_flags(target, small)) $cflags`)
        write_wasm_hosts(wasm; signatures)
        return wasm
    finally
        foreach(o -> rm(o; force = true), objects)
    end
end

function after_renaming!(mod, ::Target{WebAssembly}; prepare)
    wasm_sjlj!(mod)
    define_wasm_streams!(mod)
    define_wasm_stack_top!(mod)
    if prepare
        occursin(r"<\d+ x half>", string(mod)) && throw(ArgumentError("the program has vectors of `Float16`, which the code generator for WebAssembly can not make"))
        prepare_wasm_module!(mod)
    end
end

startup_prologue(::Target{WebAssembly}) = wasm_stack_top_prologue

# The functions of the C library that the host of a program for wasm64 has (src/runtime/wasm_host_core.js): a program that uses another is refused when it is made
host_functions(::WebAssembly) = ["calloc", "malloc", "realloc", "free", "exit", "strlen", "memchr", "memcmp", "memcpy", "memmove", "memset", "write", "fwrite", "fputc", "puts", "printf", "fflush",
                             # files, directories and the environment (Node's `fs`)
                             "__errno_location", "strerror", "open", "close", "fopen", "fdopen", "fclose", "fgetc", "ungetc", "fread", "fseek", "ftell", "stat", "lstat", "access", "mkdir", "rmdir", "unlink",
                             "rename", "chmod", "utimes", "fileno", "ftruncate", "getcwd", "chdir", "realpath", "mkstemp", "mkdtemp", "opendir", "readdir", "closedir",
                             "getenv", "environ_at", "clock_gettime", "getentropy", "nanosleep", "_setjmp",
                             # (the system, the time, strings and sorting)
                             "getpid", "gettimeofday", "time", "gmtime_r", "localtime_r", "setenv", "unsetenv", "gethostname", "sysconf", "symlink", "readlink", "strcmp", "strncmp", "qsort", "bsearch",
                             # (the math library: the functions that Math has, and the error and gamma functions)
                             "asinh", "acosh", "atanh", "exp10", "erf", "erfc", "tgamma", "lgamma", "lgamma_r",
                             # (what the code generator makes of `setjmp` and `longjmp`, with the functions below: these are not imports)
                             "setjmp", "longjmp"]

# `try` of Julia is `sigsetjmp` and `throw` is `siglongjmp` (in the runtime of this package). The code generator for WebAssembly makes `setjmp` and `longjmp` (those names) into exceptions of WebAssembly,
# with these three functions of the C library: `__wasm_setjmp` and `__wasm_setjmp_test` keep which `setjmp` of which call of a function a `jmp_buf` is, and `__wasm_longjmp` throws, with the tag
# that the linker makes (`__c_longjmp`), a pointer to what the `setjmp` that catches it needs: the `jmp_buf` and the value. The `jmp_buf` is `{ ptr id; i32 label; { ptr env; i32 value } }`.
sjlj_ir(::WebAssembly) = """
module asm ".globl __c_longjmp"
module asm ".tagtype __c_longjmp i64"
module asm "__c_longjmp:"
declare void @llvm.wasm.throw(i32, ptr)
define void @__wasm_setjmp(ptr %env, i32 %label, ptr %id) nounwind {
  store ptr %id, ptr %env, align 8
  %lp = getelementptr inbounds i8, ptr %env, i64 8
  store i32 %label, ptr %lp, align 4
  ret void
}
define i32 @__wasm_setjmp_test(ptr %env, ptr %id) nounwind {
  %cur = load ptr, ptr %env, align 8
  %same = icmp eq ptr %cur, %id
  %lp = getelementptr inbounds i8, ptr %env, i64 8
  %label = load i32, ptr %lp, align 4
  %r = select i1 %same, i32 %label, i32 0
  ret i32 %r
}
define void @__wasm_longjmp(ptr %env, i32 %val) noreturn {
  %argp = getelementptr inbounds i8, ptr %env, i64 16
  store ptr %env, ptr %argp, align 8
  %vp = getelementptr inbounds i8, ptr %argp, i64 8
  %zero = icmp eq i32 %val, 0
  %v = select i1 %zero, i32 1, i32 %val
  store i32 %v, ptr %vp, align 4
  call void @llvm.wasm.throw(i32 1, ptr %argp)
  unreachable
}
"""

# the code generator for WebAssembly finds `setjmp` and `longjmp` by these names (and `setjmp` takes the buffer only, and returns twice). macOS has `sigsetjmp`, glibc `__sigsetjmp`, which is what a program made on Linux calls.
function wasm_sjlj!(mod::LLVM.Module)
    ptr, i32 = LLVM.PointerType(), LLVM.IntType(32)
    for name in ("sigsetjmp", "__sigsetjmp")
        haskey(LLVM.functions(mod), name) || continue
        old = LLVM.functions(mod)[name]
        setjmp = haskey(LLVM.functions(mod), "setjmp") ? LLVM.functions(mod)["setjmp"] : LLVM.Function(mod, "setjmp", LLVM.FunctionType(i32, [ptr]))
        push!(LLVM.function_attributes(setjmp), LLVM.EnumAttribute("returns_twice"))
        for use in collect(LLVM.uses(old))
            call = LLVM.user(use)
            call isa LLVM.CallBase || continue
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.before(call))
                replacement = LLVM.call!(builder, LLVM.function_type(setjmp), setjmp, LLVM.Value[first(LLVM.operands(call))]) # (the buffer; the flag for the signal mask is dropped)
                for attr in LLVM.function_attributes(call)
                    push!(LLVM.function_attributes(replacement), attr)
                end
                LLVM.replace_uses!(call, replacement)
                LLVM.erase!(call)
            end
        end
        isempty(collect(LLVM.uses(old))) && LLVM.erase!(old)
    end
    rename_symbol!(mod, "siglongjmp", "longjmp")
    return mod
end

# the standard streams of a program for wasm64 are the numbers of the descriptors (`fwrite` of the host writes to the one that it is given); `__stdoutp` is the name on macOS, `stdout` on Linux
function define_wasm_streams!(mod::LLVM.Module)
    for (name, fd) in ("__stdoutp" => 1, "__stderrp" => 2, "__stdinp" => 0, "stdout" => 1, "stderr" => 2, "stdin" => 0)
        haskey(LLVM.globals(mod), name) || continue
        g = LLVM.globals(mod)[name]
        LLVM.isdeclaration(g) && LLVM.initializer!(g, LLVM.const_inttoptr(LLVM.ConstantInt(LLVM.IntType(64), fd), LLVM.PointerType()))
    end
    return mod
end

# the top of the stack, which the collector reads and `main` stores (`wasm_stack_top_prologue`), is a variable of the module
function define_wasm_stack_top!(mod::LLVM.Module)
    haskey(LLVM.globals(mod), "_static_wasm_stack_top") || return mod
    g = LLVM.globals(mod)["_static_wasm_stack_top"]
    if LLVM.isdeclaration(g)
        LLVM.initializer!(g, LLVM.null(LLVM.PointerType()))
        LLVM.alignment!(g, 8)
    end
    return mod
end

# Calls of C functions that were bound when the program runs (`@ccall_name` is a global that is null until the first call looks the function up, and `@jlplt_name_got` the address of a function that does that) are calls of
# the function that they find: it is the same one every time, and a call through a pointer of WebAssembly has to have the type of the function exactly (the call here is of a function with a varargs type)
function devirtualize_ccall_slots!(mod::LLVM.Module)
    slots = Dict{String,LLVM.Function}()
    for g in LLVM.globals(mod)
        name = LLVM.name(g)
        (startswith(name, "ccall_") || startswith(name, "dynccall_")) || continue
        stored = nothing
        for use in LLVM.uses(g)
            user = LLVM.user(use)
            user isa LLVM.StoreInst || continue
            v = LLVM.operands(user)[1]
            v isa LLVM.Function && (stored = v)
        end
        stored === nothing || (slots[name] = stored)
    end
    isempty(slots) && return 0
    count = 0
    for g in collect(LLVM.globals(mod))
        name = LLVM.name(g)
        function_of = (startswith(name, "ccall_") || startswith(name, "dynccall_")) ? get(slots, name, nothing) :
                      startswith(name, "jlplt_") && endswith(name, "_got") ? get(slots, "ccall_" * name[length("jlplt_")+1:end-length("_got")], nothing) : nothing
        function_of === nothing && continue
        for use in collect(LLVM.uses(g))
            load = LLVM.user(use)
            load isa LLVM.LoadInst || continue
            LLVM.replace_uses!(load, function_of)
            LLVM.erase!(load)
            count += 1
        end
    end
    # (the thunks that look the function up, called directly)
    for f in collect(LLVM.functions(mod))
        name = LLVM.name(f)
        startswith(name, "jlplt_") || continue
        target = get(slots, "ccall_" * name[length("jlplt_")+1:end], nothing)
        target === nothing || LLVM.replace_uses!(f, target)
    end
    # (a call that has the type that was guessed for the pointer, now of the function itself: the type of the function. The pointer is the function, or a phi of it that
    # only the two places that it was found at make. A C function that was declared with no arguments and no result, as a placeholder (what the lookup of a library function does),
    # has the type that its calls have: the same for all of them, or it is left alone)
    site_types = Dict{LLVM.Function,Set{LLVM.FunctionType}}()
    placeholder(F) = (ft = LLVM.function_type(F); !LLVM.isvararg(ft) && isempty(LLVM.parameters(ft)) && LLVM.return_type(ft) == LLVM.VoidType())
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in collect(LLVM.instructions(bb))
            inst isa LLVM.CallInst || continue
            callee = LLVM.called_operand(inst)
            F = nothing
            if callee isa LLVM.Function
                F = callee
            elseif callee isa LLVM.PHIInst
                incoming = [v for (v, _) in LLVM.incoming(callee)]
                !isempty(incoming) && all(==(first(incoming)), incoming) && first(incoming) isa LLVM.Function && (F = first(incoming))
            end
            F === nothing && continue
            args = LLVM.operands(inst)[1:end-1]
            if placeholder(F)
                push!(get!(Set{LLVM.FunctionType}, site_types, F), LLVM.called_type(inst))
                if callee !== F # (the phi: the call as it was, of the function)
                    LLVM.position!(builder, LLVM.before(inst))
                    replacement = LLVM.call!(builder, LLVM.called_type(inst), F, collect(args))
                    LLVM.replace_uses!(inst, replacement)
                    LLVM.erase!(inst)
                end
                continue
            end
            ft = LLVM.function_type(F)
            callee === F && LLVM.called_type(inst) == ft && continue
            (LLVM.isvararg(ft) || length(args) == length(LLVM.parameters(ft))) || continue
            LLVM.position!(builder, LLVM.before(inst))
            replacement = LLVM.call!(builder, ft, F, collect(args))
            LLVM.replace_uses!(inst, replacement)
            LLVM.erase!(inst)
            count += 1
        end
    end
    # (the calls that differ only in `ptr` and `i64` (the same on wasm64: one is the pointer that Julia has as a number, the other that C code has) are of one type)
    flat(t) = t isa LLVM.PointerType ? LLVM.IntType(64) : t
    same_lowering(a, b) = length(LLVM.parameters(a)) == length(LLVM.parameters(b)) && flat(LLVM.return_type(a)) == flat(LLVM.return_type(b)) &&
                          all(flat(x) == flat(y) for (x, y) in zip(LLVM.parameters(a), LLVM.parameters(b)))
    for (F, types) in site_types
        chosen = first(types)
        all(t -> same_lowering(t, chosen), types) || continue
        chosen == LLVM.function_type(F) && continue
        name = LLVM.name(F)
        replacement = LLVM.Function(mod, name * ".typed", chosen)
        LLVM.replace_uses!(F, replacement)
        LLVM.erase!(F)
        LLVM.name!(replacement, name)
        count += 1
    end
    return count
end

# The functions of the string library that are called a lot, in the module, and not imports of the host: a call of the host is a few hundred times as slow as the function (`Dict` of
# strings, `split`, `==` of strings are made of them). `memcpy`, `memmove` and `memset` are the instructions of bulk memory.
libc_ir(::WebAssembly) = """
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
; 128-bit multiplication (what hashes are made of): the low half of the product, and the high half from the partial products of 32-bit halves (a multiplication of `i128` would be a call of this)
define void @__multi3(ptr %ret, i64 %al, i64 %ah, i64 %bl, i64 %bh) nounwind {
  %a0 = and i64 %al, 4294967295
  %a1 = lshr i64 %al, 32
  %b0 = and i64 %bl, 4294967295
  %b1 = lshr i64 %bl, 32
  %p00 = mul i64 %a0, %b0
  %p01 = mul i64 %a0, %b1
  %p10 = mul i64 %a1, %b0
  %p11 = mul i64 %a1, %b1
  %m1 = lshr i64 %p00, 32
  %m2 = and i64 %p01, 4294967295
  %m3 = and i64 %p10, 4294967295
  %m12 = add i64 %m1, %m2
  %mid = add i64 %m12, %m3
  %h1 = lshr i64 %p01, 32
  %h2 = lshr i64 %p10, 32
  %h3 = lshr i64 %mid, 32
  %h12 = add i64 %p11, %h1
  %h23 = add i64 %h2, %h3
  %hi = add i64 %h12, %h23
  %lo = mul i64 %al, %bl
  %c1 = mul i64 %al, %bh
  %c2 = mul i64 %ah, %bl
  %cc = add i64 %c1, %c2
  %hi2 = add i64 %hi, %cc
  store i64 %lo, ptr %ret, align 8
  %hp = getelementptr inbounds i8, ptr %ret, i64 8
  store i64 %hi2, ptr %hp, align 8
  ret void
}
define i64 @strlen(ptr %s) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %c = load i8, ptr %p, align 1
  %next = add i64 %i, 1
  %end = icmp eq i8 %c, 0
  br i1 %end, label %done, label %loop
done:
  ret i64 %i
}
define i32 @memcmp(ptr %a, ptr %b, i64 %n) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %more = icmp ult i64 %i, %n
  br i1 %more, label %body, label %equal
body:
  %pa = getelementptr inbounds i8, ptr %a, i64 %i
  %pb = getelementptr inbounds i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa, align 1
  %cb = load i8, ptr %pb, align 1
  %same = icmp eq i8 %ca, %cb
  br i1 %same, label %cont, label %differ
cont:
  %next = add i64 %i, 1
  br label %loop
differ:
  %za = zext i8 %ca to i32
  %zb = zext i8 %cb to i32
  %d = sub i32 %za, %zb
  ret i32 %d
equal:
  ret i32 0
}
define ptr @memchr(ptr %s, i32 %c, i64 %n) nounwind {
entry:
  %want = trunc i32 %c to i8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %more = icmp ult i64 %i, %n
  br i1 %more, label %body, label %none
body:
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %b = load i8, ptr %p, align 1
  %hit = icmp eq i8 %b, %want
  br i1 %hit, label %found, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
found:
  ret ptr %p
none:
  ret ptr null
}
define ptr @memcpy(ptr %d, ptr %s, i64 %n) nounwind {
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 %n, i1 false)
  ret ptr %d
}
define ptr @memmove(ptr %d, ptr %s, i64 %n) nounwind {
  call void @llvm.memmove.p0.p0.i64(ptr %d, ptr %s, i64 %n, i1 false)
  ret ptr %d
}
define ptr @memset(ptr %d, i32 %c, i64 %n) nounwind {
  %b = trunc i32 %c to i8
  call void @llvm.memset.p0.i64(ptr %d, i8 %b, i64 %n, i1 false)
  ret ptr %d
}
; string comparison, sorting and searching (`qsort` is a shell sort: it is not stable, and calls the comparison through the pointer that it is given)
define i32 @strcmp(ptr %a, ptr %b) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %cont]
  %pa = getelementptr i8, ptr %a, i64 %i
  %pb = getelementptr i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa
  %cb = load i8, ptr %pb
  %differ = icmp ne i8 %ca, %cb
  %end = icmp eq i8 %ca, 0
  %stop = or i1 %differ, %end
  br i1 %stop, label %done, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
done:
  %za = zext i8 %ca to i32
  %zb = zext i8 %cb to i32
  %d = sub i32 %za, %zb
  ret i32 %d
}
define i32 @strncmp(ptr %a, ptr %b, i64 %n) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %cont]
  %out = icmp uge i64 %i, %n
  br i1 %out, label %equal, label %body
body:
  %pa = getelementptr i8, ptr %a, i64 %i
  %pb = getelementptr i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa
  %cb = load i8, ptr %pb
  %differ = icmp ne i8 %ca, %cb
  %end = icmp eq i8 %ca, 0
  %stop = or i1 %differ, %end
  br i1 %stop, label %done, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
equal:
  ret i32 0
done:
  %za = zext i8 %ca to i32
  %zb = zext i8 %cb to i32
  %d = sub i32 %za, %zb
  ret i32 %d
}
define void @qsort(ptr %base, i64 %n, i64 %size, ptr %cmp) nounwind {
entry:
  %small = icmp ult i64 %n, 2
  %empty = icmp eq i64 %size, 0
  %skip = or i1 %small, %empty
  br i1 %skip, label %done, label %start
start:
  %gap0 = lshr i64 %n, 1
  br label %gapcheck
gapcheck:
  %gap = phi i64 [%gap0, %start], [%gapnext, %gapend]
  %gz = icmp eq i64 %gap, 0
  br i1 %gz, label %done, label %iloop
iloop:
  %i = phi i64 [%gap, %gapcheck], [%inext, %iend]
  %idone = icmp uge i64 %i, %n
  br i1 %idone, label %gapend, label %jloop
jloop:
  %j = phi i64 [%i, %iloop], [%jprev, %swapped]
  %jok = icmp uge i64 %j, %gap
  br i1 %jok, label %cmpblk, label %iend
cmpblk:
  %jprev = sub i64 %j, %gap
  %offa = mul i64 %jprev, %size
  %offb = mul i64 %j, %size
  %pa = getelementptr i8, ptr %base, i64 %offa
  %pb = getelementptr i8, ptr %base, i64 %offb
  %c = call i32 %cmp(ptr %pa, ptr %pb)
  %gt = icmp sgt i32 %c, 0
  br i1 %gt, label %sw, label %iend
sw:
  %k = phi i64 [0, %cmpblk], [%knext, %sw]
  %qa = getelementptr i8, ptr %pa, i64 %k
  %qb = getelementptr i8, ptr %pb, i64 %k
  %va = load i8, ptr %qa
  %vb = load i8, ptr %qb
  store i8 %vb, ptr %qa
  store i8 %va, ptr %qb
  %knext = add i64 %k, 1
  %kd = icmp eq i64 %knext, %size
  br i1 %kd, label %swapped, label %sw
swapped:
  br label %jloop
iend:
  %inext = add i64 %i, 1
  br label %iloop
gapend:
  %gapnext = lshr i64 %gap, 1
  br label %gapcheck
done:
  ret void
}
define ptr @bsearch(ptr %key, ptr %base, i64 %n, i64 %size, ptr %cmp) nounwind {
entry:
  br label %loop
loop:
  %lo = phi i64 [0, %entry], [%lo2, %step]
  %hi = phi i64 [%n, %entry], [%hi2, %step]
  %more = icmp ult i64 %lo, %hi
  br i1 %more, label %probe, label %missing
probe:
  %span = sub i64 %hi, %lo
  %half = lshr i64 %span, 1
  %mid = add i64 %lo, %half
  %off = mul i64 %mid, %size
  %p = getelementptr i8, ptr %base, i64 %off
  %c = call i32 %cmp(ptr %key, ptr %p)
  %found = icmp eq i32 %c, 0
  br i1 %found, label %hit, label %step
step:
  %less = icmp slt i32 %c, 0
  %midnext = add i64 %mid, 1
  %hi2 = select i1 %less, i64 %mid, i64 %hi
  %lo2 = select i1 %less, i64 %lo, i64 %midnext
  br label %loop
hit:
  ret ptr %p
missing:
  ret ptr null
}
"""

# the functions that the module imports that the host of wasm64 does not have
function wasm_missing_imports(mod::LLVM.Module)
    names = String[LLVM.name(f) for f in LLVM.functions(mod) if LLVM.isdeclaration(f) && !startswith(LLVM.name(f), "llvm.") && !isempty(collect(LLVM.uses(f)))]
    return sort!((host = host_functions(WebAssembly()); filter(n -> !(n in host) && !startswith(n, JS_IMPORT_PREFIX), names))) # (the page gives those of `@jsimport`)
end
### The collector on WebAssembly: roots


# The collector looks for what is in use on the stack of the machine, between the stack pointer and the base. A program for WebAssembly keeps values in locals, which are not in memory, so a
# pointer that a function holds only in a local, while a call that collects runs, would not be seen, and what it points to would be freed. So before each call that can reach a collection every
# pointer that is in use after the call is stored to a slot of the frame (a `volatile` store, which nothing removes: the slots are allocas, which stay in memory, and are on the stack that is looked at).
# The calls that can not reach a collection are not given any: a call graph says which can (the callers of the collector, and the calls of a function that is not known). Only pointers are
# stored (not integers), and not those of the stack or of the data of the program (it is looked at, as the roots).
function spill_gc_roots!(mod::LLVM.Module)
    collectors = [f for f in LLVM.functions(mod) if !LLVM.isdeclaration(f) && startswith(LLVM.name(f), "julia_collect_")]
    isempty(collectors) && return (calls = 0, stores = 0)
    defined = [f for f in LLVM.functions(mod) if !LLVM.isdeclaration(f)]
    skip(f) = startswith(LLVM.name(f), "__wasm_") || f in collectors
    # the functions that can reach a collection
    calls_in = Dict{Ptr{Cvoid},Vector{LLVM.Function}}()   # callee => callers
    allocating = Set{Ptr{Cvoid}}(Ptr{Cvoid}(f.ref) for f in collectors)
    queue = LLVM.Function[]
    for f in defined, bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        inst isa LLVM.CallInst || continue
        callee = LLVM.called_operand(inst)
        if callee isa LLVM.Function
            startswith(LLVM.name(callee), "llvm.") && continue
            push!(get!(Vector{LLVM.Function}, calls_in, Ptr{Cvoid}(callee.ref)), f)
        elseif !(callee isa LLVM.InlineAsm)
            Ptr{Cvoid}(f.ref) in allocating || (push!(allocating, Ptr{Cvoid}(f.ref)); push!(queue, f)) # (a call of a function that is not known)
        end
    end
    append!(queue, collectors)
    while !isempty(queue)
        callee = pop!(queue)
        for caller in get(calls_in, Ptr{Cvoid}(callee.ref), LLVM.Function[])
            Ptr{Cvoid}(caller.ref) in allocating && continue
            push!(allocating, Ptr{Cvoid}(caller.ref)); push!(queue, caller)
        end
    end
    total_calls = total_stores = 0
    for f in defined
        skip(f) && continue
        c, s = spill_function_roots!(f, allocating)
        total_calls += c; total_stores += s
    end
    return (calls = total_calls, stores = total_stores)
end

# whether a value is a pointer that can be one into the heap: not the address of something of the stack or of a global
function heap_pointer_candidate(v::LLVM.Value)
    LLVM.value_type(v) isa LLVM.PointerType || return false
    v isa LLVM.Constant && return false
    while true
        v isa LLVM.AllocaInst && return false
        v isa LLVM.Constant && return false
        if v isa LLVM.GetElementPtrInst || v isa LLVM.BitCastInst || v isa LLVM.AddrSpaceCastInst
            v = LLVM.operands(v)[1]
            continue
        end
        return true
    end
end

function spill_function_roots!(f::LLVM.Function, allocating::Set{Ptr{Cvoid}})
    blocks = collect(LLVM.blocks(f))
    index = Dict{Ptr{Cvoid},Int}(Ptr{Cvoid}(bb.ref) => i for (i, bb) in enumerate(blocks))
    key(v) = Ptr{Cvoid}(v.ref)
    # the calls to spill at
    sites = Tuple{Int,Int,LLVM.CallInst}[]       # (block, position in it, the call)
    insts = [collect(LLVM.instructions(bb)) for bb in blocks]
    for (b, list) in enumerate(insts), (k, inst) in enumerate(list)
        inst isa LLVM.CallInst || continue
        callee = LLVM.called_operand(inst)
        if callee isa LLVM.Function
            startswith(LLVM.name(callee), "llvm.") && continue
            key(callee) in allocating || continue
        elseif callee isa LLVM.InlineAsm
            continue
        end
        push!(sites, (b, k, inst))
    end
    isempty(sites) && return (0, 0)
    # liveness of the pointers: what each block defines and uses, and what is alive at its end
    n = length(blocks)
    candidate = Dict{Ptr{Cvoid},Bool}()
    is_candidate(v) = get!(() -> heap_pointer_candidate(v), candidate, key(v))
    defs = [Set{Ptr{Cvoid}}() for _ in 1:n]
    gen = [Set{Ptr{Cvoid}}() for _ in 1:n]
    edge = [Set{Ptr{Cvoid}}() for _ in 1:n]      # what the phis of the successors take from the block
    values = Dict{Ptr{Cvoid},LLVM.Value}()
    for p in LLVM.parameters(f)
        values[key(p)] = p
    end
    for (b, list) in enumerate(insts), inst in list
        push!(defs[b], key(inst)); values[key(inst)] = inst
    end
    for (b, list) in enumerate(insts), inst in list
        if inst isa LLVM.PHIInst
            for (v, from) in LLVM.incoming(inst)
                (v isa LLVM.Argument || v isa LLVM.Instruction) && is_candidate(v) && (push!(edge[index[key(from)]], key(v)); values[key(v)] = v)
            end
        else
            for v in LLVM.operands(inst)
                (v isa LLVM.Argument || v isa LLVM.Instruction) || continue
                is_candidate(v) || continue
                values[key(v)] = v
                key(v) in defs[b] || push!(gen[b], key(v))
            end
        end
    end
    succ = [Int[index[key(s)] for s in LLVM.successors(bb)] for bb in blocks]
    live_in = [Set{Ptr{Cvoid}}() for _ in 1:n]
    live_out = [Set{Ptr{Cvoid}}() for _ in 1:n]
    changed = true
    while changed
        changed = false
        for b in n:-1:1
            out = copy(edge[b])
            for s in succ[b]
                union!(out, live_in[s])
            end
            inn = union(gen[b], setdiff(out, defs[b]))
            if length(out) != length(live_out[b]) || length(inn) != length(live_in[b])
                changed = true
            end
            live_out[b] = out; live_in[b] = inn
        end
    end
    # the slots, and the stores
    entry = first(blocks)
    slots = Dict{Ptr{Cvoid},LLVM.AllocaInst}()
    stores = 0
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        for (b, k, call) in sites
            list = insts[b]
            live = copy(live_out[b])
            defined_from = Set{Ptr{Cvoid}}(key(i) for i in list[k:end])
            for inst in list[k+1:end]
                inst isa LLVM.PHIInst && continue
                for v in LLVM.operands(inst)
                    (v isa LLVM.Argument || v isa LLVM.Instruction) && is_candidate(v) && push!(live, key(v))
                end
            end
            for id in live
                id in defined_from && continue
                v = values[id]
                slot = get!(slots, id) do
                    LLVM.position!(builder, LLVM.before(first(LLVM.instructions(entry))))
                    LLVM.alloca!(builder, LLVM.PointerType(), "root")
                end
                LLVM.position!(builder, LLVM.before(call))
                st = LLVM.store!(builder, v, slot)
                LLVM.volatile!(st, true)
                stores += 1
            end
        end
    end
    return (length(sites), stores)
end

# what is done to the module of a program for wasm64 before its code is made
function prepare_wasm_module!(mod::LLVM.Module)
    devirtualize_ccall_slots!(mod)
    spilled = haskey(ENV, "STATIC_RUNTIME_WASM_NO_SPILL") ? (calls = 0, stores = 0) : spill_gc_roots!(mod) # (the switch is for measuring what the stores cost: a program that has the collector and no stores is not safe)
    haskey(ENV, "STATIC_RUNTIME_TRACE") && spilled.calls > 0 && println(stderr, "[static-runtime] roots of the collector: ", spilled.stores, " stores before ", spilled.calls, " calls")
    # (the code generator for WebAssembly looks at the features of each function, and not only at those of the target machine: `setjmp` needs exception handling)
    for f in LLVM.functions(mod)
        LLVM.isdeclaration(f) && continue
        push!(LLVM.function_attributes(f), LLVM.StringAttribute("target-features", default_features(WebAssembly())))
    end
    missing_imports = wasm_missing_imports(mod)
    if !isempty(missing_imports) && haskey(ENV, "STATIC_RUNTIME_CROSS_WHY") # (`STATIC_RUNTIME_CROSS_WHY=1`: what in the program uses what the host does not have)
        function callers(f, depth)
            names = String[]
            for u in LLVM.uses(f)
                inst = LLVM.user(u)
                inst isa LLVM.Instruction || continue
                parent = LLVM.parent(LLVM.parent(inst))
                push!(names, LLVM.name(parent))
                depth > 1 && append!(names, callers(parent, depth - 1))
            end
            return unique!(names)
        end
        for n in missing_imports
            println("[static] ", n, " is called from ", join(first(callers(LLVM.functions(mod)[n], 3), 12), ", "))
        end
    end
    isempty(missing_imports) || throw(ArgumentError(string("the program uses ", join(("`$n`" for n in missing_imports), ", "), ", which the host of a program for WebAssembly does not have (`STATIC_RUNTIME_CROSS_WHY=1` says where they are called from; the host is src/runtime/wasm_host_core.js)")))
    return mod
end

# what the program does first in `main` on WebAssembly, if it has a collector: the collector looks at the stack from where it is to where it was when the program started, which is the top of the stack of the module
function wasm_stack_top_prologue(builder, mod::LLVM.Module)
    haskey(LLVM.globals(mod), "_static_wasm_stack_top") || return
    stacksave = haskey(LLVM.functions(mod), "llvm.stacksave.p0") ? LLVM.functions(mod)["llvm.stacksave.p0"] :
                LLVM.Function(mod, "llvm.stacksave.p0", LLVM.FunctionType(LLVM.PointerType(), LLVM.LLVMType[]))
    sp = LLVM.call!(builder, LLVM.function_type(stacksave), stacksave)
    LLVM.alignment!(LLVM.store!(builder, sp, LLVM.globals(mod)["_static_wasm_stack_top"]), 8)
    return
end

extra_objects(target::Target{WebAssembly}, path, filename) = [emit_wasm_runtime_object(target, joinpath(path, "$filename.runtime.$(target.triple).o"))]

before_link(::Target{WebAssembly}) = wasm_code_generator_options()

after_link(::Target{WebAssembly}, exe) = write_wasm_hosts(exe)
