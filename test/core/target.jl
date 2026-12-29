# Cross-compilation infrastructure, stopping short of any full compilation (see test/cross instead)

using Glibc_jll, Pkg # (the extension of StaticCompiler that fetches the glibc of a Linux target, for any host: `sysroot = :glibc`)

# `output = :llvmir` and `:object` are for any target, the host's own too (and none: the default), where there is no other system to be made for
# the replacement of `f` that a program for the triple is given
replacement(f, triple; replace_libs = false) = StaticRuntime.target_replacement(StaticRuntime.REGISTRY.replacements, StaticRuntime.cross_target(triple), replace_libs, f)

@testset "Output for the host's own target" begin
    # (what is made for a target that is not the host's has no vectors that only the host's CPU has, as the scalable ones of SVE)
    generic = StaticRuntime.generic_host_target()
    @test generic.machine.cpu == "generic" && StaticRuntime.StaticCompiler.target_triple(generic) == StaticRuntime.default_target().triple
    main = StaticRuntime.make_main(() -> (println("hello"); 0))
    types = (Int, Ptr{Ptr{UInt8}})
    host = StaticRuntime.default_target().triple
    ll = compile_executable(main, types, mktempdir(), string(nameof(main)); target = host, output = :llvmir)
    text = read(ll, String)
    @test LLVM.normalize(String(match(r"target triple = \"([^\"]+)\"", text)[1])) == LLVM.normalize(host)
    @test occursin(r"define i32 @main\(i32", text)
    obj = compile_executable(main, types, mktempdir(), string(nameof(main)); output = :object)
    @test isfile(obj) && filesize(obj) > 1000
end

# `cpu`: the host's own CPU for a program that is made for the host, the generic one for what is made to be taken elsewhere, and what is asked for
@testset "cpu" begin
    host = StaticRuntime.default_target()
    check(cpu, product = :executable) = StaticRuntime.with_cpu(host, cpu, product)
    @test check(:auto) === host && check(:native) === host
    @test StaticRuntime.static_target(check(:auto, :object)).machine.cpu == "generic" # (objects are for other machines)
    @test StaticRuntime.static_target(check(:native, :object)).machine.cpu == StaticRuntime.default_static_target().machine.cpu
    @test StaticRuntime.static_target(check(:generic)).machine.cpu == "generic"
    @test StaticRuntime.static_target(check("apple-m2")).machine.cpu == "apple-m2"
    @test_throws ArgumentError check(:fastest)
    @test_throws ArgumentError check("")
    @test_throws ArgumentError StaticRuntime.with_cpu(StaticRuntime.cross_target("x86_64-unknown-linux-gnu"), :generic, :executable)
    # (a triple has the CPU that is asked for, a target that is made already has its own)
    @test StaticRuntime.cross_target_for_cpu("x86_64-unknown-linux-gnu", :auto).static.machine.cpu == "generic"
    @test StaticRuntime.cross_target_for_cpu("x86_64-unknown-linux-gnu", "skylake").static.machine.cpu == "skylake"
    same, other = StaticRuntime.host_arch() == "x86_64" ? ("x86_64", "aarch64") : ("aarch64", "x86_64") # (the architecture of the host, and another)
    @test_throws ArgumentError StaticRuntime.cross_target_for_cpu(other * "-unknown-linux-gnu", :native)
    @test StaticRuntime.cross_target_for_cpu(same * "-unknown-linux-gnu", :native).static.machine.cpu == StaticRuntime.default_static_target().machine.cpu
    @test_throws ArgumentError StaticRuntime.check_options(:compile_executable, true, StaticRuntime.default_static_target(), nothing, :auto, :executable, "skylake")
    @test_throws ArgumentError StaticRuntime.check_options(:compile_executable, true, StaticRuntime.cross_target("x86_64-unknown-linux-gnu"), nothing, :auto, :executable, "skylake")
    @test StaticRuntime.check_options(:compile_executable, true, "x86_64-unknown-linux-gnu", nothing, :auto, :executable, "skylake").made_for.static.machine.cpu == "skylake"
    @test StaticRuntime.with_cpu(StaticRuntime.cross_target("x86_64-unknown-linux-gnu"), :auto, :executable) isa StaticRuntime.CrossTarget
    # (the program is the same for any of them: only the machine code differs)
    f() = (println(sum(Float32[i for i in 1:(100 + time_ns() >> 63)])); 0)
    main = StaticRuntime.make_main(f)
    types = (Int, Ptr{Ptr{UInt8}})
    for cpu in (:auto, :generic)
        exe = compile_executable(main, types, mktempdir(), "cpu_$cpu"; small = true, allow_unsafe = true, cpu)
        @test readchomp(`$exe`) == "5050.0\n0"
    end
end

# the kernels of BLAS that are written in Julia (for a program made for another target) fill and read fresh arrays through pointers: the arrays have to be preserved, or the stores that fill them are dropped
@testset "Level 1 kernels of fresh arrays" begin
    LA = Base.get_extension(StaticRuntime, :StaticRuntimeLinearAlgebraExt)
    if LA !== nothing
        f() = (x = [1.0, 2.0, 3.0]; y = [10.0, 20.0, 30.0]; LA.static_axpy!(2.0, x, y); y)
        g() = (x = [3.0, 4.0]; (LA.static_nrm2(x), LA.static_dot(x, [1.0, 2.0]), LA.static_asum([-1.0, 2.0])))
        @test Base.invokelatest(f) == [12.0, 24.0, 36.0]
        @test Base.invokelatest(g) == (5.0, 11.0, 3.0)
    end
end

