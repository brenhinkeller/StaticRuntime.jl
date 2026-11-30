
# a program for WebAssembly (wasm64): the module and its host are made with Julia's own LLVM and its `lld`; what it does is checked with Node.js 24 or later (`STATIC_RUNTIME_NODE`, the path of `node`; else fetched) where there is one
@testset "A program for WebAssembly" begin
    node = node_command() # (`STATIC_RUNTIME_NODE`, a `node` that is 24 or later, or the one of `NodeJS_24_jll`, fetched)
    node === nothing && @info "The programs for WebAssembly are not run: no Node.js 24 or later (`STATIC_RUNTIME_NODE`)"
    entry = (Int, Ptr{Ptr{UInt8}})
    # the module and its host are files of their own (`prog.wasm` and `prog.mjs`): what the program does is checked with the others, for every target (the loop above, and `test/cross/matrix.jl`)
    main = StaticRuntime.make_main(CrossPrograms.program("hello"))
    dir = mktempdir()
    wasm = Base.invokelatest(compile_executable, main, entry, dir, string(nameof(main)); target = "wasm64-unknown-unknown", filename = "prog", gc = false)
    @test endswith(wasm, "prog.wasm") && isfile(wasm) && isfile(joinpath(dir, "prog.mjs"))
    @test read(wasm)[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d] # \0asm
    # what the host does not have is refused when the program is made, with what it is (starting a process, here)
    spawn = StaticRuntime.make_main(() -> (run(`echo hi`); 0))
    err = try; Base.invokelatest(compile_executable, spawn, entry, mktempdir(), string(nameof(spawn)); target = "wasm64-unknown-unknown", gc = false); nothing; catch e; e; end
    @test err isa ArgumentError && occursin(r"`posix_spawn", err.msg) && occursin("a program for WebAssembly does not have", err.msg)
    # memory: the collector of the runtime is in a program for WebAssembly that needs it (one that allocates in a loop), and finds what is in use in the frames of the functions, where the
    # pointers that functions keep in locals are stored before a call that can collect (`spill_gc_roots!`)
    churn = StaticRuntime.make_main(CrossPrograms.program("churn"))
    collected = Base.invokelatest(compile_executable, churn, entry, mktempdir(), string(nameof(churn)); target = "wasm64-unknown-unknown", gc = true)
    @test read(collected)[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d]
    if node !== nothing
        native = Base.invokelatest(compile_executable, churn, entry, mktempdir(), string(nameof(churn)); filename = "native", gc = false)
        expected = run_program(`$native`)
        # (in stress mode: a collection every 3 allocations, and what is freed is overwritten, so a pointer that the collector does not find shows)
        for gc in (true, 3)
            dir = mktempdir()
            Base.invokelatest(compile_executable, churn, entry, dir, string(nameof(churn)); target = "wasm64-unknown-unknown", filename = "churn", gc)
            @test run_program(`$node $(joinpath(dir, "churn.mjs"))`) == expected
        end
        # (the memory has a limit: with the collector a program that allocates 180 MB in all fits in 32 MiB, and without it the program does not)
        long = StaticRuntime.make_main(() -> (keep = Vector{Vector{Int}}(); s = 0; for i in 1:opaque(200000); x = fill(i, 100); s += x[50]; i % 1000 == 0 && push!(keep, x); end; println(s, " ", length(keep), " ", sum(sum, keep)); 0))
        long_native = Base.invokelatest(compile_executable, long, entry, mktempdir(), string(nameof(long)); filename = "native", gc = false)
        long_expected = run_program(`$long_native`)
        for (gc, ok) in ((true, true), (false, false))
            dir = mktempdir()
            Base.invokelatest(compile_executable, long, entry, dir, string(nameof(long)); target = cross_target("wasm64-unknown-unknown"; cflags = `--max-memory=33554432`), filename = "long", gc)
            out, err, code = run_program(`$node $(joinpath(dir, "long.mjs"))`)
            @test ok ? (out, err, code) == long_expected : (code == 1 && occursin("Out of memory error", err))
        end
    end
    # (the memory has a limit, which the program meets as a native one does when the system has no more: "Out of memory error", status 1)
    if node !== nothing
        big = StaticRuntime.make_main(() -> (v = [zeros(UInt8, 10_000_000) for _ in 1:opaque(100)]; println(length(v)); 0))
        dir = mktempdir()
        Base.invokelatest(compile_executable, big, entry, dir, string(nameof(big)); target = cross_target("wasm64-unknown-unknown"; cflags = `--max-memory=67108864`), filename = "big", gc = false)
        out, err = tempname(), tempname()
        p = run(ignorestatus(pipeline(`$node $(joinpath(dir, "big.mjs"))`; stdout = out, stderr = err)))
        @test p.exitcode == 1 && occursin("Out of memory error", read(err, String)) && isempty(read(out, String))
    end
