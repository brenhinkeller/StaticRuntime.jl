# `compile_shlib` for WebAssembly: library functions made into a library, and called from JavaScript (`check_library.mjs`)
module LibraryFunctions
total(x::Ptr{Float64}, n::Int) = (s = 0.0; for i in 1:n; s += unsafe_load(x, i); end; s)
function sorted!(x::Ptr{Float64}, n::Int)
    v = sort!([unsafe_load(x, i) for i in 1:n])
    for i in 1:n; unsafe_store!(x, v[i], i); end
    return nothing
end
function shout(s::Ptr{UInt8})
    text = uppercase(unsafe_string(s))
    println(text)
    return length(text)
end
even(x::Int32) = iseven(x)
# (state that stays between calls, and enough allocation that the collector runs)
const SEEN = Dict{Int, String}()
function remember(k::Int)
    for i in 1:20_000; join(string.(1:20)); end
    SEEN[k] = string(k)^3
    return sum(length, values(SEEN); init = 0)
end
checked(x::Float64) = x < 0 ? error("negative") : sqrt(x)
# functions of the page (`@jsimport`), which JavaScript gives when it loads the library
using StaticRuntime: @jsimport
@jsimport function progress(step::Int, total::Int, fraction::Float64)::Bool
    return true
end
@jsimport function narrow(a::Int8, b::UInt16, c::Bool, x::Float32)::Int32
    return Int32(0)
end
@jsimport function done()::Nothing
end
function steps(n::Int)
    i = 0
    while i < n
        i += 1
        progress(i, n, i / n) || break
    end
    done()
    return i
end
narrowed(x::Int) = narrow((-x) % Int8, 0xffff, true, 1.5f0)
@jsimport function path(t::Vector{Float64}, steps::Vector{Int64}, flags::Vector{Bool}, small::Vector{Float32}, label::String)::Nothing
end
function send(n::Int)
    t = [i / 2 for i in 1:n]
    path(t, collect(1:n), [isodd(i) for i in 1:n], Float32[i for i in 1:n], "påth " * string(n))
    t[1:min(n, 1)] .= -1.0 # (what the page was given is a copy)
    path(t, Int64[], Bool[], Float32[], "")
    return nothing
end
# arrays and strings that the page returns
@jsimport function samples(n::Int)::Vector{Float64}
    return zeros(n)
end
@jsimport function counts(n::Int)::Vector{Int32}
    return Int32[]
end
@jsimport function flags()::Vector{Bool}
    return Bool[]
end
@jsimport function greeting(name::String)::String
    return "hello " * name
end
function fetched(n::Int)
    x = samples(n)
    c = counts(n)
    f = flags()
    s = greeting("wörld")
    return round(Int, 1000 * sum(x)) + 1_000_000 * sum(c) + 100_000_000 * count(f) + 1_000_000_000 * ncodeunits(s) + 10 * length(samples(0)) + length(c) * 10^12
end
const LIBRARY = [(send, (Int,)), (fetched, (Int,)), (steps, (Int,)), (narrowed, (Int,)), (total, (Ptr{Float64}, Int)), (sorted!, (Ptr{Float64}, Int)), (shout, (Ptr{UInt8},)), (even, (Int32,)), (remember, (Int,)), (checked, (Float64,))]
end

module LibraryThreads
function par_sum(n::Int)
    v = zeros(Int, n)
    Threads.@threads for i in 1:n
        v[i] = i
    end
    return sum(v)
end
# (how many of the tasks ran on one of the threads: which one is not said, as a thread that has nothing to run takes the tasks of the others)
spawned_ids(n::Int) = sum(t -> Int(1 <= fetch(t)::Int <= Threads.nthreads()), [Threads.@spawn Threads.threadid() for _ in 1:n])
end

# the library of the Bonito example (`examples/bonito`, a script that `WasmLibrary` reads): the samples that it writes into an array of the page

