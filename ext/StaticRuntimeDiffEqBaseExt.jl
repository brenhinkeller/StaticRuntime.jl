# By default (`AutoSpecialize`) a function that changes its first argument is wrapped, so that the compiled code of the
# solvers can be used with any function. The wrapper picks what to call by the types of the arguments, which are not
# known to the compiler. A program is compiled for its own functions, so the problem is solved as one made with
# `FullSpecialize`: the same numbers, from code that is made for the function.
#
# The same for the callbacks: for a problem that is made with `AutoSpecialize`, newer versions of DiffEqBase keep the callbacks of a problem in a `CallbackSet{Vector{Any},Vector{Any}}`, so that the
# integrator has one type for any callbacks, and call them through `invokelatest`. That is to share compiled code between problems, which a program that is compiled for its own does not need,
# and it is calls on elements of a `Vector{Any}` that have to be made over the registered types (over what is registered, which differs between programs and between sessions: the same program
# did not compile where the types that are registered were another set). The callbacks stay as they are given, in the tuples that they have in a problem made with `FullSpecialize`.

module StaticRuntimeDiffEqBaseExt

using StaticRuntime: @override
using DiffEqBase: DiffEqBase
using SciMLBase: SciMLBase

@override DiffEqBase.promote_f(f::F, ::Val{SciMLBase.AutoSpecialize}, u0, p, t, rest::Vararg{Any, N}) where {F, N} =
    DiffEqBase.promote_f(f, Val(SciMLBase.FullSpecialize), u0, p, t, rest...)

# (not in the versions of DiffEqBase before the types of the callbacks were erased)
if isdefined(DiffEqBase, :_erases_callback_types)
    @override DiffEqBase._erases_callback_types(prob) = false
end

end