end


# A program for Windows: by the target, in the IR and with no tool that is not Julia (`output = :llvmir`: no code generator for x86-64 is needed, nor the libraries of MinGW-w64), and on any host
@testset "A program for Windows" begin
    triple = "x86_64-w64-mingw32"
    entry = (Int, Ptr{Ptr{UInt8}})
    ir(f) = (main = StaticRuntime.make_main(f); read(Base.invokelatest(compile_executable, main, entry, mktempdir(), string(nameof(main)); target = triple, output = :llvmir), String))
    text = ir(() -> (println("hello, ", opaque(6) * 7); try; parse(Int, opaque("x")); catch e; showerror(STDERR, e); println(STDERR); end; println(time_ns() > 0); 0))
    has(pattern) = occursin(pattern, text) # (so that a failure does not print all of the IR)
    @test has("target triple = \"x86_64-w64-windows-gnu\"") && !has("target datalayout")
    # `try` and `throw` are LLVM's own setjmp and longjmp, which keep five words, and not the `sigsetjmp` that the host's Julia has, which Windows has not (and its `_setjmp` is 256 bytes, which a handler is not)
    @test has("@llvm.eh.sjlj.setjmp") && has("@llvm.eh.sjlj.longjmp") && !has(r"@(sigsetjmp|siglongjmp|__sigsetjmp)\b")
    # (the buffer has the frame register and the stack pointer as well, which the throw puts back: the register that the code addresses its frame by, which on Windows is not `llvm.frameaddress`)
    @test has("movq %rbp, \$0") && has("@llvm.stacksave.p0") && !has("@llvm.frameaddress")
    # the standard streams are what `__iob_func()` has, and no global of macOS or Linux is left
    @test has("@__iob_func") && !has(r"@(__stdoutp|__stderrp|__stdinp|stdout|stderr|stdin)\b")
    # they are binary before the entry point runs: no line feed becomes a carriage return and a line feed
    @test all(has("call i32 @_setmode(i32 $fd, i32 32768)") for fd in 0:2)
    # the collector asks the system for the stack of the thread
    @test has("@GetCurrentThreadStackLimits") && !has(r"@(getrlimit|pthread_self|pthread_get_stackaddr_np|__libc_stack_end)\b")
    # the clock is the performance counter, and the time of day the file time of the system
    @test has("@QueryPerformanceCounter") && !has("@clock_gettime")
    # only what the C library of Windows has, or what is for it: none of what a program for it is refused for
    declared = String[m.captures[1] for m in eachmatch(r"^declare [^@\n]*@\"?([^\"(\s]+)"m, text)]
    @test isempty(intersect(declared, StaticRuntime.ONLY_POSIX)) && isempty(intersect(declared, ["__errno_location", "__error", "pthread_self"]))

    # the C library has not the 128-bit division, nor the conversions of `Float16` where the CPU has not them: the program has them (the conventions of the library calls of Windows: the code generator for it passes
    # the operands by address and takes the result from `xmm0`, and passes a `Float16` in `xmm0`)
    # (a dividend that is larger than 64 bits: the division of what was widened from 64 bits is made in 64)
    text = ir(() -> (x = (UInt128(opaque(1)) << 100) + UInt128(opaque(5)); y = UInt128(opaque(7)); s = Int128(x) * Int128(opaque(-3)); println(x ÷ y, " ", x % y, " ", s ÷ Int128(opaque(5)), " ", s % Int128(opaque(5)), " ", Float16(opaque(2.5f0)) * Float16(opaque(1.5f0))); 0))
    @test has(r"define [^\n]*<2 x i64> @__udivti3\(ptr %pa, ptr %pb\)") && has(r"define [^\n]*half @__truncsfhf2\(float") && has("___chkstk_ms:") # (the probe of the stack, in assembly that the module has)

    # the libraries to link with are found when the program is linked, and not when the target is made (nothing is fetched for IR and objects), and a program for the MSVC runtime is refused: it is linked with MinGW-w64's
    @test StaticRuntime.cross_target(triple).toolchain isa StaticRuntime.StaticCompiler.LLDToolchain && StaticRuntime.cross_target(triple).toolchain.sysroot === nothing
    @test StaticRuntime.cross_target(triple; sysroot = "/some/root").toolchain isa StaticRuntime.StaticCompiler.LLDToolchain
    @test StaticRuntime.cross_target("x86_64-pc-windows-msvc").toolchain isa StaticRuntime.NoLinker
