# `isequal_normalized` of the Unicode standard library asks utf8proc for the decomposition of each character and for its combining class (`_decompose_char!`, `combining_class`); here they are answered from the tables of
# the program (see "Normalization" in `src/overrides/unicode.jl`, which `Unicode.normalize` uses too)
module StaticRuntimeUnicodeExt

using StaticRuntime: StaticRuntime, @override
using Unicode: Unicode

# the decomposition of the code point, written to `dest` after `offset`, as many of it as fit, and how many it is (the caller makes `dest` larger if it is more than it has room for, and asks again)
@override function Unicode._decompose_char!(codepoint::Union{Integer, Char}, dest::Vector{UInt32}, offset::Integer, options::Integer)
    made = UInt32[]
    normalizer = StaticRuntime.NORMALIZER
    StaticRuntime.decompose_codepoint!(normalizer, made, UInt32(codepoint), Int(options)) || error(normalizer.unassigned)
    room = length(dest) - offset
    for k in 1:min(length(made), room)
        dest[offset + k] = made[k]
    end
    return length(made)
end

@override Unicode.combining_class(uc::Integer) = 0x000301 ≤ uc ≤ 0x10ffff ? UInt16(StaticRuntime.lookup(StaticRuntime.NORMALIZER.combining, UInt32(uc))) : 0x0000
@override Unicode.combining_class(c::AbstractChar) = Base.ismalformed(c) ? 0x0000 : Unicode.combining_class(UInt32(c))

end
