# The programs that are made for each target, and the function that makes them (`build_programs`), for `test/cross/matrix/matrix.jl` and the tests (`test/cross/here.jl` and `cosmopolitan.jl`, which make the `quick` ones: see `Program` and `programs`).
# The programs print nothing that depends on the machine or on the time. A module of its own, so that what it defines (`opaque`) is not in the way of the tests'.

module CrossPrograms

using StaticRuntime, LinearAlgebra, Random

add_dispatch_candidates!(Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128, Float16, Float32, Float64, String, Char, Symbol, Bool, Nothing, Missing)
opaque(x::Int) = x + Int(time_ns() >> 63) # (a number that the compiler does not know: the top bit of the clock is zero)
opaque(x::Float64) = x + Float64(time_ns() >> 63)
opaque(x::Float32) = x + Float32(time_ns() >> 63)
opaque(x::String) = time_ns() >> 63 == 0 ? x : x * "!"

"""
    Program(name, run; quick = false, wasm = false)

A program that is made for the targets, and what it is for: `run` is the function that is made into one (see `StaticRuntime.make_main`).
* `quick`: one of each kind of program, which the tests make for the targets that they try (`targets.jl`, `cosmopolitan.jl`), and that take a few seconds for each target
* `wasm`: it is made for WebAssembly only: it takes long to make (each target has its own, and the native one to compare it with), and what it is for is the code that replaces the libraries, which a program for WebAssembly has to use
"""
struct Program
    name::String
    run::Function
    quick::Bool
    wasm::Bool
end
Program(name::AbstractString, run::Function; quick::Bool = false, wasm::Bool = false) = Program(String(name), run, quick, wasm)