end

# Files, directories, the environment and the system for Windows (src/overrides/windows.jl): the pure part, which is Julia code that runs here whatever the host is. The programs that use them, made for Windows, are in
# `test/cross/windows.jl` (they are the Cross tests: a program is made for the target there).
@testset "Files and processes for Windows" begin
    SR = StaticRuntime
    # UTF-8 and UTF-16: what Windows's functions take, and give
    for s in ("", "abc", "héllo wörld", "日本語/テスト.txt", "emoji 😀 and 𝄞", "C:\\Users\\x\\a b.txt")
        w = SR.wide_cstring(s)
        @test w[end] == 0 && SR.narrow_string(w) == s && SR.narrow_string(pointer(w), length(w) - 1) == s
    end
    @test SR.wide_cstring("😀") == UInt16[0xd83d, 0xde00, 0] && SR.wide_cstring("é") == UInt16[0x00e9, 0]
    @test SR.narrow_string(UInt16[0xd83d, 0x0041, 0]) == "\ufffdA" && SR.narrow_string(UInt16[0xdc00, 0]) == "\ufffd" # (half of a pair of surrogates)
    @test SR.windows_trimmed("a/b//") == "a/b" && SR.windows_trimmed("a\\b\\") == "a\\b" && SR.windows_trimmed("/") == "/" && SR.windows_trimmed("C:\\") == "C:\\" && SR.windows_trimmed("C:/") == "C:/" && SR.windows_trimmed("a") == "a"
    # the errors of Windows, as `errno`: the numbers of the C library of Windows (`ENOTEMPTY` is 41, and the numbers of the other systems are not)
    @test SR.windows_errno(UInt32(2)) == 2 && SR.windows_errno(UInt32(3)) == 2 && SR.windows_errno(UInt32(5)) == 13 && SR.windows_errno(UInt32(183)) == 17 && SR.windows_errno(UInt32(80)) == 17
    @test SR.windows_errno(UInt32(17)) == 18 && SR.windows_errno(UInt32(267)) == 20 && SR.windows_errno(UInt32(123)) == 22 && SR.windows_errno(UInt32(112)) == 28 && SR.windows_errno(UInt32(99999)) == 5
    SR.Runtime.with_target(:windows, :x86_64) do
        @test SR.windows_errno(UInt32(145)) == 41 && SR.errno_enotempty() == 41 && SR.errno_eloop() == 114
    end
    SR.Runtime.with_target(:linux, :x86_64) do
        @test SR.errno_enotempty() == 39 && SR.errno_eloop() == 40
    end
    SR.Runtime.with_target(:macos, :aarch64) do
        @test SR.errno_enotempty() == 66 && SR.errno_eloop() == 62
    end
    # `struct _stat64`, as the C library of Windows has it (the offsets are those of its header)
    buf = zeros(UInt8, 64)
    put(T, offset, x) = GC.@preserve buf unsafe_store!(Ptr{T}(pointer(buf) + offset), x)
    put(UInt32, 0, UInt32(2)); put(UInt16, 6, UInt16(0o100666)); put(Int16, 8, Int16(1)); put(Int64, 24, Int64(1234)); put(Int64, 32, Int64(1700000000)); put(Int64, 40, Int64(1700000100)); put(Int64, 48, Int64(1600000000))
    st = SR.windows_stat_fields("a.txt", buf)
    @test st.size == 1234 && st.mode == 0o100666 && isfile(st) && !isdir(st) && st.mtime == 1700000100.0 && st.ctime == 1600000000.0 && st.nlink == 1 && st.blksize == 4096 && st.blocks == 3 && st.ioerrno == 0
    put(UInt16, 6, UInt16(0o040777))
    @test isdir(SR.windows_stat_fields("d", buf))
    # an argument of a command line, as `CommandLineToArgvW` reads it back: quotes only where they are needed, and backslashes doubled before a quote
    q = SR.windows_quote_argument
    @test q("abc") == "abc" && q("") == "\"\"" && q("a b") == "\"a b\"" && q("a\\b") == "a\\b" && q("say \"hi\"") == "\"say \\\"hi\\\"\"" && q("a b\\") == "\"a b\\\\\"" && q("a\\\"b") == "\"a\\\\\\\"b\""
    # a mode of `fopen` is binary, a mode of `chmod` is whether the file can be written
    @test SR.windows_binary_mode("r") == "rb" && SR.windows_binary_mode("r+") == "r+b" && SR.windows_binary_mode("wb") == "wb" && SR.windows_binary_mode("a+") == "a+b"
    @test SR.windows_chmod_mode(0o644) == 0x180 && SR.windows_chmod_mode(0o444) == 0x100
