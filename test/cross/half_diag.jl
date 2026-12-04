# What decides the answers of the `half` program on this machine (see `half_diagnostics` in `programs.jl`): `julia --project=test/cross test/cross/half_diag.jl`
using StaticRuntime
include("programs.jl")
CrossPrograms.half_diagnostics(only(p for p in CrossPrograms.PROGRAMS if first(p) == "half").second)
