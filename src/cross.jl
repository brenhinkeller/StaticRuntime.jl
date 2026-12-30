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
# The target is a triple (`target = "x86_64-apple-macosx11.0.0"`), or a `CrossTarget` made by `cross_target`,
# which also says how the code is made and linked: it has StaticCompiler's `StaticTarget`, with a `Retarget`
# (the triple, the CPU and the features of the target, and the `llc` where Julia's LLVM has not its code generator) and the toolchain that links it.
# A target that is the architecture and the system of the host is the host's (`HostTarget`).
#
# The file goes from what is the same for any target to what is for one system. What differs between systems is a method for each (on `Target{MacOS}` and so on, or on the `System` before there is a target), so that
# everything that a system needs is in its own section, and a new system is the methods that it needs:
#   `cross_target`         making a target
#   `Targets`              the types, and how a triple or a `StaticTarget` becomes one
#   `The code generator`   `llc`, the toolchain, the flags of the link, and the programs and objects that are made (`make_executable`, `make_object`)
#   `The IR for the target` what is done to the module of any target (`finalize_module!`, the hooks), and the names of the C library of the systems
#   `macOS and Linux`, `Windows`   the methods of each system, with the code that only it has (those of WebAssembly are in `wasm.jl`)


"""
    cross_target(triple; cpu = "generic", features = "", llc = nothing, cc = nothing, cflags = ``, sysroot = nothing)

A `CrossTarget` (a retargeted `StaticTarget` of StaticCompiler, with the toolchain that links it, 
and the system and the architecture that the methods that differ between targets choose by) 
for [`compile_executable`](@ref) (e.g., `target = cross_target("x86_64-apple-macosx11.0.0")`, or just the triple). 

The machine code is made by Julia's LLVM if it has the code generator for the triple (the host's architecture and WebAssembly); 
else by `llc`, which must be of a version compatible with Julia's LLVM (same major LLVM version).
If `llc` is not given, the one in the environment variable `STATIC_RUNTIME_CROSS_LLC`, 
and the one next to the `clang` in `STATIC_RUNTIME_CROSS_CLANG`, are tried. 

`cc` is the `clang` that links a binary if not using `llc` (the one of `Clang_jll`, or the system's, by default), 
and `cflags` are added to its command.

The `sysroot` specifies the root of the system's headers and libraries:
for macOS, the SDK of `xcrun` is the default; 
for Linux, the default (`sysroot = :glibc`) uses the glibc of the platform that `StaticCompiler.glibc_sysroot` fetches, from `Glibc_jll`.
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
    # (a program for cosmopolitan is always another system than the host's: it is linked statically with a C library of its own, and finds none of what the host has)
    foreign = !is_host(triple) || system <: Linux{:cosmo}
    return CrossTarget{system}(static, triple, arch, foreign)
end
Target(target::Target) = target

# the system of the target, with what its `StaticTarget` says of it: the C library of a program for Windows is that of its toolchain
resolve_system(system::System, static::StaticCompiler.StaticTarget) = system
resolve_system(::Windows, static::StaticCompiler.StaticTarget) = Windows{windows_crt(static)}()
resolve_system(::Linux, static::StaticCompiler.StaticTarget) = static.toolchain isa StaticCompiler.CosmopolitanToolchain ? Linux{:cosmo}() : Linux{:glibc}()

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
    isnothing(target.static.toolchain) || return target
    toolchain = host_toolchain(host_system(), target)
    toolchain === nothing && return target # (the default of StaticCompiler: a C compiler)
    return with_static(target, StaticCompiler.StaticTarget(target.static; toolchain))
end

# How the host's own programs are linked when nothing says so: by `lld` (which Julia's `LLD_jll` has) wherever there is a C library to link with, so that the C compiler of `Clang_jll` (a large download) is not needed.
# `nothing` is the default of StaticCompiler (the C compiler).
host_toolchain(::System, target) = nothing
function host_toolchain(::Windows, target)
    toolchain = cross_toolchain(system_of(target), target.triple, nothing, ``, nothing)
    return toolchain isa StaticCompiler.LLDToolchain ? toolchain : nothing # (a triple that has no toolchain: it is as it is)
end
# Linux with glibc: the C library of the system if it has the start files (the glibc that the program runs with), and else the one of the `Glibc_jll` artifact (where the extension of StaticCompiler is loaded)
function host_toolchain(::Linux{:glibc}, target)
    startfiles = ("lib", "usr/lib", "lib64", "usr/lib64", "usr/lib/$(host_arch())-linux-gnu", "lib/$(host_arch())-linux-gnu")
    any(d -> isfile(joinpath("/", d, "crt1.o")), startfiles) && return StaticCompiler.LLDToolchain(:gnu; sysroot = "/")
    hasmethod(StaticCompiler.glibc_sysroot, Tuple{StaticCompiler.StaticTarget}) ? StaticCompiler.LLDToolchain(:gnu) : nothing # (`with_default_sysroot` gives it the artifact)
end
# macOS: the `clang` of the system, as the programs for macOS are linked on a Mac (Apple's linker and the SDK of Xcode); without one, `lld` with the SDK that is found
function host_toolchain(::MacOS, target)
    Sys.which("clang") !== nothing && return StaticCompiler.CCToolchain(`clang`)
    return Sys.which("xcrun") !== nothing ? StaticCompiler.LLDToolchain(:darwin) : nothing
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

# The `opt` that is next to the `llc` of a target that Julia's LLVM has no code generator for, with the pipeline that the optimizer of the program runs (see `inline_internal_functions!`), for the target's objects: it
# optimizes the IR for the CPU of the target, as the vectorizer of Julia's LLVM is not told what the CPU has (with `cpu = "skylake-avx512"`, vectors of 4 or 8 numbers where the generic CPU has 2). Without one, the
# optimizer is told the host's generic machine (`optimizer_machine`). `llvm` says whether the program is optimized by LLVM, and `level` which pipeline (`:O2` or `:O3`).
function with_external_optimizer(target::Target, llvm::Bool, level::Symbol)
    (llvm && !julia_llvm_has(target.triple) && isnothing(target.static.opt)) || return target
    llc = try
        isnothing(target.static.llc) ? discover_llc(target.triple) : target.static.llc # (not `something`: the `llc` that is given is not looked for)
    catch e
        e isa ArgumentError || rethrow() # (none: the optimizer is told the generic machine)
        return target
    end
    # (the `opt` is the one beside the program that the `llc` command starts with: a wrapper (`arch -x86_64 llc`) has none beside it, and the target is as it was)
    program = Sys.which(first(llc.exec))
    program === nothing && return target
    opt = Sys.which(joinpath(dirname(program), "opt")) # (`opt.exe` on Windows)
    opt === nothing && return target
    # (the thresholds that the optimizer of the program is run with, as LLVM's own are not those that made the programs fast)
    cmd = `$opt -passes=$(level === :O3 ? "default<O3>" : "default<O2>") -slp-threshold=1000000 -unroll-threshold=300`
    return with_static(target, StaticCompiler.StaticTarget(target.static; opt = cmd))
end

# a target without the `opt` that it has: for the IR and for what a C compiler makes into code, which it does not optimize
function without_external_optimizer(target::Target)
    isnothing(target.static.opt) && return target
    return with_static(target, StaticCompiler.StaticTarget(target.static; opt = nothing))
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
function executable_kwargs(@nospecialize(args), kwargs::NamedTuple, target::Target)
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

after_link(::Target, exe; optimize::Bool = false) = nothing

link_failed(::Target, err) = nothing

# A program for another target than the host's, as IR or as an object, not linked (`output = :llvmir` or `:object`): the code is made as for an executable, with the entry point's `main`, and written next to it as
# `filenamebase.<triple>.ll` or `.o`
function make_object(f::Function, types, path::String, filenamebase::String; target::Target, output::Symbol, small::Bool = false, optimize::Bool = false, demangle = true, also_expose = Tuple{Function, Tuple{DataType}}[], llvm_postprocess=nothing, kwargs...)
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

# `lld` and the system's `clang` link objects and cannot read the LLVM IR of Julia's LLVM (which is newer than the system's), so a program that is made through IR (`llvm_to_clang = true`) is linked by the C compiler of `Clang_jll`,
# with the builtins of the program in it (see `host_own_target`: where the host's toolchain is the one that it gives, and not one that was given)
# (`==` of toolchains is `===`, which tells two that are made alike apart where they have a vector: the fields are compared)
same_toolchain(a, b) = typeof(a) === typeof(b) && all(f -> getfield(a, f) == getfield(b, f), fieldnames(typeof(a)))
function ir_target(target::HostTarget)
    tc = target.static.toolchain
    host = host_toolchain(host_system(), target)
    (isnothing(tc) || same_toolchain(tc, host)) || return target # (nothing: the host's, which is given when the program is linked; not one that was given: its sysroot and libraries are the user's)
    return with_static(target, StaticCompiler.StaticTarget(target.static; toolchain = StaticCompiler.CCToolchain(StaticCompiler.clang(); builtins = host isa StaticCompiler.LLDToolchain)))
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
function make_executable(@nospecialize(args...); target::Target, small::Bool = false, optimize::Bool = false, cflags = ``, output::Symbol = :executable, kwargs...)
    before_link(target)
    # (the code generator is only needed where the program is made into objects here: not where the IR goes to a C compiler)
    ir = get(kwargs, :llvm_to_clang, StaticCompiler.needs_ir(target.static))
    ir || (target = with_llc(target))
    path = length(args) >= 3 ? args[3] : pwd()
    name = length(args) >= 4 ? args[4] : StaticCompiler.fix_name(args[1])
    filename = String(get(kwargs, :filename, name))
    target = with_default_sysroot(target)
    mkpath(path) # (the objects that the target has of its own are written before the compilation makes the directory)
    objects = extra_objects(target, path, filename)
    try
        kw = merge(target_hooks(target), executable_kwargs(args, NamedTuple(kwargs), target))
        exe = try
            StaticCompiler.compile_executable(args...; kw..., target = target.static, cflags = `$(link_flags(target, small)) $cflags $objects`)
        catch err
            link_failed(target, err)
            rethrow()
        end
        after_link(target, exe; optimize)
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
function library_hooks(target::Target)
    hooks = target_hooks(target)
    haskey(hooks, :llvm_finalize) ? (; llvm_finalize = hooks.llvm_finalize) : (;)
end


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
renames(::System) = Pair{String, String}[]
unavailable(::System) = String[]

# the host's own system and architecture, and what a package that chose by the host's system when it was compiled has chosen: flags of `mmap` are Julia's
host_flags() = ["mmap"]

function rename_system_symbols!(mod::LLVM.Module, system::System)
    for (from, to) in renames(system)
        rename_symbol!(mod, from, to)
    end
    wrong = unavailable(system)
    # (a declaration that nothing calls is no use of the function: the module can have those of code that was not kept, and they are not linked)
    # (what the program defines itself is not one that the system has to: see `WINDOWS_LOADER_IR`)
    function used(w)
        v = named_value(mod, w)
        v !== nothing && (!(v isa LLVM.Function) || LLVM.isdeclaration(v)) && !isempty(collect(LLVM.uses(v)))
    end
    found = String[w for w in wrong if used(w)]
    system_symbol(system) == system_symbol(host_system()) || append!(found, String[w for w in host_flags() if used(w)]) # (what the host's packages chose for the host's system is right for the host's system)
    isempty(found) || throw(ArgumentError(string("the program uses ", join(("`$w`" for w in found), ", "), ", which a program for ", system_symbol(system), " does not have, or has other arguments for (the code of the host's system, chosen when a package was compiled)")))
    return mod
end

## macOS and Linux

# What the C libraries of the systems call the same: the standard streams that StaticTools has as globals (it chooses by the host's system when it is compiled), and `sigsetjmp` (glibc has it as a macro of
# `__sigsetjmp`). And what the program may not have for a system that is not the host's: what only the host's system has (the code of this package for it is chosen by the target, so
# these are from what is not: packages that choose by the host's system, as `Mmap` does with the flags of `mmap`, which are Julia's).
# (both directions: the code is made on the host, and the names are those of the host's system, which is Linux on a Linux host, and macOS on a Mac, whichever the target is)
renames(::Linux) = ["__stdoutp" => "stdout", "__stderrp" => "stderr", "__stdinp" => "stdin", "sigsetjmp" => "__sigsetjmp"]
# (cosmopolitan has `sigsetjmp` as a function, as macOS does: glibc has the macro of `__sigsetjmp`)
renames(::Linux{:cosmo}) = ["__stdoutp" => "stdout", "__stderrp" => "stderr", "__stdinp" => "stdin", "__sigsetjmp" => "sigsetjmp"]
# (the heap and the loader of libraries give up the processor with `sched_yield` while they wait for a lock: Windows has `SwitchToThread` for that, with the same arguments and result)
renames(::Windows) = ["sched_yield" => "SwitchToThread"]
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
small_flags(::Target{<:Linux}) = `-s`

# (the math library: its functions, which Julia code calls by name, are in `libm`, which is not linked by default, as it is on macOS)
driver_flags(::Target{<:Linux}, small, shared) = small ? `-lm -ldl -Wl,-s` : `-lm -ldl`
# (clang does not find out which linker it has, and so gives it the version of the system with the option that is the old one, `-macosx_version_min`, which the linker of recent versions says has been
# renamed, once for each program that is made. With the version of the linker said, it gives the new one, `-platform_version`, which linkers have understood since Xcode 11 (version 520))
driver_flags(::Target{MacOS}, small, shared) = small ? `-mlinker-version=900 -Wl,-x -Wl,-no_data_const` : `-mlinker-version=900`

function link_failed(target::Target{<:Linux}, err::ProcessFailedException)
    tc = StaticCompiler.toolchain(target.static)
    tc isa StaticCompiler.LLDToolchain && warn_glibc_too_old(tc)
end

## Cosmopolitan

# A program that runs on every system of an architecture: linked statically with the C library of cosmopolitan (which has the numbers and layouts of Linux, and does what the host system needs of them when it runs: see `Linux{:cosmo}`), by the
# tools of a `cosmocc` distribution (StaticCompiler's `CosmopolitanToolchain`). The program for each architecture is made as any program for a Linux target is, and the two are merged into one file by `apelink`: the code for each architecture
# is made by a compilation of its own, as what a program is made for (`program_arch()`) decides what inference reads.

"""
    cosmopolitan_targets(; cosmocc = nothing, archs = ("x86_64", "aarch64"), llc = Dict(), flags = ``) -> Vector{Target}
    cosmopolitan_target(arch; cosmocc = nothing, llc = Dict(), flags = ``) -> Target