end

# Programs for Windows that use files, directories, the environment, processes and the clock (src/overrides/windows.jl), made as the IR of the target, with the functions that they call: the wide ones of the C library and of
# Windows, and none that a program for Windows is refused for. Any host can do this (the IR is made, not linked or run: the programs are run on Windows by the matrix, `matrix.jl` and `run.jl`). The arguments are not constants (a
# constant is evaluated when the program is compiled, and what is wrong with a call is not seen).
@testset "Files and processes for Windows: compiled" begin
    SR = StaticRuntime
    # each in a program, and in the IR of it for the target
    entry = (Int, Ptr{Ptr{UInt8}})
    ir(f) = (main = StaticRuntime.make_main(f); read(Base.invokelatest(compile_executable, main, entry, mktempdir(), string(nameof(main)); target = "x86_64-w64-mingw32", output = :llvmir), String))
    programs = [
        "open with a mode"  => (["_wfopen", "fclose", "fwrite"],        () -> (open(opaque("a.txt"), "w") do io; write(io, "x"); end; 0)),
        "open with flags"   => (["_wopen", "_fdopen"],                  () -> (io = open(opaque("a.txt"); write = true, create = true, append = true); println(io, "x"); close(io); 0)),
        "read a file"       => (["_wopen", "_fdopen"],                  () -> (println(read(opaque("a.txt"), String)); 0)),
        "offsets of 64 bits" => (["_fseeki64", "_ftelli64"],            () -> (io = open(opaque("a.txt")); seek(io, 3); println(position(io), " ", filesize(io)); close(io); 0)),
        "stat"              => (["_wstat64"],                           () -> (println(isfile(opaque("a")), isdir(opaque("a")), filesize(opaque("a")), mtime(opaque("a"))); 0)),
        "ispath"            => (["_waccess"],                           () -> (println(ispath(opaque("a"))); 0)),
        "mkdir and rm"      => (["_wmkdir", "_wrmdir", "_wunlink"],     () -> (mkdir(opaque("d")); rm(opaque("d")); rm(opaque("f")); 0)),
        "readdir"           => (["FindFirstFileW", "FindNextFileW", "FindClose"], () -> (println(readdir(opaque("."))); 0)),
        "mv"                => (["MoveFileExW"],                        () -> (mv(opaque("a"), opaque("b"); force = true); 0)),
        "cd and pwd"        => (["_wchdir", "_wgetcwd"],                () -> (cd(opaque(".")); println(pwd()); 0)),
        "realpath"          => (["GetFullPathNameW"],                   () -> (println(realpath(opaque("."))); 0)),
        "chmod"             => (["_wchmod"],                            () -> (chmod(opaque("a"), 0o644); 0)),
        "temporary names"   => (["GetTempPathW", "SystemFunction036", "_waccess", "_wopen", "_wmkdir"], () -> (println(tempname()); (path, io) = mktemp(); close(io); println(mktempdir()); 0)),
        "the environment"   => (["_wgetenv", "_wputenv_s"],             () -> (ENV[opaque("A")] = opaque("b"); println(get(ENV, opaque("A"), "none"), haskey(ENV, opaque("A"))); delete!(ENV, opaque("A")); 0)),
        "sleep"             => (["Sleep"],                              () -> (sleep(0.01); 0)),
        "entropy"           => (["SystemFunction036"],                  () -> (x = Vector{UInt8}(undef, 8); Base.Libc.getrandom!(x); println(sum(x)); 0)),
        "processes"         => (["_wspawnvp", "_cwait", "_dup2", "_pipe", "_read"], () -> (run(`echo hi`); println(success(`true`), read(`echo a`, String)); 0)),
        "a process with an environment, a directory and redirects" => (["_wspawnvpe", "_wchdir", "_wopen", "_dup2"], () -> (run(pipeline(setenv(Cmd(`prog`; dir = opaque("d")), ["A=b"]); stdout = opaque("o.txt"), stderr = devnull)); run(pipeline(`prog`; stderr = Base.RawFD(1))); 0)),
    ]
    for (name, (wanted, f)) in programs
        @testset "$name" begin
            text = ir(f)
            declared = String[m.captures[1] for m in eachmatch(r"^declare [^@\n]*@\"?([^\"(\s]+)"m, text)]
            @test all(w in declared for w in wanted)
            # no function that a program for Windows is refused for (they are the POSIX ones, and the names of the other systems), and no call that is a type error that always throws (the argument of a call of a function of
            # Windows has to be of the type that is said: `Int32(0)::Int32`, and not `0::Int32`)
            @test isempty(intersect(declared, SR.ONLY_POSIX)) && isempty(intersect(declared, ["__errno_location", "__error", "pthread_self"]))
            @test !occursin("in ccall argument", text)
        end
    end