@testset "The library of the Bonito example" begin
    library = WasmLibrary(joinpath(@__DIR__, "..", "..", "examples", "bonito", "wave.jl"))
    dir = library.directory
    @test library.name == "wave"
    @test all(isfile, values(StaticRuntime.files(library)))
    @test_throws ArgumentError WasmLibrary(joinpath(@__DIR__, "js", "check_worker.mjs"), "x")
    node = node_command()
    if node !== nothing
        write(joinpath(dir, "check.mjs"), """
            import { load } from './wave.mjs';
            const wave = await load();
            const samples = new Float64Array(640);
            wave.wave_(samples, 640, 5.0, 2.0);
            console.log(samples[10], samples[100], samples[300]);
            """)
        want = join([exp(-2 * (i - 1) / 640) * sin(2pi * 5 * (i - 1) / 640) for i in (11, 101, 301)], " ")
        got = split(readchomp(`$node $(joinpath(dir, "check.mjs"))`))
        @test all(isapprox.(parse.(Float64, got), parse.(Float64, split(want)); atol = 1e-12))
        # random calls, in Julia and in Node (`compare_library`): the library does what its Julia code does, and a function that is not the compiled one is found
        @test isempty(compare_library(library; trials = 10, rtol = 0, runner = node))
        other!(p::Ptr{Float64}, n::Int, a::Float64, b::Float64) = (for i in 1:n; unsafe_store!(p, a * i + b, i); end; nothing)
        wrong = StaticRuntime.WasmLibrary(Val(:made), library.name, library.directory, [(other!, (Ptr{Float64}, Int, Float64, Float64))])
        @test length(compare_library(wrong; trials = 3, runner = node)) == 3
    end
end

@testset "A library for a page" begin
    dir = mktempdir()
    wasm = compile_shlib(LibraryFunctions.LIBRARY, dir, "library"; target = "wasm64-unknown-unknown")
    @test isfile(wasm) && isfile(joinpath(dir, "library.browser.mjs"))
    # the declarations for TypeScript, which say what each function takes and gives (as `toWasm` and `fromWasm` of `runtime/wasm/library.js` do), and the `package.json` that maps the names of a package to the files
    browser_types = read(joinpath(dir, "library.browser.d.mts"), String)
    @test occursin("total(x: Float64Array | bigint | null, n: number | bigint): number;", browser_types)
    @test occursin("sorted_(x: Float64Array | bigint | null, n: number | bigint): void;", browser_types)
    @test occursin("shout(s: Uint8Array | string | bigint | null): number | bigint;", browser_types)
    @test occursin("even(x: number): boolean;", browser_types)
    @test occursin("export function load(", browser_types)
    @test occursin("total(x: Float64Array | bigint | null, n: number | bigint): Promise<{ value: number; seconds: number }>;", read(joinpath(dir, "library.worker.d.mts"), String))
    @test occursin("bind(name: string, args: unknown[]", read(joinpath(dir, "library.worker.d.mts"), String))
    @test occursin("export function load(options?", read(joinpath(dir, "library.d.mts"), String))
    package = read(joinpath(dir, "package.json"), String)
    @test occursin("\"type\": \"module\"", package)
    # (the files that it names: the keys of `exports` such as "./worker" are not)
    named = [m.captures[1] for m in eachmatch(r"\"\./([^\"*]+\.[a-z]+)\"", package)]
    @test !isempty(named) && all(f -> isfile(joinpath(dir, f)), named)
    node = node_command()
    if node !== nothing
        @test readchomp(ignorestatus(`$node $(joinpath(@__DIR__, "js", "check_library.mjs")) $(joinpath(dir, "library.mjs"))`)) |> output -> endswith(output, "ok")
        # the worker that is written with it, and the client of it that a page has (`check_worker.mjs`)
        worker = read(joinpath(dir, "library.worker.mjs"), String)
        @test occursin("\"total\": 2", worker) && occursin("\"shout\": 1", worker) && !occursin("__NAME__", worker) && !occursin("__EXPORTS__", worker)
        @test readchomp(ignorestatus(`$node $(joinpath(@__DIR__, "js", "check_worker.mjs")) $(joinpath(dir, "library.worker.mjs"))`)) |> output -> endswith(output, "ok")
    end
    # a library that has threads (`nthreads`): its own workers, which what calls it does not know of (`@threads` and `@spawn` in its functions run on them)
    if node !== nothing
        tdir = mktempdir()
        compile_shlib([(LibraryThreads.par_sum, (Int,)), (LibraryThreads.spawned_ids, (Int,))], tdir, "threaded"; target = "wasm64-unknown-unknown", nthreads = 4)
        @test occursin("const NTHREADS = 4;", read(joinpath(tdir, "threaded.browser.mjs"), String))
        write(joinpath(tdir, "call.mjs"), "import { load } from './threaded.mjs'; const lib = await load(); console.log(lib.par_sum(1000), lib.spawned_ids(3), lib.par_sum(10));")
        @test readchomp(`$node $(joinpath(tdir, "call.mjs"))`) == "500500 3 55"
        # and the same through the client that a page has, which runs it in a worker
        check = joinpath(@__DIR__, "js", "check_threaded_worker.mjs")
        @test readchomp(ignorestatus(`$node $check $(joinpath(tdir, "threaded.worker.mjs"))`)) == "500500 3 55\nleft after calls that did not keep: 0"
    end
    # in ordinary Julia the body of a function of `@jsimport` is run
    @test LibraryFunctions.steps(4) == 4 && LibraryFunctions.narrowed(1) == 0
    @test_throws ArgumentError @eval @jsimport function takes_a_dict(d::Dict{Int, Int})::Nothing end
    @test_throws ArgumentError @eval @jsimport function returns_a_dict(n::Int)::Dict{Int, Int} end
    @test LibraryFunctions.greeting("x") == "hello x" && LibraryFunctions.samples(2) == zeros(2)
    # what JavaScript could not give or take is refused, with the reason
    @test_throws "can not take" compile_shlib(length, (String,), dir, "refused"; target = "wasm64-unknown-unknown")
    @test_throws "can not return" compile_shlib(string, (Int,), dir, "refused"; target = "wasm64-unknown-unknown")
