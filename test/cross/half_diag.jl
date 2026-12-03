# What decides the answers of the `half` program (conversions to and from `Float16`) on a host: the CPU that the code is made for. Makes it for the host's own target with the CPU of the host, with the generic CPU, with the
# features of the host without `f16c` (so that the conversions are calls that the program defines), and without the `avx512` ones, and prints what each prints. For a machine where `half` gives other numbers than the
# cross-compilation matrix expects (`.github/workflows/cross.yml` runs it on Windows): `julia --project=test/cross test/cross/half_diag.jl`
using StaticRuntime
include("programs.jl")
const SC = StaticRuntime.StaticCompiler
const LLVM = StaticRuntime.LLVM

half = only(p for p in CrossPrograms.PROGRAMS if first(p) == "half").second
main = StaticRuntime.make_main(half)
entry = (Int, Ptr{Ptr{UInt8}})
triple = SC.target_triple(SC.StaticTarget())
cpu = LLVM.host_cpu_name()
features = LLVM.host_cpu_features()
without(f, pattern) = join((occursin(pattern, x) ? string("-", lstrip(x, ['+', '-'])) : x for x in split(f, ',') if !isempty(x)), ',')
println("host: ", triple, " cpu ", cpu, "\nfeatures: ", features)
# (what the host's own target is made of: the type, the toolchain that links it, whether it is retargeted to the generic CPU, and what `resolve_target` of the host's own triple is)
let t = StaticRuntime.default_target()
    println("default_target(): ", typeof(t), "\n  toolchain: ", typeof(SC.toolchain(t.static)), "  retargeted: ", SC.is_retargeted(t.static), "  is_cross: ", StaticRuntime.is_cross(t),
            "\n  resolve_target(\"", triple, "\"): ", typeof(StaticRuntime.resolve_target(triple)))
    println("  StaticTarget() retargeted: ", SC.is_retargeted(SC.StaticTarget()), "  toolchain field: ", typeof(SC.StaticTarget().toolchain))
end

variants = [
    "the host's own target"    => nothing,
    "generic CPU"              => SC.StaticTarget(triple, "generic", ""),
    "host features, no f16c"   => SC.StaticTarget(triple, cpu, without(features, r"f16c|avx512fp16")),
    "host features, no avx512" => SC.StaticTarget(triple, cpu, without(features, r"avx512")),
]
results = Pair{String,String}[]
for (name, target) in variants
    dir = mktempdir()
    out = try
        target === nothing ? compile_executable(main, entry, dir, "p") : compile_executable(main, entry, dir, "p"; target)
        exe = joinpath(dir, Sys.iswindows() ? "p.exe" : "p")
        first(readlines(ignorestatus(`$exe`)))
    catch e
        string("error: ", first(split(sprint(showerror, e), '\n')))
    end
    push!(results, name => out)
    println(rpad(name, 26), out)
end
reference = last(results[2])
println(all(last(r) == reference for r in results) ? "all the same" : "DIFFERENT: the CPU decides: compare the lines above")
