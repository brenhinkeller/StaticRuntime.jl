# By default (`AutoSpecialize`) a function that changes its first argument is wrapped, so that the compiled code of the
# solvers can be used with any function. The wrapper picks what to call by the types of the arguments, which are not
# known to the compiler. A program is compiled for its own functions, so the problem is solved as one made with
# `FullSpecialize`: the same numbers, from code that is made for the function.

module StaticRuntimeDiffEqBaseExt

using StaticRuntime: @device_override
using DiffEqBase: DiffEqBase
using SciMLBase: SciMLBase

@device_override DiffEqBase.promote_f(f::F, ::Val{SciMLBase.AutoSpecialize}, u0, p, t, rest::Vararg{Any,N}) where {F,N} =
    DiffEqBase.promote_f(f, Val(SciMLBase.FullSpecialize), u0, p, t, rest...)

end
