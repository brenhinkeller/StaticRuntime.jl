# SciML problems made without saying whether the function changes its first argument: `ODEProblem(f, u0, tspan, p)`.
# SciMLBase finds that out from the numbers of arguments of the methods of `f` (`numargs`), which a program can't ask
# for. The compiler knows them (`method_arities`).
#
# (not `@consistent_override`: that lets Julia run the original when it compiles, with constant arguments, and listing
# the methods of a function throws there)

module StaticRuntimeSciMLBaseExt

using StaticRuntime: @device_override, method_arities
using SciMLBase: SciMLBase

@device_override SciMLBase.numargs(f) = method_arities(f)

end