# replacements that a target registers (`replace_on_target!`, e.g. BLAS for WebAssembly) are found only while making a program for that system
@testset "Replacements are for their target" begin
    f, g = () -> 1, () -> 2
    StaticRuntime.replace_on_target!(:wasm, f, g)
    try
        @test StaticRuntime.target_replacement(f) === nothing # (the host's own program)
        StaticRuntime.replace_on_target!(:cross, f, g)
        @test StaticRuntime.target_replacement(f) === nothing # (still: only for a program that is made for another target)
        @test replacement(f, "aarch64-unknown-linux-gnu") === g
        StaticRuntime.remove_replacement!(:cross, f)
        @test replacement(f, "wasm64-unknown-unknown") === g
        @test replacement(f, "aarch64-unknown-linux-gnu") === nothing
    finally
        StaticRuntime.remove_replacement!(:wasm, f); StaticRuntime.remove_replacement!(:cross, f)
    end
end

# `libraries` is `:replace` for a target that cannot load the libraries of the machine, and a replacement written in Julia comes before the error that says that there is none
@testset "libraries is :replace where there is no library to load" begin
    SC = StaticRuntime.StaticCompiler
    @test StaticRuntime.can_load_libraries(StaticRuntime.default_target())
    @test !StaticRuntime.can_load_libraries(StaticRuntime.cross_target("wasm64-unknown-unknown"))
    @test !StaticRuntime.can_load_libraries(StaticRuntime.cross_target("aarch64-unknown-linux-gnu"))
    @test !StaticRuntime.can_load_libraries(StaticRuntime.cross_target(SC.target_triple(SC.StaticTarget()))) # (made for by retargeting, whichever machine)
    f, stub, real = () -> 1, () -> 2, () -> 3
    StaticRuntime.replace_on_target!(:cross, f, stub)
    StaticRuntime.replace_on_target!(:replace, f, real)
    try
        @test replacement(f, "wasm64-unknown-unknown") === stub
        @test replacement(f, "wasm64-unknown-unknown"; replace_libs = true) === real
        @test StaticRuntime.target_replacement(StaticRuntime.REGISTRY.replacements, StaticRuntime.default_target(), true, f) === real # (also for a program of the host's: `libraries = :replace`)
    finally
        StaticRuntime.remove_replacement!(:cross, f); StaticRuntime.remove_replacement!(:replace, f)
    end
end

# A call with no arguments is replaced too (`dsfmt_get_min_array_size()`): when what the replacement gives is not a constant that takes the call's place, the call that is left in the code is the original, which
# the target does not have (with `--code-coverage`, the replacement is never one that Julia can see no effects of, so this is what CI sees)
zero_argument_original() = error("the library that is not there")
zero_argument_replacement() = Base.inferencebarrier(7)
@testset "A replacement of a call with no arguments" begin
    StaticRuntime.replace_on_target!(:replace, zero_argument_original, zero_argument_replacement)
    try
        @test split(compiled_stdout(() -> (println(zero_argument_original()); 0); libraries = :replace)) == ["7", "0"]
    finally
        StaticRuntime.remove_replacement!(:replace, zero_argument_original)
    end
end

# A replacement is for the calls that it has a method for: `lu` of a sparse matrix is replaced by a function that has methods for those, and `lu` of a dense one, which it has none for, is the call of `lu`
@testset "A replacement covers the calls that it has methods for" begin
    f(x) = x
    g(x::Int) = 2x
    g(x::AbstractString, y...) = x
    StaticRuntime.replace_on_target!(:cross, f, g)
    try
        types(ts...) = Any[ts...]
        replaced(ts...) = StaticRuntime.target_replacement(StaticRuntime.REGISTRY.replacements, StaticRuntime.cross_target("wasm64-unknown-unknown"), false, f, types(ts...))
        @test replaced(Int) === g
        @test replaced(Core.Const(3)) === g # (what inference has of a constant is its type)
        @test replaced(String, Int, Int) === g
        @test replaced(Float64) === nothing # (a call that it has no method for is the call of `f`)
        @test replaced(Int, Int) === nothing
        @test replaced(Union{Int, Float64}) === nothing # (the types that are not known are not a type that it covers)
        @test replaced(Vararg{Int}) === g # (arguments that are not known in number)
        @test StaticRuntime.target_replacement(StaticRuntime.REGISTRY.replacements, StaticRuntime.cross_target("wasm64-unknown-unknown"), false, f) === g # (types not given: any call)
    finally
        StaticRuntime.remove_replacement!(:cross, f)
    end
end

# `static_llvm_module` is given the hooks that a program is: the module is post-processed (the runtime is linked to it), and finalized, by the caller's `llvm_finalize` or the target's
@testset "Hooks of static_llvm_module" begin
    main = StaticRuntime.make_main(() -> 0)
    types = Tuple{Int, Ptr{Ptr{UInt8}}}
    finalized = Ref(0)
    postprocessed = Ref(0)
    # (`llvm_finalize` is called once, on the module that `llvm_postprocess` has made)
    mod = static_llvm_module(main, types; llvm_postprocess = m -> (postprocessed[] += 1; nothing), llvm_finalize = m -> (finalized[] = postprocessed[]))
    @test postprocessed[] == 1 && finalized[] == 1
    # (and the host's own target has none of its own: the module is as it was)
    finalized[] = 0
    # (the module is of the active context, which the hooks of a target work in: on Windows, the host's own target has some)
    StaticRuntime.StaticCompiler.GPUCompiler.JuliaContext() do ctx
        mod = static_llvm_module(main, types)
        LLVM.dispose(mod)
    end
    @test finalized[] == 0 && isempty(StaticRuntime.target_hooks(StaticRuntime.default_target())) == !Sys.iswindows()