end

# The `fma` of the host for WebAssembly, which works in doubles where it can, against the one that works with integers
@testset "fma of the WebAssembly host" begin
    node = node_command()
    if node === nothing
        @info "skipped: no Node.js"
    else
        host = read(joinpath(pkgdir(StaticRuntime), "src", "runtime", "wasm", "core.js"), String)
        functions = host[findfirst("function decodeDouble", host)[1]:findfirst("const cMax", host)[1]-1]
        check = functions * raw"""
        const D = new DataView(new ArrayBuffer(8));
        const bits = () => { D.setUint32(0, Math.random() * 2**32); D.setUint32(4, Math.random() * 2**32); return D.getFloat64(0); };
        const any = (s) => (Math.random() < 0.5 ? -1 : 1) * (1 + Math.random()) * 2 ** Math.floor((Math.random() - 0.5) * s);
        // (few digits, so that results are often halfway between two doubles)
        const few = () => (Math.random() < 0.5 ? -1 : 1) * (1 + Math.floor(Math.random() * 64) / 64 + (Math.random() < 0.5 ? 2 ** -52 : 0) + (Math.random() < 0.5 ? 2 ** -27 : 0)) * 2 ** Math.floor(Math.random() * 8);
        let bad = 0;
        const check = (a, b, c) => { if (!Object.is(fma(a, b, c), exactFma(a, b, c))) bad++; };
        for (let i = 0; i < 20000; i++) {
          const a = any(40), b = any(40);
          check(any(60), any(60), any(120)); check(a, b, -(a * b)); check(a, b, any(4) * a * b * 2 ** -53);
          check(few(), few(), few()); check(few(), few(), few() * 2 ** -53); check(any(900), any(900), any(1800)); check(bits(), bits(), bits());
        }
        for (const a of [0, -0, 1, -1, Infinity, NaN, 5e-324, 1.7976931348623157e308]) for (const b of [0, -0, 1, -1, Infinity, 3]) for (const c of [0, -0, 1, -1, Infinity, NaN]) check(a, b, c);
        process.stdout.write(String(bad));
        """
        script = joinpath(mktempdir(), "fma.js")
        write(script, check)
        @test read(`$node $script`, String) == "0"
    end
end

