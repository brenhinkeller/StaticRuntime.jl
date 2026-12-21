# Whether the layers of `decompose_codepoint!` ("Normalization" in src/overrides/unicode.jl) give what utf8proc's `utf8proc_decompose_char` gives, for every code point and every set of the seven options that decide what a character is made
# into (compat, decompose, ignore, rejectna, lump, stripmark, casefold: 128 sets, 143 million pairs): `julia --project=test/packages bench/unicode_layers.jl` (a few minutes). It is what the Normalization tests in `test/core/strings.jl` have a part of.
using StaticRuntime
const SR = StaticRuntime
const U = Base.Unicode
bits = [U.UTF8PROC_COMPAT, U.UTF8PROC_DECOMPOSE, U.UTF8PROC_IGNORE, U.UTF8PROC_REJECTNA, U.UTF8PROC_LUMP, U.UTF8PROC_STRIPMARK, U.UTF8PROC_CASEFOLD]
bad = 0
for mask in 0:(2^length(bits) - 1)
    options = 0
    for (i, b) in enumerate(bits); mask >> (i - 1) & 1 == 1 && (options |= b); end
    n0 = bad
    for cp in UInt32(0):UInt32(0x10ffff)
        expected = SR.utf8proc_sequence(cp, options)
        made = UInt32[]
        mine = SR.decompose_codepoint!(SR.NORMALIZER, made, cp, options) ? made : nothing
        if expected != mine
            global bad += 1
            bad <= 10 && println("DIFFERENT options=", options, " U+", string(cp, base = 16), ": utf8proc ", expected, ", ours ", mine)
        end
    end
    bad == n0 || println("options ", options, ": ", bad - n0, " differences")
end
println(bad == 0 ? "every code point, every set of options: the same as utf8proc" : "$bad DIFFERENCES")
exit(bad == 0 ? 0 : 1)
