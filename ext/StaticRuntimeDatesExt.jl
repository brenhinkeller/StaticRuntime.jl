# `Dates` with a format that is a string: `Dates.format(d, "dd/mm/yyyy")`, `Date("25/12/2021", "dd/mm/yyyy")`, `DateFormat("yyyy-mm-dd")`.
#
# A `DateFormat` is made from the characters of the string, which a program can not do when it runs (its tokens are the types of a tuple that the string decides). The macro `dateformat"..."` makes it when compiling, and so
# does this, for a string that is a constant: the call is made as the call with the format that it makes (`redirect`), and `DateFormat` of a constant string is that format, as a constant. A format that is not a constant
# string (one that is read, or made from others, or given with a `locale`) is the call of Julia as it was: it is not supported, as before.
module StaticRuntimeDatesExt

using Dates: Dates
using StaticRuntime: StaticRuntime, @device_override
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

## Compound periods
#
# A `CompoundPeriod` has a `Vector{Period}`, of any of eleven types, which Julia's code sorts, compares the types of, and
# adds to by dynamic dispatch. Here a period is the index of its type (from the coarsest) and its value.

const PERIOD_TYPES = (Dates.Year, Dates.Quarter, Dates.Month, Dates.Week, Dates.Day, Dates.Hour, Dates.Minute,
                      Dates.Second, Dates.Millisecond, Dates.Microsecond, Dates.Nanosecond)

@inline period_index(x, types::Tuple, i::Int) = x isa first(types) ? i : period_index(x, Base.tail(types), i + 1)
@inline period_index(x, ::Tuple{}, i::Int) = error("not a period of Dates")

indexed(x::Dates.Period) = (period_index(x, PERIOD_TYPES, 1), getfield(x, :value)::Int64)

@inline period_of(i::Int, v::Int64, types::Tuple) = i == 1 ? first(types)(v) : period_of(i - 1, v, Base.tail(types))
@inline period_of(i::Int, v::Int64, ::Tuple{}) = error("not a period of Dates")

# Julia's `coarserperiod`: the next coarser type, and how many of this one make one of it
function coarser(i::Int)
    i == 11 && return (10, 1000) # nanoseconds
    i == 10 && return (9, 1000)  # microseconds
    i == 9 && return (8, 1000)   # milliseconds
    i == 8 && return (7, 60)     # seconds
    i == 7 && return (6, 60)     # minutes
    i == 6 && return (5, 24)     # hours
    i == 5 && return (4, 7)      # days
    i == 3 && return (1, 12)     # months
    return (i, 1)
end

# what the constructor of a `CompoundPeriod` does: periods of one type are added, zeros dropped, the coarsest first
function merged(periods)
    sums = zeros(Int64, length(PERIOD_TYPES))
    for (i, v) in periods
        sums[i] += v
    end
    return Tuple{Int,Int64}[(i, sums[i]) for i in eachindex(sums) if sums[i] != 0]
end

@eval new_compound(periods::Vector{Dates.Period}) = $(Expr(:new, :(Dates.CompoundPeriod), :periods))

@device_override function Dates.CompoundPeriod(p::Vector{Dates.Period})
    list = merged(map(indexed, p))
    resize!(p, length(list))
    for (k, (i, v)) in enumerate(list)
        p[k] = period_of(i, v, PERIOD_TYPES)
    end
    return new_compound(p)
end

# Julia's `canonicalize(::CompoundPeriod)`, on the indices of the types in place of the types
function canonical(p::Vector{Tuple{Int,Int64}})
    isempty(p) && return p
    # push what overflows into a coarser period
    pc = Tuple{Int,Int64}[]
    n = length(p)
    P, v = p[n]
    i = n - 1
    while true
        Pc, f = coarser(P)
        if i > 0 && p[i][1] == P
            v += p[i][2]
            i -= 1
        end
        v0 = f == 1 ? v : rem(v, f)
        v0 != 0 && push!(pc, (P, v0))
        if v != v0
            P = Pc
            v = div(v - v0, f)
        elseif i > 0
            P, v = p[i]
            i -= 1
        else
            break
        end
    end
    p = reverse!(pc)
    isempty(p) && return p
    # reduce the amount of mixed positive and negative periods
    pc = Tuple{Int,Int64}[]
    i = length(p)
    while i > 0
        j = i
        # the sign of the largest period of the group that can be converted into
        last, current = 0, p[i][1]
        while i > 0 && current != last
            if p[i][1] == current
                i -= 1
            end
            last, current = current, coarser(current)[1]
        end
        s = sign(p[i + 1][2])
        # all the periods of the group take that sign
        P = p[j][1]
        v = 0
        while j > i
            Pc, f = coarser(P)
            if j > 0 && p[j][1] == P
                v += p[j][2]
                j -= 1
            end
            v0 = f == 1 ? v : mod(v, f * s)
            v0 != 0 && push!(pc, (P, v0))
            if v != v0
                P = Pc
                v = div(v - v0, f)
            elseif j > 0
                P = p[j][1]
                v = 0
            else
                break
            end
        end
    end
    return reverse!(pc)
end

@device_override function Dates.canonicalize(x::Dates.CompoundPeriod)
    p = canonical(map(indexed, Dates.periods(x)))
    return Dates.CompoundPeriod(Dates.Period[period_of(i, v, PERIOD_TYPES) for (i, v) in p])
end

end