const PROGRAMS = [
    Program("hello", () -> (println("hello, world"); 0); quick = true),
    Program("arithmetic", () -> (s = 0; for i in 1:opaque(1000); s += i * i % 7; end; println(s); 0); quick = true),
    Program("floats", () -> (x = opaque(2.5); println(sin(x), " ", exp(x), " ", x^3, " ", sqrt(x), " ", log(x), " ", atan(x, 2.0)); 0); quick = true),
    Program("strings", () -> (s = join(string.(1:opaque(5)), ","); println(uppercase(s), " ", length(s), " ", split(s, ",")); 0); quick = true),
    Program("collections", () -> (d = Dict{Int, String}(i => string(i^2) for i in 1:opaque(5)); println(sort(collect(d))); println(sum(length.(values(d)))); 0); quick = true),
    Program("structs", () -> (v = [(i, i / 2, "n$i") for i in 1:opaque(3)]; println(v); 0); quick = true),
    Program("caught", () -> (try; parse(Int, opaque("x")); catch e; showerror(STDERR, e); println(STDERR); end; println("after"); 0); quick = true),
    Program("churn", () -> (keep = Vector{Vector{Int}}(); s = 0; for i in 1:opaque(20000); x = fill(i, 100); s += x[50]; i % 1000 == 0 && push!(keep, x); end; println(s, " ", length(keep), " ", sum(sum, keep)); 0)),
    Program("int128", () -> (x = UInt128(opaque(123456789)) * UInt128(0x9e3779b97f4a7c15); y = x * x + UInt128(opaque(7)); z = Int128(y >> 3) * Int128(opaque(-5)); h = UInt64(0); for i in 1:opaque(1000); h = UInt64((UInt128(h + i) * 0xff51afd7ed558ccd) >> 64) ⊻ h; end; println(x, " ", y, " ", z, " ", h, " ", div(y, UInt128(opaque(1000003))), " ", rem(z, Int128(opaque(97)))); 0)),
    Program("half", () -> (n = opaque(5); h = [Float16(Float32(i) * 0.1f0 + 1f-6 * i^3) for i in 0:n*400]; println(sum(Float32, h), " ", reinterpret(UInt16, h[end]), " ", [reinterpret(UInt16, Float16(x)) for x in (1f-8, 6f-8, 6.1f-5, 65504f0, 65520f0, Inf32, -0f0, 3.1415927f0)], " ", Float32(Float16(opaque(65519f0)))); 0)),
    # (tasks, with `nthreads = 0`, which every target has: the order of the tasks that wait is not printed, as it is not Julia's there)
    Program("tasks", () -> (log = Int[]; a = @async push!(log, 1); b = @async push!(log, 2); push!(log, 0); wait(a); wait(b); println(log); println(fetch(@async sum(1:opaque(100)))); println(try; fetch(@async error("x")); catch e; e isa TaskFailedException; end); 0); quick = true),
    Program("task hand-offs", () -> (c = Channel{Int}(1); p = @async (for i in 1:opaque(1000); put!(c, i); end; close(c)); s = 0; for x in c; s += x; end; println(s); l = ReentrantLock(); n = Ref(0); ts = [@async (lock(l); try; n[] += 1; finally; unlock(l); end) for i in 1:opaque(50)]; foreach(wait, ts); println(n[]); 0); quick = true),
    Program("exit status", () -> (println("bye"); 3); quick = true),
    Program("memory", () -> (v = [Vector{Int}(undef, opaque(1000)) for _ in 1:opaque(200)]; println(length(v), " ", sum(length, v)); 0)),
    Program("files", () -> (f = tempname(); write(f, "abc"); println(read(f, String), " ", filesize(f), " ", isfile(f)); rm(f); println(isfile(f)); 0)),
    Program("file io", () -> (d = mktempdir(); f = joinpath(d, "lines.txt"); open(f, "w") do io; for i in 1:opaque(5); println(io, "line ", i, " ", i^2); end; end; open(f, "a") do io; print(io, "tail"); end; println(readlines(f)); println(filesize(f), " ", count(==('\n'), read(f, String))); g = joinpath(d, "moved.txt"); mv(f, g); println(isfile(f), isfile(g)); open(g) do io; println(readline(io)); seek(io, 5); println(read(io, 6)); println(position(io), " ", eof(io)); end; println(sort(readdir(d))); rm(d; recursive = true); println(ispath(d)); 0); quick = true),
    Program("file errors", () -> (d = mktempdir(); for f in (() -> open(joinpath(d, "missing")), () -> read(joinpath(d, "missing"), String), () -> mkdir(d), () -> rm(joinpath(d, "missing"))); try; f(); println("no error"); catch e; println(typeof(e), " ", sprint(showerror, e) == "" ? "empty" : "message"); end; end; try; open(joinpath(d, "missing")); catch e; println(e isa SystemError ? e.errnum : -1, " ", e isa SystemError ? Base.Libc.strerror(e.errnum) : ""); end; rm(d; recursive = true); 0)),
    Program("libm", () -> (x = opaque(0.5); println(round(ccall(:erfc, Float64, (Float64,), x), digits = 9), " ", round(ccall(:erf, Float64, (Float64,), x + 1.0), digits = 9), " ", round(ccall(:tgamma, Float64, (Float64,), x + 2.5), digits = 8), " ", round(ccall(:lgamma, Float64, (Float64,), x + 10.0), digits = 8), " ", round(ccall(:erfc, Float64, (Float64,), x + 3.0), sigdigits = 8)); 0)),
    Program("vectors", () -> (v = UInt8[(i * 37) % 251 for i in 1:opaque(1000)]; h = UInt32(0); for b in v; h = (h << 5 | h >> 27) ⊻ UInt32(b); end; println(sum(Int, v), " ", h, " ", round(sum(abs2, Float64.(v) ./ 7); digits = 6), " ", maximum(v), " ", count(>(100), v)); 0)),
    Program("linear algebra", () -> (A = [4.0 3 2; 6 3 opaque(1.0); 2 1 5]; b = [1.0, 2, 3]; S = [4.0 2 1; 2 5 3; 1 3 6]; r(x) = round.(x; digits = 9) .+ 0.0;
                                     println(r(A \ b), " ", r(inv(A)), " ", round(det(A); digits = 9), " ", r(cholesky(S) \ b), " ", r(A * S), " ", r(A' * b), " ", round(dot(b, A * b); digits = 9), " ", round(norm(A); digits = 9)); 0); quick = true),
    # (BLAS and LAPACK in Julia, for the targets that cannot load the host's; what is printed does not depend on the signs of vectors or the order of eigenvalues)
    Program("decompositions", () -> (a = [sin(i * j) + (i == j) for i in 1:7, j in 1:7]; a[1, 1] = opaque(a[1, 1]); r(x) = round(Int, 1e6 * x); F = qr(a); S = svd(a); E = eigen(a); H = schur(a);
                                     println(r(sum(F \ ones(7))), " ", r(norm(Matrix(F.Q) * F.R - a)), " ", r(sum(S.S)), " ", r(norm(S.U * Diagonal(S.S) * S.Vt - a)), " ", r(sum(abs, E.values)), " ", r(norm(a * E.vectors - E.vectors * Diagonal(E.values))),
                                             " ", r(norm(H.Z * H.T * H.Z' - a)), " ", r(sum(sqrt(a + 8I))), " ", r(sum(exp(a)))); 0); wasm = true),
    Program("file utilities", () -> (d = mktempdir(); f = joinpath(d, "t.txt"); touch(f); println(isfile(f), " ", filesize(f), " ", isreadable(f), iswritable(f)); open(f, "w") do io; print(io, "hello world"); end; open(f, "r+") do io; truncate(io, 5); end; println(read(f, String), " ", filesize(f)); println(isreadable(joinpath(d, "nope")), iswritable(joinpath(d, "nope"))); cd(d) do; println(isfile("t.txt")); end; touch(f); println(mtime(f) > 1.0e9); n = 0; for (k, v) in ENV; n += 1; end; println(n > 0, " ", length(ENV) == n, " ", length(gethostname()) > 0); rm(d; recursive = true); 0)),
    Program("random", () -> (rng = Xoshiro(42); println(rand(rng), " ", rand(rng, 1:100), " ", randn(rng) < 10); Random.seed!(7); println(rand(1:1000), " ", length(randstring(5))); Random.seed!(); println(0.0 <= rand() < 1.0, " ", rand(RandomDevice(), UInt8) >= 0x00); 0)),
    Program("default random numbers", () -> (a = rand(UInt64); b = rand(UInt64); x = rand(); println(a != b, " ", a != 0, " ", 0.0 < x < 1.0); 0)), # (seeded before `main`, not on the first use)
    Program("directory", () -> (d = mktempdir(); write(joinpath(d, "b"), "1"); write(joinpath(d, "a"), "2"); println(readdir(d)); rm(d; recursive = true); 0)),
    Program("environment", () -> (println(get(ENV, "STATIC_RUNTIME_CROSS_NO_SUCH_VARIABLE", "unset")); 0)),
    # (`echo`, `true` and `false` are not programs on Windows: `cmd /c` is, and writes a carriage return as well, which `strip` takes away)
    Program("process", () -> (say = StaticRuntime.program_system() isa StaticRuntime.Windows ? `cmd /c echo from a process` : `echo from a process`; run(pipeline(say; stdout = devnull)); println(strip(read(say, String)));
                              println(success(StaticRuntime.program_system() isa StaticRuntime.Windows ? `cmd /c exit 0` : `true`), success(StaticRuntime.program_system() isa StaticRuntime.Windows ? `cmd /c exit 1` : `false`)); 0)),
]

"""
    programs(; quick = false, wasm = true) -> Vector{Program}

The programs, all of them, or with `quick = true` the ones that the tests make; `wasm = false` leaves out the ones that are made for WebAssembly only.
"""
programs(; quick::Bool = false, wasm::Bool = true) = [p for p in PROGRAMS if (!quick || p.quick) && (wasm || !p.wasm)]

# the programs that the matrix makes for a target: the ones for WebAssembly only are made for it only
# (but not `process` for WebAssembly: its host cannot start a process, and `test/cross/wasm.jl` checks that such a program is refused)
programs_for(target) = programs_on(StaticRuntime.system_of(target))
programs_on(::StaticRuntime.WebAssembly) = [p for p in programs(; wasm = true) if p.name != "process"]
programs_on(::Any) = programs(; wasm = false)

# the function of a program of the list, by its name
program(name::AbstractString) = only(p for p in PROGRAMS if p.name == name).run

dirname_of(name) = replace(name, ' ' => '_')

"""
    build_programs(target, outdir; programs = programs_for(target), record = true) -> (built, refused)

Make each of the `programs` (a `Vector` of `Program`) for `target` (a `StaticTarget` of `cross_target`) as `<outdir>/<name>/exe` and, with `record`, run it natively (made for the host) to record what it should do:
`<outdir>/<name>/{stdout,stderr,status}`. `test/cross/check.jl` compares that with what the program does on a machine of the target. What the target does not have is refused when the program is made: such a program
is not one to check, and is in `refused`, with the reason.
"""
function build_programs(target, outdir::AbstractString; programs = programs_for(target), record::Bool = true)
    built, refused = String[], Pair{String, String}[]
    mkpath(outdir)
    for program in programs
        name = program.name
        dir = joinpath(outdir, dirname_of(name))
        mkpath(dir)
        main = StaticRuntime.make_main(program.run)
        entry = (Int, Ptr{Ptr{UInt8}})
        try
            compile_executable(main, entry, dir, "exe"; target)
        catch e
            # (a program that uses what the host's packages have for the host's system, which another target has not, is refused with a message; so is one that needs the Julia runtime, on a host whose code for it is not that of the other hosts)
            (e isa ArgumentError || e isa StaticRuntime.UnsupportedCodeError) || rethrow()
            push!(refused, name => (e isa ArgumentError ? first(split(e.msg, '\n')) : join(first(filter(!isempty, split(sprint(showerror, e), '\n')), 6), " ")))
            rm(dir; recursive = true)
            continue
        end
        if record
            # (the native program is what the others are compared with: a host that can not make it has nothing to compare the program for another target with)
            native = try
                compile_executable(main, entry, mktempdir(), "native")
            catch e
                (e isa ArgumentError || e isa StaticRuntime.UnsupportedCodeError) || rethrow()
                push!(refused, name => string("no program of this host to compare it with: ", first(split(e isa ArgumentError ? e.msg : sprint(showerror, e), '\n'))))
                rm(dir; recursive = true)
                continue
            end
            out, err = joinpath(dir, "stdout"), joinpath(dir, "stderr")
            p = run(ignorestatus(pipeline(`$native`; stdout = out, stderr = err)))
            write(joinpath(dir, "status"), string(p.exitcode))
        end
        push!(built, name)
    end
    return built, refused
end

end # module