# Whether there is `fma` is asked of the target, not of the machine that compiles: WebAssembly has none, so Julia's code
# for `^`, `log`, ... takes the ways that do without, and not `fma` of the math library, which the host has in JavaScript
cross_powers(x::Float64, y::Float64) = x^y + log(x) + exp(y) + muladd(x, y, x)
@testset "No calls of `fma` for WebAssembly" begin
    text = Ref("")
    compile_shlib([(cross_powers, (Float64, Float64))], mktempdir(), "powers"; target = "wasm64-unknown-unknown",
                  inspect_llvm = mod -> (text[] = string(mod)))
    @test occursin("cross_powers", text[])
    @test !occursin(r"call [^\n]*@fma[\.\(]", text[])
    # (the instruction of fused multiply-add is `llvm.fma` for the relaxed SIMD of WebAssembly, which is on unless `STATIC_RUNTIME_WASM_RELAXED_FMA=0`, and not for Julia's software one)
    StaticRuntime.relaxed_fma_requested() || @test !occursin(r"call [^\n]*@llvm\.fma[\.\(]", text[])
end

# The `fma` of a loop that is vectorized is `llvm.fma.v2f64`, which is also `relaxed_madd` (and not a call of `fma` for each element, which is a call into JavaScript)
function cross_fma_loop(p::Ptr{Float64}, q::Ptr{Float64}, n::Int)
    for i in 1:n
        unsafe_store!(p, fma(unsafe_load(p, i), unsafe_load(q, i), 1.0), i)
    end
    return 0
end
StaticRuntime.relaxed_fma_requested() && @testset "fma of a vectorized loop for WebAssembly" begin
    wasm = compile_shlib([(cross_fma_loop, (Ptr{Float64}, Ptr{Float64}, Int))], mktempdir(), "fma_loop"; target = "wasm64-unknown-unknown", optimize = true)
    # (a call of `fma` of the host is an import of the module, whose name is in it)
    @test !occursin("fma", String(read(wasm)))
end

# `reassoc` is on with `optimize` for WebAssembly as well: the engine does not reorder the sum of a loop, and it is vectorized (two or four numbers in a `v128`) only if LLVM may do it
cross_plain_sum(x::Vector{Float64}) = (s = 0.0; for v in x; s += v; end; s)
@testset "reassoc vectorizes a sum for WebAssembly" begin
    sum_ir(; kwargs...) = String(read(compile_executable(StaticRuntime.make_main(() -> (println(cross_plain_sum(fill(opaque(0.5), 1000))); 0)), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p";
                                                       target = "wasm64-unknown-unknown", output = :llvmir, optimize = true, kwargs...)))
    vector_adds(text) = occursin(r"= fadd [a-z ]*<2 x double>", text) # (the ordered sum of `reassoc = false` is `llvm.vector.reduce.fadd`, which is not this)
    @test vector_adds(sum_ir())
    @test !vector_adds(sum_ir(reassoc = false))
    @test vector_adds(sum_ir(ffp_contract = true, wide_rng = true)) # (asked for: made, and not refused)
    # (`:O2` is the optimizer of LLVM and not the options that change the results: the sum is in the order of the program, and is vectorized where `reassoc` is asked for)
    @test !vector_adds(sum_ir(optimize = :O2)) && vector_adds(sum_ir(optimize = :O2, reassoc = true))
    # (`optimize = :wasm` is only `wasm-opt`: the options that follow the optimizer of LLVM are off, so the sum is not vectorized, and the module is the one that `wasm-opt` makes of it)
    @test !vector_adds(sum_ir(optimize = :wasm))
end

