# The programs that are made for each target, and the function that makes them (`build_programs`), for `test/cross/build.jl`, `test/cross/matrix.jl` and the tests (`test/cross/here.jl`, which makes the `QUICK` ones).
# The programs print nothing that depends on the machine or on the time. A module of its own, so that what it defines (`opaque`) is not in the way of the tests'.

module CrossPrograms

using StaticRuntime, LinearAlgebra, Random

add_dispatch_candidates!(Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128, Float16, Float32, Float64, String, Char, Symbol, Bool, Nothing, Missing)
opaque(x::Int) = x + Int(time_ns() >> 63) # (a number that the compiler does not know: the top bit of the clock is zero)
opaque(x::Float64) = x + Float64(time_ns() >> 63)
opaque(x::Float32) = x + Float32(time_ns() >> 63)
opaque(x::String) = time_ns() >> 63 == 0 ? x : x * "!"

const PROGRAMS = [
    "hello"       => () -> (println("hello, world"); 0),
    "arithmetic"  => () -> (s = 0; for i in 1:opaque(1000); s += i * i % 7; end; println(s); 0),
    "floats"      => () -> (x = opaque(2.5); println(sin(x), " ", exp(x), " ", x^3, " ", sqrt(x), " ", log(x), " ", atan(x, 2.0)); 0),
    "strings"     => () -> (s = join(string.(1:opaque(5)), ","); println(uppercase(s), " ", length(s), " ", split(s, ",")); 0),
    "collections" => () -> (d = Dict{Int,String}(i => string(i^2) for i in 1:opaque(5)); println(sort(collect(d))); println(sum(length.(values(d)))); 0),
    "structs"     => () -> (v = [(i, i / 2, "n$i") for i in 1:opaque(3)]; println(v); 0),
    "caught"      => () -> (try; parse(Int, opaque("x")); catch e; showerror(STDERR, e); println(STDERR); end; println("after"); 0),
    "churn"       => () -> (keep = Vector{Vector{Int}}(); s = 0; for i in 1:opaque(20000); x = fill(i, 100); s += x[50]; i % 1000 == 0 && push!(keep, x); end; println(s, " ", length(keep), " ", sum(sum, keep)); 0),
    "int128"      => () -> (x = UInt128(opaque(123456789)) * UInt128(0x9e3779b97f4a7c15); y = x * x + UInt128(opaque(7)); z = Int128(y >> 3) * Int128(opaque(-5)); h = UInt64(0); for i in 1:opaque(1000); h = UInt64((UInt128(h + i) * 0xff51afd7ed558ccd) >> 64) ⊻ h; end; println(x, " ", y, " ", z, " ", h, " ", div(y, UInt128(opaque(1000003))), " ", rem(z, Int128(opaque(97)))); 0),
    "half"        => () -> (n = opaque(5); h = [Float16(Float32(i) * 0.1f0 + 1f-6 * i^3) for i in 0:n*400]; println(sum(Float32, h), " ", reinterpret(UInt16, h[end]), " ", [reinterpret(UInt16, Float16(x)) for x in (1f-8, 6f-8, 6.1f-5, 65504f0, 65520f0, Inf32, -0f0, 3.1415927f0)], " ", Float32(Float16(opaque(65519f0)))); 0),
    "exit status" => () -> (println("bye"); 3),
    "memory"      => () -> (v = [Vector{Int}(undef, opaque(1000)) for _ in 1:opaque(200)]; println(length(v), " ", sum(length, v)); 0),
    "files"       => () -> (f = tempname(); write(f, "abc"); println(read(f, String), " ", filesize(f), " ", isfile(f)); rm(f); println(isfile(f)); 0),
    "file io"     => () -> (d = mktempdir(); f = joinpath(d, "lines.txt"); open(f, "w") do io; for i in 1:opaque(5); println(io, "line ", i, " ", i^2); end; end; open(f, "a") do io; print(io, "tail"); end; println(readlines(f)); println(filesize(f), " ", count(==('\n'), read(f, String))); g = joinpath(d, "moved.txt"); mv(f, g); println(isfile(f), isfile(g)); open(g) do io; println(readline(io)); seek(io, 5); println(read(io, 6)); println(position(io), " ", eof(io)); end; println(sort(readdir(d))); rm(d; recursive = true); println(ispath(d)); 0),
    "file errors" => () -> (d = mktempdir(); for f in (() -> open(joinpath(d, "missing")), () -> read(joinpath(d, "missing"), String), () -> mkdir(d), () -> rm(joinpath(d, "missing"))); try; f(); println("no error"); catch e; println(typeof(e), " ", sprint(showerror, e) == "" ? "empty" : "message"); end; end; try; open(joinpath(d, "missing")); catch e; println(e isa SystemError ? e.errnum : -1, " ", e isa SystemError ? Base.Libc.strerror(e.errnum) : ""); end; rm(d; recursive = true); 0),
    "libm"        => () -> (x = opaque(0.5); println(round(ccall(:erfc, Float64, (Float64,), x), digits = 9), " ", round(ccall(:erf, Float64, (Float64,), x + 1.0), digits = 9), " ", round(ccall(:tgamma, Float64, (Float64,), x + 2.5), digits = 8), " ", round(ccall(:lgamma, Float64, (Float64,), x + 10.0), digits = 8), " ", round(ccall(:erfc, Float64, (Float64,), x + 3.0), sigdigits = 8)); 0),
    "vectors"     => () -> (v = UInt8[(i * 37) % 251 for i in 1:opaque(1000)]; h = UInt32(0); for b in v; h = (h << 5 | h >> 27) ⊻ UInt32(b); end; println(sum(Int, v), " ", h, " ", round(sum(abs2, Float64.(v) ./ 7); digits = 6), " ", maximum(v), " ", count(>(100), v)); 0),
    "linear algebra" => () -> (A = [4.0 3 2; 6 3 opaque(1.0); 2 1 5]; b = [1.0, 2, 3]; S = [4.0 2 1; 2 5 3; 1 3 6]; r(x) = round.(x; digits = 9) .+ 0.0;
                               println(r(A \ b), " ", r(inv(A)), " ", round(det(A); digits = 9), " ", r(cholesky(S) \ b), " ", r(A * S), " ", r(A' * b), " ", round(dot(b, A * b); digits = 9), " ", round(norm(A); digits = 9)); 0),
    "file utilities" => () -> (d = mktempdir(); f = joinpath(d, "t.txt"); touch(f); println(isfile(f), " ", filesize(f), " ", isreadable(f), iswritable(f)); open(f, "w") do io; print(io, "hello world"); end; open(f, "r+") do io; truncate(io, 5); end; println(read(f, String), " ", filesize(f)); println(isreadable(joinpath(d, "nope")), iswritable(joinpath(d, "nope"))); cd(d) do; println(isfile("t.txt")); end; touch(f); println(mtime(f) > 1.0e9); n = 0; for (k, v) in ENV; n += 1; end; println(n > 0, " ", length(ENV) == n, " ", length(gethostname()) > 0); rm(d; recursive = true); 0),
    "random"      => () -> (rng = Xoshiro(42); println(rand(rng), " ", rand(rng, 1:100), " ", randn(rng) < 10); Random.seed!(7); println(rand(1:1000), " ", length(randstring(5))); Random.seed!(); println(0.0 <= rand() < 1.0, " ", rand(RandomDevice(), UInt8) >= 0x00); 0),
    "directory"   => () -> (d = mktempdir(); write(joinpath(d, "b"), "1"); write(joinpath(d, "a"), "2"); println(readdir(d)); rm(d; recursive = true); 0),
    "environment" => () -> (println(get(ENV, "STATIC_RUNTIME_CROSS_NO_SUCH_VARIABLE", "unset")); 0),
    # (`echo`, `true` and `false` are not programs on Windows: `cmd /c` is, and writes a carriage return as well, which `strip` takes away)
    "process"     => () -> (say = StaticRuntime.program_system() isa StaticRuntime.Windows ? `cmd /c echo from a process` : `echo from a process`; run(pipeline(say; stdout = devnull)); println(strip(read(say, String)));
                            println(success(StaticRuntime.program_system() isa StaticRuntime.Windows ? `cmd /c exit 0` : `true`), success(StaticRuntime.program_system() isa StaticRuntime.Windows ? `cmd /c exit 1` : `false`)); 0),
]

# the ones that the tests make: a program of each kind, which takes a few seconds for each target
const QUICK = ["hello", "arithmetic", "floats", "strings", "collections", "structs", "caught", "exit status", "file io"]

# a program of the list, by its name
program(name::AbstractString) = last(only(p for p in PROGRAMS if first(p) == name))

dirname_of(name) = replace(name, ' ' => '_')

"""
    build_programs(target, outdir; programs = PROGRAMS, record = true) -> (built, refused)

Make each of the `programs` for `target` (a `StaticTarget` of `cross_target`) as `<outdir>/<name>/exe` and, with `record`, run it natively (made for the host) to record what it should do:
`<outdir>/<name>/{stdout,stderr,status}`. `test/cross/check.jl` compares that with what the program does on a machine of the target. What the target does not have is refused when the program is made: such a program
is not one to check, and is in `refused`, with the reason.
"""
function build_programs(target, outdir::AbstractString; programs = PROGRAMS, record::Bool = true)
    built, refused = String[], Pair{String,String}[]
    mkpath(outdir)
    for (name, f) in programs
        dir = joinpath(outdir, dirname_of(name))
        mkpath(dir)
        main = StaticRuntime.make_main(f)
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
            # (on Windows the native `half` has been wrong on some CPUs: say what it depends on, in the log)
            name == "half" && Sys.iswindows() && try; half_diagnostics(f); catch e; println("HALFDIAG failed: ", sprint(showerror, e)); end
        end
        push!(built, name)
    end
    return built, refused
end

"""
    half_diagnostics(f)

What decides the answers of the `half` program (conversions to and from `Float16`) on a host: the CPU that the code is made for. Makes it for the host's own target with the CPU of the host, with the generic CPU, with the
features of the host without `f16c` (so that the conversions are calls that the program defines), and without the `avx512` ones, and prints what each prints, next to what Julia itself prints.
"""
function half_diagnostics(f)
    SC = StaticRuntime.StaticCompiler
    LLVM = StaticRuntime.LLVM
    main = StaticRuntime.make_main(f)
    entry = (Int, Ptr{Ptr{UInt8}})
    triple = SC.target_triple(SC.StaticTarget())
    cpu = LLVM.host_cpu_name()
    features = LLVM.host_cpu_features()
    without(fs, pattern) = join((occursin(pattern, x) ? string("-", lstrip(x, ['+', '-'])) : x for x in split(fs, ',') if !isempty(x)), ',')
    println("HALFDIAG host: ", triple, " cpu ", cpu, "\nHALFDIAG features: ", features)
    t = StaticRuntime.default_target()
    println("HALFDIAG default_target(): ", typeof(t), " toolchain ", typeof(SC.toolchain(t.static)), " retargeted ", SC.is_retargeted(t.static), " is_cross ", StaticRuntime.is_cross(t),
            "\nHALFDIAG resolve_target(host triple): ", typeof(StaticRuntime.resolve_target(triple)), "; StaticTarget() toolchain field: ", typeof(SC.StaticTarget().toolchain))
    # (what Julia itself prints: the function run here)
    reference = mktemp() do path, io
        redirect_stdout(io) do
            f()
        end
        flush(io)
        first(readlines(path))
    end
    println("HALFDIAG ", rpad("Julia itself", 26), reference)
    variants = [
        "the host's own target"    => nothing,
        "generic CPU"              => SC.StaticTarget(triple, "generic", ""),
        "host features, no f16c"   => SC.StaticTarget(triple, cpu, without(features, r"f16c|avx512fp16")),
        "host features, no avx512" => SC.StaticTarget(triple, cpu, without(features, r"avx512")),
    ]
    for (name, target) in variants
        dir = mktempdir()
        out = try
            target === nothing ? compile_executable(main, entry, dir, "p") : compile_executable(main, entry, dir, "p"; target)
            exe = joinpath(dir, Sys.iswindows() ? "p.exe" : "p")
            first(readlines(ignorestatus(`$exe`)))
        catch e
            string("error: ", first(split(sprint(showerror, e), '\n')))
        end
        println("HALFDIAG ", rpad(name, 26), out, out == reference ? "" : "   <- DIFFERENT")
    end
end

end # module
