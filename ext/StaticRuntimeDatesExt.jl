# `Dates` with a format that is a string: `Dates.format(d, "dd/mm/yyyy")`, `Date("25/12/2021", "dd/mm/yyyy")`, `DateFormat("yyyy-mm-dd")`.
#
# A `DateFormat` is made from the characters of the string, which a program can not do when it runs (its tokens are the types of a tuple that the string decides). The macro `dateformat"..."` makes it when compiling, and so
# does this, for a string that is a constant: the call is made as the call with the format that it makes (`redirect`), and `DateFormat` of a constant string is that format, as a constant. A format that is not a constant
# string (one that is read, or made from others, or given with a `locale`) is the call of Julia as it was: it is not supported, as before.
module StaticRuntimeDatesExt

using Dates: Dates
using StaticRuntime: StaticRuntime
using StaticRuntime: OverridesInterpreter, VTypes, julia_call, redirect
const CC = StaticRuntime.CC

# the format of the string that argument `i` is, if it is a constant that makes one (an invalid format is Julia's error, when the program gets there)
function constant_format(argtypes, i::Int)
    s = CC.singleton_type(argtypes[i])
    s isa AbstractString || return nothing
    return StaticRuntime.attempt(() -> Dates.DateFormat(s))
end

# the calls that are made with the format in place of the string (the format is the first argument, as `redirect` has constants first)
format_with(fmt::Dates.DateFormat, dt) = Dates.format(dt, fmt)
make_with(fmt::Dates.DateFormat, ::Type{T}, s) where {T} = T(s, fmt)
format_itself(fmt::Dates.DateFormat) = fmt

function CC.abstract_call_known(interp::OverridesInterpreter, f::typeof(Dates.format), arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    argtypes = arginfo.argtypes
    if length(argtypes) == 3
        fmt = constant_format(argtypes, 3)
        fmt === nothing || return redirect(interp, format_with, Any[fmt], 2, arginfo, si, vtypes, sv; positions = [2])
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

for T in (Dates.Date, Dates.DateTime, Dates.Time)
    @eval function CC.abstract_call_known(interp::OverridesInterpreter, f::Type{$T}, arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                          vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
        argtypes = arginfo.argtypes
        if length(argtypes) == 3 # (the string to read need not be known to be one: `Date(x, "yyyy")` of an `x` that is read)
            fmt = constant_format(argtypes, 3)
            fmt === nothing || return redirect(interp, make_with, Any[fmt, $T], 2, arginfo, si, vtypes, sv; positions = [2])
        end
        return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
    end
end

function CC.abstract_call_known(interp::OverridesInterpreter, f::Type{Dates.DateFormat}, arginfo::CC.ArgInfo, si::CC.StmtInfo,
                                vtypes::VTypes, sv::CC.AbsIntState, max_methods::Int = CC.get_max_methods(interp, f, sv))
    argtypes = arginfo.argtypes
    if length(argtypes) == 2
        fmt = constant_format(argtypes, 2)
        # (the format is written into the code as a constant, which a constant result is not: Julia keeps the call of what is not small)
        fmt === nothing || return redirect(interp, format_itself, Any[fmt], 0, arginfo, si, vtypes, sv; positions = Int[])
    end
    return julia_call(interp, f, arginfo, si, vtypes, sv, max_methods)
end

end