end

@testset "The host is the host" begin
    system = Sys.isapple() ? StaticRuntime.MacOS : Sys.islinux() ? StaticRuntime.Linux : StaticRuntime.Windows
    @test StaticRuntime.host_system() isa system
    @test StaticRuntime.is_host(StaticRuntime.StaticCompiler.target_triple(StaticRuntime.StaticCompiler.StaticTarget()))
end

# the module of the program is made for the target by LLVM operations (`finalize_module!`), which these check without a tool or a target: the names of the C library of the system, the setjmp of WebAssembly,
# the standard streams and the top of the stack
# `cross_target` is a `CrossTarget`, which has StaticCompiler's `StaticTarget` (`.static`): made for by retargeting (the triple, the CPU and the features of the target), with the toolchain that links it
@testset "A target has a StaticTarget" begin
    SC = StaticRuntime.StaticCompiler
    linux = StaticRuntime.cross_target("aarch64-unknown-linux-gnu"; sysroot = "/some/root", cflags = `-lfoo`, cpu = "cortex-a72", features = "+neon")
    @test linux isa StaticRuntime.CrossTarget{<:StaticRuntime.Linux} && SC.is_retargeted(linux.static) && linux.triple == "aarch64-unknown-linux-gnu" && linux.arch === :aarch64
    # a target that is made for by retargeting is a cross one for what the program finds where it runs, whichever machine: the host's own triple too (the libraries of BLAS are not where the host had them, on another machine of that system)
    host_triple = SC.target_triple(SC.StaticTarget())
    @test StaticRuntime.is_cross(StaticRuntime.cross_target(host_triple)) && !StaticRuntime.is_cross(StaticRuntime.default_target())
    # which C library a program for Windows has, for what StaticTools has for its streams and `printf`: `msvcrt` for what `lld` links with MinGW-w64's, the UCRT where a toolchain gives it, and neither for the other systems
    mingw = StaticRuntime.Target(SC.StaticTarget("x86_64-w64-mingw32"; toolchain = SC.LLDToolchain(:mingw)))
    ucrt = StaticRuntime.Target(SC.StaticTarget("x86_64-w64-mingw32"; toolchain = SC.LLDToolchain(:mingw; libs = ["mingw32", "mingwex", "ucrt", "kernel32"])))
    @test !StaticRuntime.uses_ucrt(mingw) && StaticRuntime.uses_ucrt(ucrt) && !StaticRuntime.uses_ucrt(StaticRuntime.cross_target("x86_64-unknown-linux-gnu"))
    # (and the host's own target is linked by `lld` where there is a C library to link with, with the builtins of the program, and else by its own C compiler)
    own = StaticRuntime.resolve_target(host_triple)
    @test SC.uses_builtins(SC.toolchain(own.static)) == (SC.toolchain(own.static) isa SC.LLDToolchain) # (`lld` links with the builtins of the program; a C compiler brings its own)
    @test linux.static.machine.cpu == "cortex-a72" && linux.static.machine.features == "+neon" && isnothing(linux.static.llc)
    @test linux.static.toolchain isa SC.LLDToolchain && linux.static.toolchain.flavor === :gnu && linux.static.toolchain.sysroot == "/some/root" && occursin("-lfoo", string(linux.static.toolchain.flags)) # (`cflags` are the linker's flags)
    wasm = StaticRuntime.cross_target("wasm64-unknown-unknown"; cflags = `--max-memory=65536`)
    @test wasm.static.toolchain isa SC.LLDToolchain && wasm.static.toolchain.flavor === :wasm && occursin("--max-memory=65536", string(wasm.static.toolchain.flags)) && occursin("stack-size", string(wasm.static.toolchain.flags))
    @test wasm.static.machine.features == StaticRuntime.default_features(StaticRuntime.WebAssembly()) # (the features that WebAssembly needs, if none are given)
    @test StaticRuntime.cross_target("wasm64-unknown-unknown"; features = "+simd128").static.machine.features == "+simd128"
    mac = StaticRuntime.cross_target("x86_64-apple-macosx11.0.0"; sysroot = "/some/sdk", llc = "myllc")
    if Sys.isapple() && !isnothing(Sys.which("clang"))
        @test mac.static.toolchain isa SC.CCToolchain && mac.static.toolchain.builtins && occursin("/some/sdk", string(mac.static.toolchain.cc)) && occursin("--target=x86_64-apple-macosx11.0.0", string(mac.static.toolchain.cc)) # (on a Mac: Apple's `clang` and linker)
        @test StaticRuntime.small_flags(mac) == `-Wl,-x -Wl,-no_data_const`
    else
        @test mac.static.toolchain isa SC.LLDToolchain && mac.static.toolchain.flavor === :darwin && mac.static.toolchain.sysroot == "/some/sdk" # (anywhere else: `lld`, with an SDK)
        @test StaticRuntime.small_flags(mac) == `-x -no_data_const`
    end
    @test StaticRuntime.cross_target("x86_64-apple-macosx11.0.0"; cc = "myclang", sysroot = "/some/sdk").static.toolchain isa SC.CCToolchain # (a `clang` that is given is used)
    @test mac.static.llc == `myllc`
    # (what is missing is said when the program is linked: the IR and the objects need neither the SDK nor the C library)
    @test StaticRuntime.cross_target("aarch64-unknown-linux-gnu").static.toolchain isa StaticRuntime.NoLinker
    for triple in ("aarch64-unknown-linux-gnu", "x86_64-pc-windows-msvc")
        t = StaticRuntime.cross_target(triple)
        @test_throws ArgumentError SC.link(t.static.toolchain, t.static, ["a.o"], "a")
    end
    # the host's own triple is the host's target, and a `StaticTarget` of another system than the host's is made for by retargeting, with the toolchain that it has
    host = StaticRuntime.default_target()
    @test StaticRuntime.resolve_target(string(first(split(host.triple, '-')), "-", Sys.isapple() ? "apple-macosx11.0.0" : Sys.iswindows() ? "w64-mingw32" : "unknown-linux-gnu")) isa StaticRuntime.HostTarget
    other = SC.StaticTarget(Sys.isapple() ? "aarch64-unknown-linux-gnu" : "aarch64-apple-macosx11.0.0"; toolchain = SC.LLDToolchain(:gnu; sysroot = "/mine"))
    resolved = StaticRuntime.resolve_target(other)
    @test StaticRuntime.is_cross(resolved) && resolved.static.toolchain.sysroot == "/mine" && !StaticRuntime.is_cross(host)
    @test StaticRuntime.resolve_target(resolved) === resolved
