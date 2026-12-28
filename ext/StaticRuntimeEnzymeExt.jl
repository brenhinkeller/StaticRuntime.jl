# Automatic differentiation with Enzyme.jl: `Enzyme.autodiff` of a function that is compiled with the program.
#
# Enzyme makes the code of the derivative when `autodiff` is called, and calls it by its address in the process that compiles: which is not in a program. `autodiff_deferred` (made for kernels
# of GPUs, which are compiled the same way) leaves the code of the derivative to the compiler that the call is in, which puts it in the program: so a call of `autodiff` is compiled as one of
# `autodiff_deferred`. It gives the same values, in the same form, for the modes that `autodiff` has with a function and its arguments (`Forward` and `Reverse`, and their variants).
#
# The `pow_body` of Julia, which `x^y` of two floats calls, is made of operations on the bits of the number (and of tables that have no type for Enzyme), which Enzyme can't tell the derivative of
# when `^` has been inlined, as it is in a program (in a session that runs Julia, `^` is one of the functions that Enzyme replaces by that of the math library). So it is given the derivative of the function.
#
# With `vector_math`, the functions of numbers (`sin`, `exp`, ...) are replaced by polynomials whose code is made of the same kind of operations on bits (`overrides/vector_math.jl`), which Enzyme can't differentiate
# either. The call that replaces each is a function of its own (`vector_math_sin`, ...), and the rules below are for those: a program without `vector_math` never calls them, so it pays nothing.
#
# (not part of the rest of the package: the programs that do not use Enzyme do not see any of it)

module StaticRuntimeEnzymeExt

using StaticRuntime: StaticRuntime, @override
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

## The derivatives of the functions that `vector_math` replaces

# `slope(f, x, y)` is the derivative of `f` at `x`, given its value `y = f(x)` (which most of them can use)
slope(::typeof(StaticRuntime.vector_math_exp), x, y) = y
slope(::typeof(StaticRuntime.vector_math_exp2), x, y) = y * log(2.0)
slope(::typeof(StaticRuntime.vector_math_exp10), x, y) = y * log(10.0)
slope(::typeof(StaticRuntime.vector_math_expm1), x, y) = y + 1
slope(::typeof(StaticRuntime.vector_math_log), x, y) = inv(x)
slope(::typeof(StaticRuntime.vector_math_log2), x, y) = inv(x * log(2.0))
slope(::typeof(StaticRuntime.vector_math_log10), x, y) = inv(x * log(10.0))
slope(::typeof(StaticRuntime.vector_math_log1p), x, y) = inv(1 + x)
slope(::typeof(StaticRuntime.vector_math_sin), x, y) = cos(x)
slope(::typeof(StaticRuntime.vector_math_cos), x, y) = -sin(x)
slope(::typeof(StaticRuntime.vector_math_tan), x, y) = 1 + y^2
slope(::typeof(StaticRuntime.vector_math_sinh), x, y) = cosh(x)
slope(::typeof(StaticRuntime.vector_math_cosh), x, y) = sinh(x)
slope(::typeof(StaticRuntime.vector_math_tanh), x, y) = 1 - y^2
slope(::typeof(StaticRuntime.vector_math_sinpi), x, y) = pi * cospi(x)
slope(::typeof(StaticRuntime.vector_math_cospi), x, y) = -pi * sinpi(x)
slope(::typeof(StaticRuntime.vector_math_tanpi), x, y) = pi * (1 + y^2)
slope(::typeof(StaticRuntime.vector_math_sind), x, y) = deg2rad(cosd(x))
slope(::typeof(StaticRuntime.vector_math_cosd), x, y) = -deg2rad(sind(x))
slope(::typeof(StaticRuntime.vector_math_tand), x, y) = deg2rad(1 + y^2)
slope(::typeof(StaticRuntime.vector_math_asin), x, y) = inv(sqrt(1 - x^2))
slope(::typeof(StaticRuntime.vector_math_acos), x, y) = -inv(sqrt(1 - x^2))
slope(::typeof(StaticRuntime.vector_math_asinh), x, y) = inv(sqrt(x^2 + 1))
slope(::typeof(StaticRuntime.vector_math_acosh), x, y) = inv(sqrt(x^2 - 1))
slope(::typeof(StaticRuntime.vector_math_atanh), x, y) = inv(1 - x^2)

const Unary = Union{typeof(StaticRuntime.vector_math_exp), typeof(StaticRuntime.vector_math_exp2), typeof(StaticRuntime.vector_math_exp10), typeof(StaticRuntime.vector_math_expm1),
                    typeof(StaticRuntime.vector_math_log), typeof(StaticRuntime.vector_math_log2), typeof(StaticRuntime.vector_math_log10), typeof(StaticRuntime.vector_math_log1p),
                    typeof(StaticRuntime.vector_math_sin), typeof(StaticRuntime.vector_math_cos), typeof(StaticRuntime.vector_math_tan),
                    typeof(StaticRuntime.vector_math_sinh), typeof(StaticRuntime.vector_math_cosh), typeof(StaticRuntime.vector_math_tanh),
                    typeof(StaticRuntime.vector_math_sinpi), typeof(StaticRuntime.vector_math_cospi), typeof(StaticRuntime.vector_math_tanpi),
                    typeof(StaticRuntime.vector_math_sind), typeof(StaticRuntime.vector_math_cosd), typeof(StaticRuntime.vector_math_tand),
                    typeof(StaticRuntime.vector_math_asin), typeof(StaticRuntime.vector_math_acos), typeof(StaticRuntime.vector_math_asinh),
                    typeof(StaticRuntime.vector_math_acosh), typeof(StaticRuntime.vector_math_atanh)}

