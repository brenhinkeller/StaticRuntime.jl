# MPI

`heat.jl` is a program of [MPI.jl](https://github.com/JuliaParallel/MPI.jl) that is compiled as it is: heat flows along a
rod that is split between the processes, which swap their end points with `MPI.Sendrecv!` each step, add up the heat
with `MPI.Allreduce` and collect the rod with `MPI.Gather`. `build.jl` compiles it and runs it on four processes.

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once
    julia --project=. build.jl

The executable (about 200 kB) does not start Julia: it opens the MPI library that MPI.jl uses (`MPICH_jll` by default, or the
one that `MPIPreferences` names, as on a cluster), at the path it has when compiling, so run it with the `mpiexec` of that
library, for example `mpiexec -n 4 build/heat`. The output is the same as that of the program run by Julia
(`mpiexec -n 4 julia --project=. -e 'include("heat.jl"); main(String[])'`).