end

# What is for Windows is not in a program for another system: `target_windows()` is a constant while a program is compiled, so the code for Windows is not looked at for the others (and what it calls is not declared). The programs
# that use files, directories, the environment, time and the system (the functions that have code for Windows) are made for each of the other systems, and the IR has no name of Windows: its functions, the wide functions of its C library,
# and the code of `src/overrides/windows.jl`.
@testset "Nothing of Windows in a program for another system" begin
    windows_names = r"\b(_w[a-z]+\d*|Get[A-Z]\w*W|Find(First|Next)\w+|FindClose|MoveFileEx\w+|Sleep|SystemFunction036|__iob_func|_errno|_chsize_s|_fseeki64|_ftelli64|_fileno|_setmode|windows_\w+|win_\w+|wide_cstring|narrow_string|__p__\w+|llvm\.eh\.sjlj\.\w+|Free\w+StringsW|QueryPerformance\w+|kernel32|USERPROFILE)\b"
    entry = (Int, Ptr{Ptr{UInt8}})
    opaque(x::String) = time_ns() >> 63 == 0 ? x : x * "!"
    programs = [
        () -> (open(opaque("a.txt"), "w") do io; write(io, "x"); end; println(read(opaque("a.txt"), String), isfile(opaque("a")), filesize(opaque("a"))); rm(opaque("a.txt")); 0),
        () -> (println(readdir(opaque("."))); mkdir(opaque("d")); mv(opaque("d"), opaque("e")); cd(opaque(".")); println(pwd(), realpath(opaque("."))); chmod(opaque("e"), 0o700); touch(opaque("e")); 0),
        () -> (f = tempname(); (p, io) = mktemp(); close(io); println(f, mktempdir(), tempdir(), homedir()); 0),
        () -> (ENV[opaque("A")] = opaque("b"); println(get(ENV, opaque("A"), ""), haskey(ENV, opaque("A")), length(ENV), gethostname()); delete!(ENV, opaque("A")); 0),
        () -> (sleep(0.01); println(time(), time_ns()); x = Vector{UInt8}(undef, 8); Base.Libc.getrandom!(x); println(isreadable(opaque("a")), iswritable(opaque("a")), isexecutable(opaque("a"))); 0),
        () -> (io = open(opaque("a.txt"); write = true, create = true); println(io, 1); seek(io, 0); truncate(io, 1); println(position(io)); close(io); println(joinpath(opaque("a"), "b"), abspath(opaque("a"))); 0),
    ]
    for (system, target) in (("Linux", "x86_64-unknown-linux-gnu"), ("macOS", "x86_64-apple-macosx11.0.0"), ("WebAssembly", "wasm64-unknown-unknown"))
        found = Set{String}()
        for f in programs
            main = StaticRuntime.make_main(f)
            text = try
                read(Base.invokelatest(compile_executable, main, entry, mktempdir(), string(nameof(main)); target, output = :llvmir), String)
            catch e
                e isa ArgumentError || rethrow() # (what the target has not is refused: no IR to look at)
                continue
            end
            union!(found, (m.match for m in eachmatch(windows_names, text)))
        end
        @test isempty(found)
        isempty(found) || @info "Names of Windows in a program for $system" found
    end
end