function EnzymeRules.forward(config::FwdConfigWidth{1}, func::Const{<:Unary}, ::Type{<:Union{Const, Duplicated, DuplicatedNoNeed}}, x::Union{Const{T}, Duplicated{T}}) where {T <: AbstractFloat}
    y = func.val(x.val)
    d = x isa Const ? zero(T) : convert(T, x.dval * slope(func.val, x.val, y))
    return needs_primal(config) && needs_shadow(config) ? Duplicated(y, d) : needs_shadow(config) ? d : needs_primal(config) ? y : nothing
end

function EnzymeRules.augmented_primal(config::RevConfigWidth{1}, func::Const{<:Unary}, ::Type{<:Active}, x::Union{Const{T}, Active{T}}) where {T <: AbstractFloat}
    y = func.val(x.val)
    return AugmentedReturn(needs_primal(config) ? y : nothing, nothing, y)
end

function EnzymeRules.reverse(config::RevConfigWidth{1}, func::Const{<:Unary}, dret::Active, y, x::Union{Const{T}, Active{T}}) where {T <: AbstractFloat}
    return (x isa Const ? nothing : convert(T, dret.val * slope(func.val, x.val, y)),)
end

# `sincos` and `sincospi` have two results: the value of one is the derivative of the other
const SinCos = Union{typeof(StaticRuntime.vector_math_sincos), typeof(StaticRuntime.vector_math_sincospi)}
sincos_scale(::typeof(StaticRuntime.vector_math_sincos)) = 1
sincos_scale(::typeof(StaticRuntime.vector_math_sincospi)) = pi

function EnzymeRules.forward(config::FwdConfigWidth{1}, func::Const{<:SinCos}, ::Type{<:Union{Const, Duplicated, DuplicatedNoNeed}}, x::Union{Const{T}, Duplicated{T}}) where {T <: AbstractFloat}
    s, c = func.val(x.val)
    k = x isa Const ? zero(T) : convert(T, x.dval * sincos_scale(func.val))
    d = (k * c, -k * s)
    return needs_primal(config) && needs_shadow(config) ? Duplicated((s, c), d) : needs_shadow(config) ? d : needs_primal(config) ? (s, c) : nothing
end

function EnzymeRules.augmented_primal(config::RevConfigWidth{1}, func::Const{<:SinCos}, ::Type{<:Active}, x::Union{Const{T}, Active{T}}) where {T <: AbstractFloat}
    sc = func.val(x.val)
    return AugmentedReturn(needs_primal(config) ? sc : nothing, nothing, sc)
end

function EnzymeRules.reverse(config::RevConfigWidth{1}, func::Const{<:SinCos}, dret::Active, sc, x::Union{Const{T}, Active{T}}) where {T <: AbstractFloat}
    s, c = sc
    ds, dc = dret.val
    return (x isa Const ? nothing : convert(T, sincos_scale(func.val) * (ds * c - dc * s)),)
end

# `x^y` and `atan(y, x)`: a derivative with respect to each of the two
partials(::typeof(StaticRuntime.vector_math_pow), x, y, p) = (y * StaticRuntime.vector_math_pow(x, y - 1), p * log(x))
partials(::typeof(StaticRuntime.vector_math_atan), y, x, a) = (x / (x^2 + y^2), -y / (x^2 + y^2))

const Binary = Union{typeof(StaticRuntime.vector_math_pow), typeof(StaticRuntime.vector_math_atan)}

function EnzymeRules.forward(config::FwdConfigWidth{1}, func::Const{<:Binary}, ::Type{<:Union{Const, Duplicated, DuplicatedNoNeed}}, a::Union{Const{T}, Duplicated{T}}, b::Union{Const{T}, Duplicated{T}}) where {T <: AbstractFloat}
    r = func.val(a.val, b.val)
    da, db = partials(func.val, a.val, b.val, r)
    d = (a isa Const ? zero(T) : a.dval * da) + (b isa Const ? zero(T) : b.dval * db)
    return needs_primal(config) && needs_shadow(config) ? Duplicated(r, convert(T, d)) : needs_shadow(config) ? convert(T, d) : needs_primal(config) ? r : nothing
end

function EnzymeRules.augmented_primal(config::RevConfigWidth{1}, func::Const{<:Binary}, ::Type{<:Active}, a::Union{Const{T}, Active{T}}, b::Union{Const{T}, Active{T}}) where {T <: AbstractFloat}
    r = func.val(a.val, b.val)
    return AugmentedReturn(needs_primal(config) ? r : nothing, nothing, r)
end

function EnzymeRules.reverse(config::RevConfigWidth{1}, func::Const{<:Binary}, dret::Active, r, a::Union{Const{T}, Active{T}}, b::Union{Const{T}, Active{T}}) where {T <: AbstractFloat}
    da, db = partials(func.val, a.val, b.val, r)
    return (a isa Const ? nothing : convert(T, dret.val * da), b isa Const ? nothing : convert(T, dret.val * db))
end

end
