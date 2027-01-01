# ## Compiling and running it
#
# `compile_executable` makes the executable, 197 kB, with nothing of MPI.jl in it but the calls. It is run with the `mpiexec`
# of the MPI library (`MPI.mpiexec()` is the one of MPI.jl's), with as many processes as we want. The same program that
# Julia runs, `mpiexec -n 4 julia --project=. -e 'include("heat.jl"); main(String[])'`, gives the same output.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'   # once
# julia --project=. build.jl
# ```
#
# The executable opens the library at the path that it has when it is compiled, so on a cluster it is compiled there (with
# the `MPIPreferences` of the system, as for MPI.jl), or with the same library on the machine that runs it.

using StaticRuntime, MPI

include("heat.jl")

dir = mkpath(joinpath(@__DIR__, "build"))
exe = compile_executable(main, (Vector{String},), dir, "heat")
println(round(filesize(exe) / 1024; digits = 0), " kB")

run(`$(MPI.mpiexec()) -n 4 $exe`)

# ## What it prints
#
# Try `-n 2` or `-n 8`: the rod is `16n` cells long, so the picture has that many lines, and the compiled program and Julia
# still print the same. Process 0 prints a line for each cell, from the left end of the rod to the right, so this is the
# rod as a bar chart turned on its side.
#
# ```
# processes: 4, heat: 7.989801
#
# #
# #
# ⋮
# ```