# `optimize = true` has `wasm-opt` optimize the module (here, a script that stands in for it and keeps the arguments, and then the one of `Binaryen_jll`, which has to make a module that runs): it is given the module
# and replaces it with what it writes, and where there is none the module is as it was linked
cross_sum(p::Ptr{Float64}, n::Int) = (s = 0.0; for i in 1:n; s += unsafe_load(p, i); end; s)
Sys.iswindows() || @testset "wasm-opt for WebAssembly" begin
    dir = mktempdir()
    script = joinpath(dir, "fake-wasm-opt")
    write(script, """#!/bin/sh
        echo "\$@" > "$dir/arguments"
        for a in "\$@"; do [ "\$p" = "-o" ] && out="\$a"; p="\$a"; done
        printf 'optimized' > "\$out"
        """)
    chmod(script, 0o755)
    withenv("STATIC_RUNTIME_WASM_OPT" => script) do
        wasm = compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown")
        @test read(wasm, String) != "optimized" && !isfile(joinpath(dir, "arguments"))
        wasm = compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = true)
        @test read(wasm, String) == "optimized"
        rm(joinpath(dir, "arguments"))
        compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = :llvm)
        @test !isfile(joinpath(dir, "arguments"))
        @test read(compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = :wasm), String) == "optimized"
        @test_throws ArgumentError compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = :both)
        @test occursin("-O1", read(joinpath(dir, "arguments"), String)) && occursin("--enable-memory64", read(joinpath(dir, "arguments"), String))
    end
    withenv("STATIC_RUNTIME_WASM_OPT" => joinpath(dir, "none")) do
        wasm = @test_logs (:warn, r"not a program") compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = true)
        @test read(wasm, String) != "optimized"
    end
    withenv("STATIC_RUNTIME_WASM_OPT" => nothing) do
        # (`wasm-opt` does not make the module larger than what it is given: `optimize = :llvm` is the optimizer of LLVM alone, which `optimize = true` is followed by `wasm-opt` for)
        plain = compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = :llvm)
        wasm = compile_shlib([(cross_sum, (Ptr{Float64}, Int))], mktempdir(), "sum"; target = "wasm64-unknown-unknown", optimize = true)
        @test read(wasm)[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d]
        @test filesize(wasm) <= filesize(plain)
    end
end

# `bcmp` is what LLVM makes of a `memcmp` whose result is only compared with zero (which it does for some versions of Julia and some code): the host has it
bytes_equal(a::Ptr{UInt8}, b::Ptr{UInt8}, n::Int) = ccall(:bcmp, Cint, (Ptr{UInt8}, Ptr{UInt8}, Csize_t), a, b, n) == 0 ? 1 : 0
@testset "bcmp for WebAssembly" begin
    wasm = compile_shlib([(bytes_equal, (Ptr{UInt8}, Ptr{UInt8}, Int))], mktempdir(), "bcmp"; target = "wasm64-unknown-unknown")
    @test isfile(wasm)
end

# A `musttail` call (as the stubs of `ccall` have in some versions of Julia) needs the feature `tail-call` of WebAssembly, which the modules do not ask of the engine: it is made a plain call
@testset "musttail calls for WebAssembly" begin
    LLVM.@dispose ctx = LLVM.Context() begin
        mod = parse(LLVM.Module, """
            declare i64 @callee(i64)
            define i64 @stub(i64 %x) {
              %r = musttail call i64 @callee(i64 %x)
              ret i64 %r
            }""")
        StaticRuntime.clear_musttail!(mod)
        has_musttail, has_call = mentions(mod, "musttail"), mentions(mod, "call i64 @callee")
        @test !has_musttail
        @test has_call
        LLVM.dispose(mod)
    end
end

# `rand()` in a library is seeded from the host's entropy when the library is loaded (the constructor that `rng_seed_ir` makes, which `__static_init` runs), and not zero: each load has numbers of its own
cross_random(n::Int) = rand(Int) + n
cross_random_spawned(n::Int) = fetch(Threads.@spawn(rand(Int))::Task)::Int + n
@testset "Random numbers of a library for WebAssembly" begin
    node = node_command()
    if node !== nothing
        for (nthreads, f) in ((0, cross_random), (4, cross_random_spawned))
            dir = mktempdir()
            compile_shlib([(f, (Int,))], dir, "random"; target = "wasm64-unknown-unknown", nthreads)
            write(joinpath(dir, "call.mjs"), "import { load } from './random.mjs'; const a = await load(); const b = await load(); const x = [a.$(nameof(f))(0), a.$(nameof(f))(0), b.$(nameof(f))(0)]; console.log(x.every(v => v !== 0n) && new Set(x).size === 3 ? 'ok' : 'FAILED ' + x);")
            @test readchomp(`$node $(joinpath(dir, "call.mjs"))`) == "ok"
        end
    end
end
