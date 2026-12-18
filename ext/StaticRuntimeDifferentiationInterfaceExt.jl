# DifferentiationInterface makes the settings for how many derivatives are taken at once, a `BatchSizeSettings{B,singlebatch,aligned}`,
# with `singlebatch` and `aligned` (whether the number of derivatives `N` is the size of a batch, and a multiple of it) in the type. For
# a sparse Jacobian `N` is the number of the colors of the sparsity pattern, which is found when the program runs: Julia looks up
# the methods for the type that it has then, and a program can not. Here `singlebatch` is `false` (the code for one batch more than
# the one batch is the general code, which does the same with a loop that is run once: `N == B` is the case that it saves), which
# leaves the one type for a batch of one (a multiple of it always), as the solvers use by default; and for a larger batch, whether
# `N` is a multiple of it, which is one of two types.

module StaticRuntimeDifferentiationInterfaceExt

using StaticRuntime: @override
using DifferentiationInterface: DifferentiationInterface as DI

@override function DI.BatchSizeSettings(B::Int, N::Int)
    B == 1 && return DI.BatchSizeSettings{1, false, true}(N)
    aligned = (B == N == 0) || N % B == 0
    return aligned ? DI.BatchSizeSettings{B, false, true}(N) : DI.BatchSizeSettings{B, false, false}(N)
end

end
