# The stiff solvers differentiate `f` with ForwardDiff, several derivatives at a time (a "chunk"). For a `Vector` the
# size of the chunk is by default picked from its length when the program runs, and it is part of the type of the
# solver. In a program the default is one at a time: the same derivatives, with more calls of `f`. A size that is given
# (`autodiff = AutoForwardDiff(chunksize = 4)`) is used as it is.

module StaticRuntimeOrdinaryDiffEqDifferentiationExt

using StaticRuntime: @device_override
using OrdinaryDiffEqDifferentiation: OrdinaryDiffEqDifferentiation as Differentiation, AutoForwardDiff

@device_override function Differentiation._prepare_ADType_fwd(autodiff_alg::AutoForwardDiff, prob, u0::Array, tag)
    chunk = Differentiation.OrdinaryDiffEqCore._get_fwd_chunksize_int(autodiff_alg)
    return AutoForwardDiff{chunk == 0 ? 1 : chunk}(tag)
end

end
