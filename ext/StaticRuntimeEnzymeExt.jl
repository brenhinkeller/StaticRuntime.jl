# Automatic differentiation with Enzyme.jl: `Enzyme.autodiff` of a function that is compiled with the program.
#
# Enzyme makes the code of the derivative when `autodiff` is called, and calls it by its address in the process that compiles: which is not in a program. `autodiff_deferred` (made for kernels
# of GPUs, which are compiled the same way) leaves the code of the derivative to the compiler that the call is in, which puts it in the program: so a call of `autodiff` is compiled as one of
# `autodiff_deferred`. It gives the same values, in the same form, for the modes that `autodiff` has with a function and its arguments (`Forward` and `Reverse`, and their variants).
#
# The `pow_body` of Julia, which `x^y` of two floats calls, is made of operations on the bits of the number (and of tables that have no type for Enzyme), which Enzyme can't tell the derivative of
# when `^` has been inlined, as it is in a program (in a session that runs Julia, `^` is one of the functions that Enzyme replaces by that of the math library). So it is given the derivative of the function.
#
# (not part of the rest of the package: the programs that do not use Enzyme do not see any of it)

module StaticRuntimeEnzymeExt

using StaticRuntime: @override
using Enzyme: Enzyme
using Enzyme: EnzymeCore
using Enzyme.EnzymeCore: EnzymeRules, Const, Active, Duplicated, DuplicatedNoNeed
using Enzyme.EnzymeCore.EnzymeRules: FwdConfigWidth, RevConfigWidth, AugmentedReturn, needs_primal, needs_shadow

## `autodiff`, compiled as `autodiff_deferred`

@override function Enzyme.autodiff(mode::Enzyme.ReverseMode, f::FA, ::Type{A}, args::Vararg{Enzyme.Annotation, N}) where {FA<:Enzyme.Annotation, A<:Enzyme.Annotation, N}
    return Enzyme.autodiff_deferred(mode, f, A, args...)
end
@override function Enzyme.autodiff(mode::Enzyme.ForwardMode, f::FA, ::Type{A}, args::Vararg{Enzyme.Annotation, N}) where {FA<:Enzyme.Annotation, A<:Enzyme.Annotation, N}
    return Enzyme.autodiff_deferred(mode, f, A, args...)
end

## The derivative of `x^y`

const PowBody = typeof(Base.Math.pow_body)
const PowArg = Union{Const{Float64}, Duplicated{Float64}}
const PowActive = Union{Const{Float64}, Active{Float64}}

# d/dx x^y = y x^(y-1) and d/dy x^y = x^y log(x), for x > 0 (`^` gives `pow_body` the absolute value)
function EnzymeRules.forward(config::FwdConfigWidth{1}, func::Const{PowBody}, ::Type{<:Union{Const, Duplicated, DuplicatedNoNeed}}, x::PowArg, y::PowArg)
    p = func.val(x.val, y.val)
    dx = x isa Const ? 0.0 : x.dval
    dy = y isa Const ? 0.0 : y.dval
    d = dx * y.val * func.val(x.val, y.val - 1.0) + dy * p * log(x.val)
    return needs_primal(config) && needs_shadow(config) ? Duplicated(p, d) : needs_shadow(config) ? d : needs_primal(config) ? p : nothing
end

function EnzymeRules.augmented_primal(config::RevConfigWidth{1}, func::Const{PowBody}, ::Type{<:Active}, x::PowActive, y::PowActive)
    return AugmentedReturn(needs_primal(config) ? func.val(x.val, y.val) : nothing, nothing, nothing)
end

function EnzymeRules.reverse(config::RevConfigWidth{1}, func::Const{PowBody}, dret::Active, tape, x::PowActive, y::PowActive)
    dx = x isa Const ? nothing : dret.val * y.val * func.val(x.val, y.val - 1.0)
    dy = y isa Const ? nothing : dret.val * func.val(x.val, y.val) * log(x.val)
    return (dx, dy)
end

end