The targets of a cross-platform Cosmopolitan executable ("actually portable executable") 
that may run on Linux, macOS, Windows and the BSDs; 
one target for each of the architectures `archs`, for [`compile_executable`](@ref), 
when requrested by `target = cosmopolitan_targets()`, or `target = :cosmopolitan`. 

The binary is compiled once for each architecture, 
and linked with the C library of [cosmopolitan](https://justine.lol/cosmopolitan/) by the tools of a `cosmocc` distribution.

The `cosmocc` keyword argument specifies the path to the cosmocc directory, 
by default the one that `StaticCompiler.cosmocc_dir` finds 
(`COSMOCC`, or `cosmocc` on the `PATH`, or else a LazyArtifact).

The optional `flags` are flags of `cosmocc`, parsed by `StaticCompiler.cosmocc_flags` and applied where relevant
(for example, ``flags = `-mtiny -s` `` makes a program about half the size).

Where Julia's LLVM does not have a code generator for a (non-host) architecture, 
`llc` should be used to provide an `llc` of a compatible LLVM version, 
as `llc = Dict("x86_64" => `/path/to/llc`)`, or via environment variable `STATIC_RUNTIME_CROSS_LLC` (as for [`cross_target`](@ref)).
This `llc` must be of the same major LLVM version as Julia's LLVM.
"""
function cosmopolitan_targets(; cosmocc = nothing, archs = StaticCompiler.COSMOPOLITAN_ARCHS, llc = Dict(), flags = ``)
    toolchain = StaticCompiler.CosmopolitanToolchain(StaticCompiler.cosmocc_dir(cosmocc); flags)
    # (the code is the host's, made for its generic CPU, and retargeted: see `generic_host_target`)
    return [Target(static) for static in StaticCompiler.cosmopolitan_static_targets(toolchain, archs; llc, retarget = generic_host_target())]
end
cosmopolitan_target(arch::AbstractString; kwargs...) = only(cosmopolitan_targets(; archs = (arch,), kwargs...))

# whether a target is of cosmopolitan
is_cosmopolitan(::Target{<:Linux{:cosmo}}) = true
is_cosmopolitan(::Any) = false

# The targets that `compile_executable` makes the executable of, one file for them all, or `nothing` if the target is not for cosmopolitan: `:cosmopolitan`, one target of it, or a vector of them
resolve_cosmopolitan(target::Symbol) = target === :cosmopolitan ? cosmopolitan_targets() : nothing
resolve_cosmopolitan(target::Target) = is_cosmopolitan(target) ? [target] : nothing
function resolve_cosmopolitan(targets::Union{AbstractVector, Tuple})
    all(is_cosmopolitan, targets) && !isempty(targets) && return collect(targets)
    throw(ArgumentError("several targets are given for the executable of cosmopolitan, which is one file for the architectures of all of them: they are made by `cosmopolitan_targets()` or `cosmopolitan_target(arch)`"))
end
resolve_cosmopolitan(target) = nothing

# (a vector of targets, and `:cosmopolitan`, are what `compile_executable` is given for the executable of cosmopolitan, and are looked at there: for anything else they are refused. See also `check_options`, which says which function it is)
const COSMOPOLITAN_ONLY = "a cosmopolitan target is for `compile_executable`, which makes the program of each architecture and merges them into one file: a library, or the code of a program, is not made for it"
resolve_target(::Union{AbstractVector, Tuple}) = throw(ArgumentError(COSMOPOLITAN_ONLY))
function resolve_target(target::Symbol)
    target === :cosmopolitan && throw(ArgumentError(COSMOPOLITAN_ONLY))
    throw(ArgumentError("`target` is a triple, a `cross_target`, `cosmopolitan_targets()` or a `StaticTarget`, not `$(repr(target))`"))
end

# What the code of cosmopolitan may not do is in `StaticCompiler.cosmopolitan_static_target` (on AArch64 the registers `x18` and `x28` are not used by the program) and `StaticCompiler.cosmopolitan_finalize` (on x86-64
# there is no red zone, which is an attribute of each function: the hook is the module's when it is complete)
function after_renaming!(mod, target::Target{<:Linux{:cosmo}}; prepare)
    StaticCompiler.cosmopolitan_finalize(target.static.toolchain, String(target.arch))(mod)
    nothing
end

# What `small = true` is for cosmopolitan: no symbol table in the executable (`-s` of `cosmocc`, which `apelink` does: the linker's own `-s` leaves `fixupobj` with no symbols, and fails), and the tiny libraries (`-mtiny`: about half the size)
# unless a mode of the libraries was chosen. It is the toolchain's, which all the targets share
function small_cosmopolitan(static::StaticCompiler.StaticTarget)
    tc = static.toolchain
    flags = StaticCompiler.CosmoccFlags(tc.flags; strip = true, mode = tc.flags.mode === :default ? :tiny : tc.flags.mode)
    return StaticCompiler.StaticTarget(static; toolchain = StaticCompiler.CosmopolitanToolchain(tc.root, flags))
end
small_flags(::Target{<:Linux{:cosmo}}) = ``

# the executable of all the architectures: each program as `compile_executable` makes it for its target, merged (what StaticCompiler does for any program: see `generate_cosmopolitan`)
function make_cosmopolitan(targets, options::CompilationOptions, @nospecialize(args...); output::Symbol = :executable, kwargs...)
    output === :executable || throw(ArgumentError("a cosmopolitan target makes executables (`output = :executable`), not `$(repr(output))`"))
    statics = StaticCompiler.StaticTarget[options.small ? small_cosmopolitan(t.static) : t.static for t in targets]
    return StaticCompiler.generate_cosmopolitan(statics) do static
        compile_program(CompilationOptions(options; target = Target(static)), args...; output, kwargs...)
    end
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

function after_renaming!(mod, target::Target{<:Windows}; prepare)
    define_windows_streams!(mod, system_of(target))
    windows_exit_directly!(mod)
end

# A program for Windows that has threads ends `main` with `ExitProcess`, after the streams are flushed, and not by returning to the C library, which ends the process once it has run its own exit: that waits for a
# thread that is in a read of a pipe, where the system holds the thread (and so the process) until the read has returned. The functions that the program registers with `atexit` are run by the C library when it exits, so
# a program that has any (it declares `atexit`) is left as it is, and so is one that has no threads.
function windows_exit_directly!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    defined(name) = haskey(fns, name) && !LLVM.isdeclaration(fns[name])
    defined("main") && defined("static_thread_spawn") && !haskey(fns, "atexit") || return nothing
    inner = fns["main"]
    LLVM.name!(inner, "static_program_main")
    LLVM.linkage!(inner, LLVM.API.LLVMInternalLinkage)
    i32, ptr = LLVM.IntType(32), LLVM.PointerType()
    flush = haskey(fns, "fflush") ? fns["fflush"] : LLVM.Function(mod, "fflush", LLVM.FunctionType(i32, [ptr]))
    exit = haskey(fns, "ExitProcess") ? fns["ExitProcess"] : LLVM.Function(mod, "ExitProcess", LLVM.FunctionType(LLVM.VoidType(), [i32]))
    push!(LLVM.function_attributes(exit), LLVM.EnumAttribute("noreturn"))
    main = LLVM.Function(mod, "main", LLVM.FunctionType(i32, [i32, ptr]))
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(main, "entry")))
        result = LLVM.call!(builder, LLVM.function_type(inner), inner, LLVM.Value[LLVM.parameters(main)...])
        LLVM.call!(builder, LLVM.function_type(flush), flush, LLVM.Value[LLVM.null(ptr)]) # (every stream that was written to)
        LLVM.call!(builder, LLVM.function_type(exit), exit, LLVM.Value[result])
        LLVM.unreachable!(builder)
    end
    return nothing
end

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
extra_libc_definitions(::Windows) = Dict{String, String}()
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
    intrinsics = Dict{String, LLVM.Function}()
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
