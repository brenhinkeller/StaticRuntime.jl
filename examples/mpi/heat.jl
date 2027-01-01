# # MPI: heat along a rod
#
# A program of [MPI.jl](https://github.com/JuliaParallel/MPI.jl), compiled as it is. MPI runs several copies of
# a program (the *processes*), each with a *rank*, that work on parts of a problem and send each other what they need. Here
# the problem is heat flowing along a rod: the rod is cut into pieces, one for each process, and each step every
# process needs the end cells of its neighbours' pieces.
#
# Compiled, the program does not start Julia. It opens the MPI library that MPI.jl uses (`MPICH_jll` by default, or the one
# that `MPIPreferences` names, as on a cluster), and calls it directly.

using MPI

# ## One step of the heat equation
#
# The rule of the explicit scheme is that each cell moves towards the mean of its two neighbours: `new = u + r (left - 2u + right)`.
# `u` has `n + 2` cells: the `n` cells of the process, and one on each side that are copies of the neighbours' end cells (the *halo*). The
# step changes the `n` cells of the process, from the cells next to them, and none of the others.

function step!(new::Vector{Float64}, u::Vector{Float64}, r::Float64)
    for i in 2:length(u)-1
        new[i] = u[i] + r * (u[i-1] - 2u[i] + u[i+1])
    end
    return nothing
end

# ## Setting up
#
# `MPI.Init()` starts MPI, and `Comm_rank` and `Comm_size` say which process this is and how many there are. The processes
# at the ends of the rod have no neighbour on one side, and MPI has a name for that: `MPI.PROC_NULL`, which a send or a
# receive to it does nothing with. So the code below has no special case for the ends.
#
# The rod starts with a hot spot in the middle. Each process fills its own cells from the position `x` of each
# (0 to 1, along the whole rod).
#
# (The next three blocks are one function, `main`, each one continuing the one before.)

function main(args::Vector{String})
    MPI.Init()
    comm = MPI.COMM_WORLD
    rank = MPI.Comm_rank(comm)
    nprocs = MPI.Comm_size(comm)

    n = 16                 ## cells for each process (and two more, for the neighbours' cells)
    steps = 200
    r = 0.25
    left = rank == 0 ? MPI.PROC_NULL : rank - 1
    right = rank == nprocs - 1 ? MPI.PROC_NULL : rank + 1

    u = zeros(n + 2)
    for i in 2:n+1
        x = (rank * n + i - 1.5) / (nprocs * n)
        u[i] = exp(-200 * (x - 0.5)^2)
    end
    new = copy(u)

    # ## Time stepping
    #
    # Each step has two parts. First the halos are filled: `MPI.Sendrecv!` sends a buffer to one process and receives into another
    # in one call (so that two neighbours that send to each other do not wait for each other for ever). The first line sends
    # our first cell to the left and fills our right halo with the first cell of the right neighbour; the second does the
    # same the other way round. Then the step is taken, and `u` and `new` swap places, which is cheaper than copying.
    #
    # The buffers are `view`s of the vector, and MPI.jl passes them to the library without a copy: they are
    # the cells of the vector, in memory.

    for _ in 1:steps
        MPI.Sendrecv!(view(u, 2:2), view(u, n+2:n+2), comm; dest = left, source = right)
        MPI.Sendrecv!(view(u, n+1:n+1), view(u, 1:1), comm; dest = right, source = left)
        step!(new, u, r)
        new[1] = u[1]
        new[n+2] = u[n+2]
        u, new = new, u
    end

    # ## Collecting the result
    #
    # `MPI.Allreduce(x, +, comm)` adds the values of all the processes and gives the sum to each: here, the total heat, which the
    # scheme keeps (the rod is long enough that little reaches its ends, so it is nearly constant: the value shown is 7.989801 for both
    # Julia and the compiled program). `MPI.Gather` collects the cells of all the processes on process 0, which prints the rod as bars.

    heat = MPI.Allreduce(sum(view(u, 2:n+1)), +, comm)
    whole = MPI.Gather(u[2:n+1], 0, comm)
    if rank == 0
        println("processes: ", nprocs, ", heat: ", round(heat; digits = 6))
        peak = maximum(whole)
        for v in whole
            println(rpad("", round(Int, 60 * v / peak), '#'))
        end
    end
    MPI.Finalize()
    return 0
end
