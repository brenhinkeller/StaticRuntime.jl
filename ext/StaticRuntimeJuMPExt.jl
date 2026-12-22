# `Model(HiGHS.Optimizer)` of JuMP in a compiled program.
#
# `Model(optimizer)` makes a model that keeps what it is given in a cache (a `UniversalFallback` of MOI's `Utilities.Model`), and copies it to the optimizer when
# `optimize!` is called, through a `CachingOptimizer`, and with the bridges of MOI (a `LazyBridgeOptimizer`, that has `add_bridge` for every bridge that there is). These
# are made of types that are dictionary keys and fields (`IndexMap`, `IndexDoubleDict`, a list of the types of the bridges), which are made when the program runs
# and can not be when it is compiled.
#
# Here a model that is made with an optimizer has the optimizer as its backend, as `direct_model` has it (which works): the variables and the constraints are added
# to the optimizer as they are made, and there are no bridges (HiGHS has what it supports itself: bounds, affine constraints, integrality, a quadratic objective,
# `Interval`). The `add_bridges` keyword is not used, and the model is in `DIRECT` mode, so `set_optimizer` is an error for it.
#
# Not here: `Model()` and then `set_optimizer(model, HiGHS.Optimizer)`, and `optimizer_with_attributes` (give the attributes with `set_attribute` and `set_silent`).

module StaticRuntimeJuMPExt

using StaticRuntime: @override
using JuMP: JuMP

# (only for what an optimizer factory is: a type (`HiGHS.Optimizer`), a function (`() -> HiGHS.Optimizer()`), or an `OptimizerWithAttributes`. JuMP's `Model()` calls
# `GenericModel{T}(nothing)`, which has to be JuMP's own method: an override is used for every call that it covers entirely)
@override function JuMP.GenericModel{T}(optimizer_factory::Union{Type, Function, JuMP.MOI.OptimizerWithAttributes}; kwargs...) where {T<:Real}
    return JuMP.direct_generic_model(T, JuMP.MOI.instantiate(optimizer_factory))
end

end