end

# a Linux target's C library is the glibc of its platform, by the extension of StaticCompiler for `Glibc_jll` (fetched for any host)
@testset "sysroot = :glibc" begin
    # (the extension is loaded where `Pkg` is (it and `Glibc_jll` trigger it); where it is not, the request is refused and says what to load: in a process of its own)
    code = "using StaticRuntime; SC = StaticRuntime.StaticCompiler; loaded = hasmethod(SC.glibc_sysroot, Tuple{SC.StaticTarget}); r = try; StaticRuntime.cross_target(\"aarch64-unknown-linux-gnu\"; sysroot = :glibc); nothing; catch e; e; end; print(loaded ? isnothing(r) : (r isa ArgumentError && occursin(\"Glibc_jll\", r.msg)))"
    @test read(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) -e $code`, String) == "true"
    t = Base.invokelatest(() -> StaticRuntime.cross_target("aarch64-unknown-linux-gnu"; sysroot = :glibc))
    sysroot = t.static.toolchain.sysroot # (the toolchain that links it has it)
    @test t.static.toolchain isa StaticRuntime.StaticCompiler.LLDToolchain && sysroot isa String && isdir(sysroot) && isfile(joinpath(StaticRuntime.StaticCompiler.crt_directory(sysroot), "crt1.o"))
    @test Base.invokelatest(() -> StaticRuntime.cross_target("aarch64-unknown-linux-gnu"; sysroot = "/some/root").static.toolchain.sysroot) == "/some/root"
end

# a link that fails for a function that the glibc has not says why it may (the glibc that is pinned can be older than the program needs)
@testset "A link that the glibc is too old for" begin
    SC = StaticRuntime.StaticCompiler
    arch = String(first(split(LLVM.default_triple(), '-')))
    triple = "$arch-unknown-linux-gnu"
    sysroot = Base.invokelatest(() -> StaticRuntime.StaticCompiler.glibc_sysroot(triple))
    target = StaticRuntime.cross_target(triple; sysroot)
    # (a function that is called by its name, as the runtime does, so that the symbol is what the linker is asked for: `ccall(:name, ...)` is a lookup by the runtime of Julia, and the link would fail for that)
    entry(argc::Int, argv::Ptr{Ptr{UInt8}}) = ccall("extern a_function_that_no_glibc_has", llvmcall, Int, ())
    dir = mktempdir()
    # (what `lld` says goes to a file, and not to the log of the tests: it is what is checked, and it is an error that is meant)
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
    lld_output = joinpath(dir, "lld.log")
    failed = open(lld_output, "w") do io
        redirect_stderr(io) do
            Test.with_logger(logger) do
                try
                    StaticRuntime.make_executable(entry, Tuple{Int, Ptr{Ptr{UInt8}}}, dir, "entry_exe"; target)
                    false
                catch e
                    e isa ProcessFailedException
                end
            end
        end
    end
    @test failed
    @test occursin("undefined symbol: a_function_that_no_glibc_has", read(lld_output, String))
    # (the warning, with the version of the glibc that was linked with)
    v = SC.glibc_version(sysroot)
    @test any(r -> r.level == Base.CoreLogging.Warn && occursin("glibc", string(r.message)) && occursin("version $v", string(r.message)) && occursin("2.29", string(r.message)), logger.logs)
end

@testset "The module for the target" begin
    parse_module(text) = parse(LLVM.Module, text)
    LLVM.@dispose ctx = LLVM.Context() begin
        # Linux: the names that its C library has
        m = parse_module("@__stdoutp = external global ptr\n@__stderrp = external global ptr\ndeclare i32 @sigsetjmp(ptr, i32)\ndefine ptr @f() {\n  %p = load ptr, ptr @__stdoutp\n  ret ptr %p\n}\n")
        StaticRuntime.rename_system_symbols!(m, StaticRuntime.Linux())
        text = string(m)
        @test occursin("@stdout", text) && occursin("@stderr", text) && occursin("@__sigsetjmp", text) && !occursin("__stdoutp", text) && !occursin(r"@sigsetjmp\b", text)
        LLVM.dispose(m)
        # macOS: the same the other way, for a program that was made on a host with Linux's names (`stdout`, and glibc's `__sigsetjmp`, which macOS has not: it has `sigsetjmp`)
        m = parse_module("@stdout = external global ptr\n@stderr = external global ptr\ndeclare i32 @__sigsetjmp(ptr, i32)\ndefine ptr @f() {\n  %p = load ptr, ptr @stdout\n  ret ptr %p\n}\n")
        StaticRuntime.rename_system_symbols!(m, StaticRuntime.MacOS())
        text = string(m)
        @test occursin("@__stdoutp", text) && occursin("@__stderrp", text) && occursin(r"@sigsetjmp\b", text) && !occursin(r"@(stdout|stderr)\b", text) && !occursin("@__sigsetjmp", text)
        LLVM.dispose(m)
        # (a name that is there already: the uses go to it)
        m = parse_module("@stdout = external global ptr\n@__stdoutp = external global ptr\ndefine ptr @f() {\n  %p = load ptr, ptr @__stdoutp\n  ret ptr %p\n}\n")
        StaticRuntime.rename_system_symbols!(m, StaticRuntime.Linux())
        n_stdout, has_stdoutp = mentions_count(m, "@stdout"), mentions(m, "__stdoutp")
        @test n_stdout == 2 && !has_stdoutp
        LLVM.dispose(m)
        # what StaticTools and Julia have on a Windows host: the streams of the UCRT, and `ijl_setjmp` for `try`
        m = parse_module("declare ptr @__acrt_iob_func(i32)\ndefine ptr @f(i32 %i) {\n  %p = call ptr @__acrt_iob_func(i32 %i)\n  ret ptr %p\n}\n")
        StaticRuntime.replace_acrt_streams!(m)
        text = string(m)
        @test !occursin("declare ptr @__acrt_iob_func", text) && occursin("@stdout", text) && occursin("@stderr", text) && occursin("@stdin", text)
        LLVM.verify(m)
        LLVM.dispose(m)
        # (and the module of a program for another system than Windows has them replaced too, when the host was a Windows one: a Linux, macOS or WebAssembly program made there)
        for triple in ("x86_64-unknown-linux-gnu", "x86_64-apple-macosx11.0.0", "wasm64-unknown-unknown")
            m = parse_module("declare ptr @__acrt_iob_func(i32)\ndefine ptr @f(i32 %i) {\n  %p = call ptr @__acrt_iob_func(i32 %i)\n  ret ptr %p\n}\n")
            StaticRuntime.finalize_module!(m, StaticRuntime.cross_target(triple); prepare = false)
            has_iob = occursin("__acrt_iob_func", replace(string(m), "_static_acrt_iob_func" => ""))
            @test !has_iob
            LLVM.dispose(m)
        end
        # the registers that the collector saves are by `_setjmp`, which the UCRT does not have: a program for it is given one that stores the callee-saved registers of Windows x64 and the stack pointer
        m = parse_module("declare i32 @_setjmp(ptr) returns_twice\ndefine i32 @f(ptr %b) {\n  %r = call i32 @_setjmp(ptr %b) returns_twice\n  ret i32 %r\n}\n")
        StaticRuntime.define_windows_libc!(m, StaticRuntime.Windows{:ucrt}())
        has_regs = all(mentions(m, r) for r in ("%rbx", "%r15", "%rsp", "{rcx}"))
        @test !LLVM.isdeclaration(LLVM.functions(m)["_setjmp"]) && has_regs
        LLVM.verify(m)
        LLVM.dispose(m)
        m = parse_module("declare i32 @_setjmp(ptr) returns_twice\ndefine i32 @f(ptr %b) {\n  %r = call i32 @_setjmp(ptr %b) returns_twice\n  ret i32 %r\n}\n")
        StaticRuntime.define_windows_libc!(m, StaticRuntime.Windows{:msvcrt}()) # (`msvcrt` has it: the program uses that)
        @test LLVM.isdeclaration(LLVM.functions(m)["_setjmp"])
        LLVM.dispose(m)
        # `try` of a program for Windows is `llvm.eh.sjlj.setjmp`, which returns twice: the code generator is told, so that what a `catch` reads keeps its stack slot
        m = parse_module("declare i32 @sigsetjmp(ptr, i32) returns_twice\ndefine i32 @f(ptr %b) {\n  %r = call i32 @sigsetjmp(ptr %b, i32 0) returns_twice\n  ret i32 %r\n}\n")
        StaticRuntime.windows_sjlj!(m)
        text = string(m)
        group = match(r"call i32 @llvm\.eh\.sjlj\.setjmp\(ptr %b\) (#\d+)", text)
        @test group !== nothing && occursin(Regex("attributes $(group[1]) = \\{ returns_twice \\}"), text)
        LLVM.verify(m)
        LLVM.dispose(m)
        # BLAS in a program for Windows: the loader of it calls `dlopen` and `dlsym`, which are defined by `LoadLibraryExA` and `GetProcAddress` (what the loader of libraries has too), so none is left that Windows has not
        blas = StaticRuntime.Runtime.blas_loader_ir("C:\\julia\\bin\\libblastrampoline-5.dll", [("C:\\julia\\bin\\libopenblas64_.dll", "64_")], ["dgemm_64_"])
        for system in (StaticRuntime.Windows(), StaticRuntime.Linux())
            m = parse_module(blas)
            StaticRuntime.Runtime.link_windows_loader!(m, system)
            fns = LLVM.functions(m)
            defined = !LLVM.isdeclaration(fns["dlopen"]) && !LLVM.isdeclaration(fns["dlsym"])
            @test defined == (system isa StaticRuntime.Windows)
            has_load = mentions(m, "@LoadLibraryExA")
            @test has_load == (system isa StaticRuntime.Windows)
            LLVM.verify(m)
            LLVM.dispose(m)
        end
        m = parse_module("declare i32 @ijl_setjmp(ptr) returns_twice\ndefine i32 @f(ptr %b) {\n  %r = call i32 @ijl_setjmp(ptr %b) returns_twice\n  ret i32 %r\n}\n")
        StaticRuntime.Runtime.rename_julia_setjmp!(m)
        text = string(m)
        @test !occursin("ijl_setjmp", text) && occursin(r"call i32 @sigsetjmp\(ptr %b, i32 0\)", text)
        LLVM.verify(m)
        LLVM.dispose(m)
        # what the other system has and this has not is refused, as is what the host's packages chose for the host's system
        m = parse_module("declare ptr @_NSGetEnviron()\ndefine ptr @f() {\n  %p = call ptr @_NSGetEnviron()\n  ret ptr %p\n}\n")
        @test_throws ArgumentError StaticRuntime.rename_system_symbols!(m, StaticRuntime.Linux())
        LLVM.dispose(m)
        m = parse_module("declare i64 @mmap(ptr, i64, i32, i32, i32, i64)\ndefine i64 @f() {\n  %p = call i64 @mmap(ptr null, i64 1, i32 1, i32 1, i32 1, i64 0)\n  ret i64 %p\n}\n")
        @test_throws ArgumentError StaticRuntime.rename_system_symbols!(m, StaticRuntime.WebAssembly())
        LLVM.dispose(m)

        # WebAssembly: `setjmp` and `longjmp` by those names, `setjmp` that takes the buffer only and returns twice (Linux's name too)
        for setjmp in ("sigsetjmp", "__sigsetjmp")
            m = parse_module("declare i32 @$setjmp(ptr, i32) returns_twice\ndeclare void @siglongjmp(ptr, i32) noreturn\ndefine i32 @g(ptr %buf) {\n  %r = call i32 @$setjmp(ptr %buf, i32 0) returns_twice\n  ret i32 %r\n}\n")
            StaticRuntime.wasm_sjlj!(m)
            text = string(m)
            @test occursin(r"call i32 @setjmp\(ptr %buf\)", text) && occursin("returns_twice", text) && occursin("@longjmp", text) && !occursin("sigsetjmp", text) && !occursin("siglongjmp", text)
            @test LLVM.verify(m) === nothing
            LLVM.dispose(m)
        end
        # the streams are the numbers of the descriptors, and the top of the stack is a variable of the module
        m = parse_module("@__stdoutp = external global ptr\n@stderr = external global ptr\n@__stdinp = external global ptr\n@_static_wasm_stack_top = external global ptr\n")
        StaticRuntime.define_wasm_streams!(m)
        StaticRuntime.define_wasm_stack_top!(m)
        text = string(m)
        @test occursin("@__stdoutp = global ptr inttoptr (i64 1 to ptr)", text) && occursin("@stderr = global ptr inttoptr (i64 2 to ptr)", text) && occursin("@__stdinp = global ptr null", text) # (descriptor 0 is the null pointer, as LLVM writes it)
        @test !LLVM.isdeclaration(LLVM.globals(m)["_static_wasm_stack_top"]) && occursin("@_static_wasm_stack_top = global ptr null", text)
        LLVM.dispose(m)
    end
end

@testset "what is refused" begin
    # (the IR of the host is refused by `StaticCompiler.retarget!`, which a program of the host's intrinsics for another architecture meets)
    let t = StaticRuntime.cross_target("x86_64-pc-windows-msvc")
        @test_throws ArgumentError StaticRuntime.StaticCompiler.link(t.static.toolchain, t.static, ["a.o"], "a")
    end
end

# The loader of libraries waits for the lock of another thread with `sched_yield`, which Windows does not have: the program for Windows defines it (with `SwitchToThread`), and is not refused for it
@testset "A program for Windows that has a library" begin
    mktempdir() do dir
        for triple in ("x86_64-pc-windows-msvc", "x86_64-w64-mingw32")
            t = StaticRuntime.cross_target(triple)
            f() = Int(ccall((:crc32, "libz"), Culong, (Culong, Ptr{UInt8}, Cuint), 0, C_NULL, 0))
            @test try
                StaticRuntime.compile_executable(f, (), dir, "w"; target = t, output = :llvmir)
                true
            catch err
                @info "not compiled" triple err
                false
            end
        end
    end
end

# The paths of a program made on a Windows host are POSIX ones (src/overrides/paths.jl): the functions are Base's own for the other systems, so on the hosts that have those they are the same as Base's.
@testset "Paths of a program for any host" begin
    SR = StaticRuntime
    for p in ("", "/", "a", "a/b", "/a/b/", "a//b", "./a/../b", "../a", "/../a", "a/./b/", "dir/", "/tmp/jl_abc", "x.txt", "a/b/c.d.e")
        @test SR.posix_isdirpath(p) == isdirpath(p)
        @test SR.posix_splitdir(p) == splitdir(p)
        @test SR.posix_normpath(p) == replace(normpath(p), '\\' => '/') # (Base's own function is for the separator of the host)
        @test SR.posix_isabspath(p) == isabspath(p)
    end
    @test SR.posix_joinpath(("a", "b")) == "a/b" && SR.posix_joinpath(["/tmp", "jl_"]) == "/tmp/jl_" && SR.posix_joinpath(("a/", "b", "/c", "d")) == "/c/d" && SR.posix_joinpath(("", "a")) == "a"
    @test_throws ArgumentError SR.posix_joinpath(())
    # (a drive letter and a separator is an absolute path of Windows, which `/` and `\` both are)
    @test SR.posix_isabspath("C:/x") && SR.posix_isabspath("c:\\x") && !SR.posix_isabspath("C:x") && !SR.posix_isabspath("1:/x") && !SR.posix_isabspath("x/C:/y")
    @test SR.posix_normpath("C:/a/../b") == "C:/b"
end

# A link that fails on Windows says how to find out whether the tools of the artifacts start (it is mostly the machine: a company computer that blocks them, or a library of theirs that is missing)
@testset "A failed link for Windows says what to look at" begin
    failed = ProcessFailedException(Base.Process[])
    @test_logs (:warn, r"LLD_jll.*--version") StaticRuntime.link_failed(StaticRuntime.cross_target("x86_64-w64-mingw32"), failed)
    cc = StaticRuntime.Target(StaticRuntime.StaticCompiler.StaticTarget("x86_64-w64-mingw32"; toolchain = StaticRuntime.StaticCompiler.CCToolchain(`clang`)))
    @test_logs (:warn, r"Clang_jll.*--version") StaticRuntime.link_failed(cc, failed)
end

# A cosmopolitan target is a program for the architecture that it is of, merged with those of the others in one file by `compile_executable`: the other entry points say so (the targets are made by hand: nothing is looked for or fetched)
@testset "A cosmopolitan target is for executables" begin
    if isdefined(StaticRuntime.StaticCompiler, :CosmoccFlags)
        tc = StaticRuntime.StaticCompiler.CosmopolitanToolchain("/nonexistent")
        one = StaticRuntime.Target(StaticRuntime.StaticCompiler.cosmopolitan_static_target(tc, "x86_64"; retarget = StaticRuntime.generic_host_target()))
        @test one isa StaticRuntime.CrossTarget{StaticRuntime.Linux{:cosmo}} && StaticRuntime.is_foreign(one) && one.arch === :x86_64
        for target in (one, [one], (one,), :cosmopolitan)
            @test_throws r"is for `compile_executable`" compile_shlib(() -> 1, (), mktempdir(), "x"; target)
            @test_throws r"is for `compile_executable`" StaticRuntime.static_code_typed(() -> 1, (); target)
        end
        @test_throws ArgumentError compile_executable(() -> 1, (), mktempdir(), "x"; target = [one], output = :object)
        @test_throws r"one file for the architectures of all" compile_executable(() -> 1, (), mktempdir(), "x"; target = [one, StaticRuntime.cross_target("aarch64-unknown-linux-gnu")])
        @test_throws r"not `:nonsense`" StaticRuntime.resolve_target(:nonsense)
        # `small = true` is the tiny libraries and no symbol table, unless the libraries of a mode were chosen
        SC = StaticRuntime.StaticCompiler
        small(flags) = StaticRuntime.small_cosmopolitan(SC.StaticTarget("x86_64-unknown-linux-gnu"; toolchain = SC.CosmopolitanToolchain("/nonexistent"; flags), retarget = true, llc = `llc`)).toolchain.flags
        @test small(``).mode === :tiny && small(``).strip
        @test small(`-moptlinux`).mode === :optlinux && small(`-moptlinux`).strip
        @test small(`-mtiny -Xx86_64-mavx2`).features == Dict("x86_64" => ["+avx2"])
    else
        @test true
    end
end

# a shared library for another system is linked as that system's linker does (`-shared`), for the host's own system or not,
@testset "A library for another system" begin
    lib_inc(x::Int) = x + 1
    triple = "aarch64-unknown-linux-gnu"
    # (the object is made by Julia's LLVM, or an `llc`: not every build of Julia has the code generator of the other architecture, as the one for Windows has not)
    if StaticRuntime.julia_llvm_has(triple)
        target = Base.invokelatest(() -> StaticRuntime.cross_target(triple; sysroot = :glibc))
        path = StaticRuntime.compile_shlib([(lib_inc, (Int,))], mktempdir(), "other"; target)
        bytes = read(path)
        @test bytes[1:4] == b"\x7fELF" && bytes[17] == 0x03 # (ET_DYN: a shared object)
        @test occursin("lib_inc", String(bytes))
    else
        @test true
    end
end

# the host's own programs are not linked by the C compiler of `Clang_jll` (a large download): by `lld` on Linux (with the C library of the system, or the artifact of `Glibc_jll`) and Windows (MinGW-w64), by the system's `clang` on a Mac
@testset "How the host's programs are linked" begin
    tc = StaticRuntime.resolve_target(StaticRuntime.default_target()).static.toolchain
    if Sys.iswindows() || Sys.islinux()
        @test tc isa StaticRuntime.StaticCompiler.LLDToolchain && tc.flavor === (Sys.iswindows() ? :mingw : :gnu)
    elseif Sys.isapple() && Sys.which("clang") !== nothing
        @test tc isa StaticRuntime.StaticCompiler.CCToolchain && tc.cc == `clang`
    end
    # (what is the host's, by the toolchain that the target has or by none, is linked through a C compiler where it is made through LLVM IR: `llvm_to_clang`)
    host = StaticRuntime.default_target()
    for t in (StaticRuntime.resolve_target(host), StaticRuntime.with_static(host, StaticRuntime.StaticCompiler.StaticTarget(host.static; toolchain = nothing)))
        @test StaticRuntime.ir_target(t).static.toolchain isa StaticRuntime.StaticCompiler.CCToolchain
    end
    # (toolchains that are made alike are the same, though `==` is `===`: an `LLDToolchain` has vectors, which is why the host's was not found on Linux and Windows)
    LLD = StaticRuntime.StaticCompiler.LLDToolchain
    @test StaticRuntime.same_toolchain(LLD(:gnu; sysroot = "/"), LLD(:gnu; sysroot = "/")) && !StaticRuntime.same_toolchain(LLD(:gnu; sysroot = "/"), LLD(:gnu; sysroot = "/x"))
    # (a toolchain that was given is kept)
    given = StaticRuntime.StaticCompiler.CCToolchain(`mycc`)
    @test StaticRuntime.ir_target(StaticRuntime.with_static(host, StaticRuntime.StaticCompiler.StaticTarget(host.static; toolchain = given))).static.toolchain === given
    @test StaticRuntime.ir_target(StaticRuntime.with_static(host, StaticRuntime.StaticCompiler.StaticTarget(host.static; toolchain = StaticRuntime.StaticCompiler.LLDToolchain(:gnu; sysroot = "/opt/sysroot")))).static.toolchain.sysroot == "/opt/sysroot"
    @test StaticRuntime.resolve_target(StaticRuntime.StaticCompiler.StaticTarget(StaticRuntime.default_target().static; toolchain = given)).static.toolchain === given
end

# (the optimizer of a program that is made through IR, and compiled by a C compiler, is told a generic CPU: the host's may have vectors, of SVE, that the compiler does not select)
@testset "The machine of a program made through IR is generic" begin
    machine = StaticRuntime.resolve_target(StaticRuntime.default_target()).static.machine
    generic = StaticRuntime.portable_machine(machine)
    @test generic.triple == machine.triple && generic.cpu == "generic" && isempty(generic.features)
end

# The `opt` that optimizes the objects of a target that Julia's LLVM has no code generator for (see `with_external_optimizer`): found next to the `llc`, and the generic machine of the host is what the optimizer is told without it
@testset "The optimizer of an object for another architecture" begin
    SR = StaticRuntime
    candidates = ("riscv64-unknown-linux-gnu", "s390x-unknown-linux-gnu", "mips64el-unknown-linux-gnu", "loongarch64-unknown-linux-gnu")
    found = findfirst(t -> !SR.julia_llvm_has(t), candidates)
    foreign = found === nothing ? nothing : candidates[found]
    if foreign === nothing
        @info "Julia's LLVM has the code generator of every architecture tried: `with_external_optimizer` is not looked at"
    else
        # (programs that the lookup of a program finds: `.exe` on Windows)
        ext = Sys.iswindows() ? ".exe" : ""
        tools(names...) = (dir = mktempdir(); foreach(n -> (write(joinpath(dir, n * ext), "#!/bin/sh\n"); chmod(joinpath(dir, n * ext), 0o755)), names); dir)
        both, only_llc = tools("llc", "opt"), tools("llc")
        target(dir) = SR.cross_target(foreign; llc = joinpath(dir, "llc" * ext))
        optimizer(target) = target.static.opt
        made = SR.with_external_optimizer(target(both), true, :O2)
        @test optimizer(made).exec[1] == joinpath(both, "opt" * ext)
        args = optimizer(made).exec[2:end]
        @test "-passes=default<O2>" in args && "-slp-threshold=1000000" in args && "-unroll-threshold=300" in args
        @test "-passes=default<O3>" in optimizer(SR.with_external_optimizer(target(both), true, :O3)).exec
        # (what is not optimized by LLVM, and what has no `opt` beside its `llc`, is as it was)
        @test optimizer(SR.with_external_optimizer(target(both), false, :O2)) === nothing
        @test optimizer(SR.with_external_optimizer(target(only_llc), true, :O2)) === nothing
        # (one that is there is not looked for again)
        @test SR.with_external_optimizer(made, true, :O3) === made
        # (the optimizer of the program is told the machine of the target, or of the host where the target has none that Julia's LLVM can make, and nothing where the `opt` is what knows the CPU)
        @test SR.optimizer_machine(made.static) === nothing
        @test SR.optimizer_machine(target(only_llc).static) == target(only_llc).static.codegen
        # (the IR and what a C compiler makes into code are not run through the `opt`: it is taken away, and the optimizer is told the generic machine instead)
        bare = SR.without_external_optimizer(made)
        @test optimizer(bare) === nothing && SR.optimizer_machine(bare.static) == made.static.codegen
        @test SR.without_external_optimizer(bare) === bare
        # (the target that Julia's LLVM has the code generator of has its own machine: nothing is added to it)
        host = SR.cross_target(SR.default_target().triple)
        @test SR.with_external_optimizer(host, true, :O2) === host
        @test SR.optimizer_machine(host.static) === host.static.machine
    end
end

# `vector_width`: the tuning features that make the vectorizer choose vectors of 128, 256 or 512 bits on x86-64
@testset "vector_width" begin
    SR = StaticRuntime
    x86 = SR.cross_target("x86_64-unknown-linux-gnu")
    features(width, target = x86) = SR.static_target(SR.with_vector_width(target, width)).machine.features
    @test SR.with_vector_width(x86, :auto) === x86
    @test occursin("+prefer-128-bit", features(128))
    @test occursin("+prefer-256-bit", features(256)) && !occursin("-prefer-256-bit", features(256))
    @test occursin("-prefer-256-bit", features(512)) && occursin("-prefer-128-bit", features(512)) && !occursin("+prefer", features(512))
    # (a copy: the target that was given keeps its features, and what it had is kept, before what is added, as the later of two says which)
    @test SR.static_target(x86).machine.features == ""
    @test startswith(features(512, SR.cross_target("x86_64-unknown-linux-gnu"; features = "+avx2")), "+avx2,")
    @test SR.static_target(SR.with_vector_width(x86, 512)).machine.cpu == SR.static_target(x86).machine.cpu
    # (it is a choice that x86-64 has: another architecture and a number that is not a width are refused)
    for triple in ("aarch64-unknown-linux-gnu", "wasm64-unknown-unknown")
        @test_throws ArgumentError SR.with_vector_width(SR.cross_target(triple), 512)
    end
    @test_throws ArgumentError SR.with_vector_width(x86, 100)
    @test_throws ArgumentError SR.with_vector_width(x86, :wide)
end
