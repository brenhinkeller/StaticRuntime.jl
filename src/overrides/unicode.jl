# Unicode without utf8proc: the properties of characters, the breaks between graphemes, and normalization.
#
# Julia gets all of these from the utf8proc library, which is part of libjulia and not a library of its own. They are functions of the code points (and of a state, for the breaks), so they are tabulated when this package is
# compiled, from the functions of the utf8proc of the Julia that compiles it, and are data of the programs that use them, like any other constant: a program does not see a newer Unicode than the Julia that compiled it. Each
# feature has its tables in a struct or a constant, plain functions that take them (so that they are tested against Base's), and the `@override`s, which are those functions with the tables given.

using Base.Unicode: UTF8PROC_STABLE, UTF8PROC_COMPAT, UTF8PROC_COMPOSE, UTF8PROC_DECOMPOSE, UTF8PROC_IGNORE, UTF8PROC_REJECTNA, UTF8PROC_NLF2LS, UTF8PROC_NLF2PS, UTF8PROC_STRIPCC,
                    UTF8PROC_CASEFOLD, UTF8PROC_LUMP, UTF8PROC_STRIPMARK

## Tables of the code points
#
# A function of the code point alone is tabulated as runs of code points with the same value (`RunTable`, and `BoolRunTable` for a yes or no), and one that is a sequence for a few as a `SequenceTable`.


"""
    RunTable{T}

The values of a function of the code points `0:0x10ffff`, as the first code point of each of the runs
of code points with the same value (`starts`), and the values (`values`) of the runs.
"""
struct RunTable{T}
    starts::Vector{UInt32}
    values::Vector{T}
end

# the value of the code point `cp`
@inline lookup(table::RunTable, cp::UInt32) = @inbounds table.values[searchsortedlast(table.starts, cp)]

function RunTable(f, ::Type{T}) where {T}
    starts = UInt32[]
    values = T[]
    for cp in UInt32(0):UInt32(0x10ffff)
        value = f(cp)::T
        if isempty(values) || @inbounds(values[end]) != value
            push!(starts, cp)
            push!(values, value)
        end
    end
    # (exactly as long as they are: `push!` leaves room for more, and the room is in the binary, with the table)
    return RunTable{T}(copy(starts), copy(values))
end

"""
    BoolRunTable

A function of the code points that is `true` or `false`, as the first code point of each run: the runs alternate, so the
values are not kept (only whether the first is `true`). It is a fraction of the size of a [`RunTable`](@ref) of `Bool`s,
and the first code points of the runs are kept as 16 bits each: `low` has the low 16 bits of them, in the order of the
runs, and `planes[p + 1]` is how many of the runs start before the plane `p` (the code points `p << 16` to `(p + 1) << 16 - 1`,
0 to 16), so those of the plane `p` are `low[planes[p + 1] + 1:planes[p + 2]]`, and `planes` has 18 elements. (With the
first code points in 32 bits the table of what is printable was 6 kB, and with this it is 3 kB.)
"""
struct BoolRunTable
    low::Vector{UInt16}
    planes::Vector{UInt16}
    first::Bool
end

# how many of the runs start at or before the code point `cp`: the index of the run that it is in
function run_index(low::Vector{UInt16}, planes::Vector{UInt16}, cp::UInt32)
    cp > 0x0010ffff && return Int(@inbounds planes[18]) # (not a code point: in the last run, as it was with the first code points whole)
    p = Int(cp >> 16)
    a = Int(@inbounds planes[p + 1]) # (the runs of the planes before this one)
    b = Int(@inbounds planes[p + 2]) # (and those of this one)
    x = UInt16(cp & 0x0000ffff)
    # the last index of `a:b` whose run starts at or before `x` (the one at `a` is of a plane before: it does)
    while a < b
        m = (a + b + 1) >> 1
        if @inbounds(low[m]) <= x
            a = m
        else
            b = m - 1
        end
    end
    return a
end

@inline lookup(table::BoolRunTable, cp::UInt32) = table.first ⊻ iseven(run_index(table.low, table.planes, cp))

# the table of the first code points of the runs, in sorted order (the first is 0): what `BoolRunTable(f)` makes of the runs of `f`
function BoolRunTable(starts::Vector{UInt32}, first::Bool)
    length(starts) < typemax(UInt16) || throw(ArgumentError("too many runs"))
    low = UInt16[UInt16(s & 0x0000ffff) for s in starts] # (a comprehension has the room that it needs and no more)
    planes = zeros(UInt16, 18)
    for s in starts
        planes[Int(s >> 16) + 2] += 1
    end
    for i in 2:18
        planes[i] += planes[i - 1]
    end
    return BoolRunTable(low, planes, first)
end

# the runs of `f`: the first code point of each, and whether `f` is true for the first
function bool_runs(f)
    starts = UInt32[]
    last = nothing
    for cp in UInt32(0):UInt32(0x10ffff)
        value = f(cp)::Bool
        value === last && continue
        push!(starts, cp)
        last = value
    end
    # (`starts[1]` is 0: the code points are all in a run)
    return starts, f(UInt32(0))
end

BoolRunTable(f) = BoolRunTable(bool_runs(f)...)

## What utf8proc gives, as the tables are made of it

# the property of a code point, a struct of utf8proc's (the ten 16-bit fields come first: the category, the combining class, ...)
utf8proc_property(cp::UInt32) = ccall(:utf8proc_get_property, Ptr{UInt8}, (Int32,), Int32(cp))

# what `utf8proc_decompose_char` makes of a code point with the options, as a vector (`nothing` if it refuses it)
function utf8proc_sequence(cp::UInt32, options::Integer)
    buf = Vector{Int32}(undef, 64)
    n = ccall(:utf8proc_decompose_char, Int, (Int32, Ptr{Int32}, Int, Cint, Ptr{Cint}), Int32(cp), buf, 64, Cint(options), C_NULL)
    n < 0 && return nothing
    n <= 64 || error("a decomposition of $n code points")
    return UInt32[buf[i] for i in 1:n]
end

# whether there is a break between two characters, from the state (what the rules of Unicode need of the characters before)
utf8proc_break(c1::UInt32, c2::UInt32, state::Base.RefValue{Int32}) = ccall(:utf8proc_grapheme_break_stateful, Bool, (UInt32, UInt32, Ref{Int32}), c1, c2, state)

"""
    SequenceTable

A function of the code points that is a sequence of code points for some of them, and the code point itself for the others (the decompositions): the code points that it is a sequence for, sorted (`keys`), and the sequence
of each in `pool`, from `starts[i]` to `starts[i + 1] - 1`. `SequenceTable(f)` has the sequence `f(cp)` for each code point that it is not `nothing` for.
"""
struct SequenceTable
    keys::Vector{UInt32}
    starts::Vector{UInt32}
    pool::Vector{UInt32}
end

function SequenceTable(f)
    keys, starts, pool = UInt32[], UInt32[1], UInt32[]
    for cp in UInt32(0):UInt32(0x10ffff)
        r = f(cp)
        r === nothing && continue
        push!(keys, cp)
        append!(pool, r)
        push!(starts, UInt32(length(pool) + 1))
    end
    # (each exactly as long as it is: the room is in the binary, with the table)
    return SequenceTable(copy(keys), copy(starts), copy(pool))
end

# the place of `cp` in the table, or 0
@inline function sequence_index(t::SequenceTable, cp::UInt32)
    i = searchsortedfirst(t.keys, cp)
    return i <= length(t.keys) && @inbounds(t.keys[i]) == cp ? i : 0
end

## The properties of characters, by the functions of utf8proc that Base uses
const CATEGORY = RunTable(cp -> UInt8(Base.Unicode.category_code(cp)), UInt8)
const CHARWIDTH = RunTable(cp -> UInt8(@ccall utf8proc_charwidth(cp::UInt32)::Cint), UInt8)
const ISLOWER = BoolRunTable(cp -> !iszero(@ccall utf8proc_islower(cp::UInt32)::Cint))
const ISUPPER = BoolRunTable(cp -> !iszero(@ccall utf8proc_isupper(cp::UInt32)::Cint))
# (`isprint` is a test of the category, which is a table that is five times as large: this is what showing a string
# needs)
const ISPRINT = BoolRunTable(cp -> Base.Unicode.UTF8PROC_CATEGORY_LU <= Base.Unicode.category_code(cp) <= Base.Unicode.UTF8PROC_CATEGORY_ZS)
# (`isspace` is a test of the category too, of three categories, and it is asked of every `parse` of a number and every
# `strip`: a table of its own is a few bytes)
const ISSPACE = BoolRunTable(cp -> isvalid(Char, cp) && Base.isspace(Char(cp)))
# the case mappings, as how far the code point is moved: runs are long (`'a':'z'` all move by 32)
const TOLOWER = RunTable(cp -> Int32(@ccall(utf8proc_tolower(cp::UInt32)::UInt32)) - Int32(cp), Int32)
const TOUPPER = RunTable(cp -> Int32(@ccall(utf8proc_toupper(cp::UInt32)::UInt32)) - Int32(cp), Int32)
const TOTITLE = RunTable(cp -> Int32(@ccall(utf8proc_totitle(cp::UInt32)::UInt32)) - Int32(cp), Int32)

@inline mapped(c::Char, table::RunTable{Int32}) = (cp = UInt32(c); Char(UInt32(Int32(cp) + lookup(table, cp))))

## The methods of Base that use utf8proc, for characters (`Char`). Those of other `AbstractChar`s
## are not covered: calls with these are rejected, as they would need utf8proc.

@override Base.Unicode.category_code(x::Integer) =
    x ≤ 0x10ffff ? Cint(lookup(CATEGORY, UInt32(x))) : Cint(30)

@override function Base.Unicode.textwidth(c::Char)
    u = reinterpret(UInt32, c)
    b = bswap(u)
    b < 0x7f && return Int(b >= 0x20) # ASCII, as in Base
    (Base.ismalformed(c) || Base.is_overlong_enc(u)) && return 1
    return Int(lookup(CHARWIDTH, UInt32(c)))
end

@override Base.Unicode.lowercase(c::Char) =
    isascii(c) ? ('A' <= c <= 'Z' ? c + 0x20 : c) : mapped(c, TOLOWER)
@override Base.Unicode.uppercase(c::Char) =
    isascii(c) ? ('a' <= c <= 'z' ? c - 0x20 : c) : mapped(c, TOUPPER)
@override Base.Unicode.titlecase(c::Char) =
    isascii(c) ? ('a' <= c <= 'z' ? c - 0x20 : c) : mapped(c, TOTITLE)

@override Base.Unicode.islowercase(c::Char) = Base.ismalformed(c) ? false : lookup(ISLOWER, UInt32(c))
@override Base.Unicode.isuppercase(c::Char) = Base.ismalformed(c) ? false : lookup(ISUPPER, UInt32(c))
# (the comparisons of a `Char` are those of its bytes, as in Base: a character that is not valid can be between `'\t'`
# and `'\r'`, and is a space then)
@override Base.Unicode.isspace(c::Char) =
    c == ' ' || '\t' <= c <= '\r' || c == '\u85' || '\ua0' <= c && !Base.ismalformed(c) && lookup(ISSPACE, UInt32(c))
@override Base.Unicode.isprint(c::Char) = Base.ismalformed(c) ? false : lookup(ISPRINT, UInt32(c))

# The two letters of the category of a character (`Lu`, `Nd`, ...), which `show(io, MIME"text/plain"(), c)` of a `Char`
# writes (`display('a')`), are asked of utf8proc by Base; here they come from the number of the category (see
# `category_code` above), in the order of utf8proc's `UTF8PROC_CATEGORY_*`.
const CATEGORY_ABBREVIATIONS = ("Cn", "Lu", "Ll", "Lt", "Lm", "Lo", "Mn", "Mc", "Me", "Nd", "Nl", "No", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po",
                                "Sm", "Sc", "Sk", "So", "Zs", "Zl", "Zp", "Cc", "Cf", "Cs", "Co")
@override Base.Unicode.category_abbrev(c::AbstractChar) = @inbounds CATEGORY_ABBREVIATIONS[Base.Unicode.category_code(c) + 1]

# Whether a character can start an identifier, and be in one (`Meta.isidentifier`, which `show` of a `NamedTuple` asks of
# the names of its fields): Base asks the parser in libjulia (`jl_id_start_char`, `jl_id_char`). These are functions of
# the code point alone too, and are tabulated from the parser in the same way.
const ID_START = BoolRunTable(cp -> isvalid(Char, cp) && ccall(:jl_id_start_char, Cint, (UInt32,), cp) != 0)
const ID_CHAR = BoolRunTable(cp -> isvalid(Char, cp) && ccall(:jl_id_char, Cint, (UInt32,), cp) != 0)
@override Base.Meta.is_id_start_char(c::Char) = isvalid(c) && lookup(ID_START, UInt32(c))
@override Base.Meta.is_id_char(c::Char) = isvalid(c) && lookup(ID_CHAR, UInt32(c))

## Grapheme breaks

# Grapheme breaks (`graphemes`, `titlecase` of a string, `textwidth` of a string): Julia asks utf8proc, in libjulia, whether there is a
# break between two characters, with a state that carries what the rules of Unicode need of the ones before (regional indicators, emoji
# sequences, Indic conjuncts). Whether there is one depends on the *class* of each of the two characters (its `boundclass` and its Indic
# conjunct break: a few dozen kinds of them) and on the state, so it is a finite automaton: when this package is compiled the automaton is
# found from utf8proc's own function (with a representative of each class of characters, the states that it goes through, and what it answers
# in each), and the program has it as tables, and a table of the class of each character (as runs, like the properties in `strings.jl`).

# the class of a code point: the `boundclass` and `indic_conjunct_break` fields of utf8proc's property of it (the bits after the ten 16-bit
# fields and the five one-bit fields and the width of `utf8proc_property_t`; checked against utf8proc's answers by `test/core/strings.jl`)
function grapheme_class(cp::UInt32)
    bits = unsafe_load(Ptr{UInt32}(utf8proc_property(cp) + 20))
    return UInt8((bits >> 8) & 0xff) | (UInt8((bits >> 16) & 0x3) << 6) # (the boundclass has fewer than 64 values)
end


struct GraphemeAutomaton
    classes::RunTable{UInt8}      # the type (the class, numbered from 0) of each code point
    invalid::UInt8                # the type of a number that is not a code point
    ntypes::Int
    first_break::Vector{Bool}     # [t1 * ntypes + t2 + 1]: a break between a character of type t1 and one of type t2, from the state 0
    first_next::Vector{UInt8}     # the state after (0: the state 0)
    later_break::Vector{Bool}     # [(state - 1) * ntypes + t2 + 1], from a state that is not 0
    later_next::Vector{UInt8}
    plain_break::Vector{Bool}     # [t1 * ntypes + t2 + 1]: `isgraphemebreak(c1, c2)`, with no state
end

function build_grapheme_automaton()
    cps = vcat(UInt32(0):UInt32(0x10ffff), UInt32(0x110000)) # (the last is a number that is not a code point: utf8proc gives it the property of an unassigned one)
    class = Dict{UInt32, UInt8}(cp => grapheme_class(cp) for cp in cps)
    # the types, numbered; a representative of each
    kinds = sort!(unique(values(class)))
    index = Dict{UInt8, UInt8}(k => UInt8(i - 1) for (i, k) in enumerate(kinds))
    rep = Dict{UInt8, UInt32}()
    for cp in cps
        t = index[class[cp]]
        haskey(rep, t) || (rep[t] = cp)
    end
    nt = length(kinds)
    @assert nt < 255
    # the states, found as they are reached: the number that utf8proc gives, and ours
    numbers = Int32[0]
    number_of(v::Int32) = (i = findfirst(==(v), numbers); i === nothing ? (push!(numbers, v); length(numbers)) : i) - 1
    first_break = fill(false, nt * nt)
    first_next = zeros(UInt8, nt * nt)
    plain_break = fill(false, nt * nt)
    for t1 in 0:nt-1, t2 in 0:nt-1
        state = Ref{Int32}(0)
        first_break[t1 * nt + t2 + 1] = utf8proc_break(rep[UInt8(t1)], rep[UInt8(t2)], state)
        first_next[t1 * nt + t2 + 1] = UInt8(number_of(state[]))
        plain_break[t1 * nt + t2 + 1] = ccall(:utf8proc_grapheme_break, Bool, (UInt32, UInt32), rep[UInt8(t1)], rep[UInt8(t2)])
    end
    later_break = Bool[]
    later_next = UInt8[]
    s = 1
    while s < length(numbers)
        # (the state is 1-based here: `numbers[s + 1]` is the state `s`; the character before does not matter once there is a state: tested with each type)
        v = numbers[s + 1]
        for t2 in 0:nt-1
            answers = Set{Tuple{Bool, Int32}}()
            for t1 in 0:nt-1
                state = Ref{Int32}(v)
                b = utf8proc_break(rep[UInt8(t1)], rep[UInt8(t2)], state)
                push!(answers, (b, state[]))
            end
            length(answers) == 1 || error("the grapheme break from the state $v depends on the character before it: $answers")
            (b, next) = only(answers)
            push!(later_break, b)
            push!(later_next, UInt8(number_of(next)))
        end
        s += 1
    end
    length(numbers) < 255 || error("too many states of the grapheme breaks")
    classes = RunTable(cp -> index[class[cp]], UInt8)
    # (each exactly as long as it is, and not as `fill`, `zeros` and `push!` leave them: the room is in the binary, with the table)
    return GraphemeAutomaton(classes, index[class[UInt32(0x110000)]], nt, copy(first_break), copy(first_next), copy(later_break), copy(later_next), copy(plain_break))
end

const GRAPHEMES = build_grapheme_automaton()

@inline function grapheme_type(a::GraphemeAutomaton, c::AbstractChar)
    cp = UInt32(c)
    return cp > 0x10ffff ? a.invalid : lookup(a.classes, cp)
end

# (plain functions, so that they can be tested against Base's: the overrides are these)
@inline function automaton_break!(a::GraphemeAutomaton, state::Ref{Int32}, c1::AbstractChar, c2::AbstractChar)
    if Base.ismalformed(c1) || Base.ismalformed(c2)
        state[] = 0
        return true
    end
    t2 = Int(grapheme_type(a, c2))
    s = state[]
    if s == 0
        i = Int(grapheme_type(a, c1)) * a.ntypes + t2 + 1
        @inbounds state[] = Int32(a.first_next[i])
        return @inbounds a.first_break[i]
    else
        i = (Int(s) - 1) * a.ntypes + t2 + 1
        @inbounds state[] = Int32(a.later_next[i])
        return @inbounds a.later_break[i]
    end
end

@inline function automaton_break(a::GraphemeAutomaton, c1::AbstractChar, c2::AbstractChar)
    (Base.ismalformed(c1) || Base.ismalformed(c2)) && return true
    return @inbounds a.plain_break[Int(grapheme_type(a, c1)) * a.ntypes + Int(grapheme_type(a, c2)) + 1]
end

@override @inline Base.Unicode.isgraphemebreak!(state::Ref{Int32}, c1::AbstractChar, c2::AbstractChar) = automaton_break!(GRAPHEMES, state, c1, c2)
@override @inline Base.Unicode.isgraphemebreak(c1::AbstractChar, c2::AbstractChar) = automaton_break(GRAPHEMES, c1, c2)

## Normalization (`Unicode.normalize`, `isequal_normalized`)

# Julia asks utf8proc to decompose each character of a string (by the options: canonical or compatible decomposition, case folding, lumping of look-alike characters, removal of marks and of ignorable characters), to put the
# marks in the order of their combining classes, and to compose them again (`utf8proc_decompose`, `utf8proc_reencode`): `Base.Unicode.utf8proc_map`. Here the algorithm is utf8proc's, in Julia, over the tables of a `Normalizer`.
#
# What a character is made into by an option set is found by layers, in the order that `utf8proc_decompose_char` has them: the Hangul syllables are decomposed by arithmetic; `rejectna` refuses an unassigned character;
# `stripignore` drops an ignorable one; `lump` replaces some (spaces, dashes, quotes) by an ASCII one; `stripmark` drops a mark; `casefold` replaces it by its folded form; and the decomposition (canonical, or compatible
# with `compat`) replaces it by its parts. What a layer gives goes through the layers again. The table of each layer is what utf8proc gives with that option alone, and the layers are the same as utf8proc's for each of the
# 128 sets of the options that decide this, for every code point (`bench/unicode_layers.jl` checks all of them; the tests, a part of them and the strings), so the options need not be known when compiling.

const HANGUL_SBASE, HANGUL_LBASE, HANGUL_VBASE, HANGUL_TBASE = UInt32(0xac00), UInt32(0x1100), UInt32(0x1161), UInt32(0x11a7)
const HANGUL_LCOUNT, HANGUL_VCOUNT, HANGUL_TCOUNT = UInt32(19), UInt32(21), UInt32(28)
const HANGUL_NCOUNT = HANGUL_VCOUNT * HANGUL_TCOUNT
const HANGUL_SCOUNT = HANGUL_LCOUNT * HANGUL_NCOUNT

# the pairs that compose (`a`, `b` make `c`), `first << 32 | second` sorted, and what each makes. They are found from utf8proc: for a character that has a decomposition (the table of them is given), the last of its characters and
# what the others make of themselves, and then, of the characters that are the first or the second of such a pair, those that utf8proc composes (the Hangul syllables are made by arithmetic, and are not in the table)
struct CompositionTable
    pairs::Vector{UInt64}
    result::Vector{UInt32}
end

function CompositionTable(decomposition::SequenceTable)
    nfc(s) = Base.Unicode.utf8proc_map(s, UTF8PROC_STABLE | UTF8PROC_COMPOSE)
    firsts, seconds = Set{UInt32}(), Set{UInt32}()
    for i in eachindex(decomposition.keys)
        parts = decomposition.pool[decomposition.starts[i]:decomposition.starts[i + 1] - 1] # (the whole decomposition, canonical)
        length(parts) >= 2 || continue
        push!(seconds, parts[end])
        head = nfc(String(collect(Char, parts[1:end-1])))
        length(head) == 1 && push!(firsts, UInt32(first(head)))
        union!(firsts, parts[1:end-1])
    end
    pairs, result = UInt64[], UInt32[]
    for a in sort!(collect(firsts)), b in sort!(collect(seconds))
        c = nfc(string(Char(a), Char(b)))
        if length(c) == 1 && UInt32(first(c)) != a && UInt32(first(c)) != b
            push!(pairs, (UInt64(a) << 32) | b)
            push!(result, UInt32(first(c)))
        end
    end
    order = sortperm(pairs)
    return CompositionTable(pairs[order], result[order])
end

@inline function composed(t::CompositionTable, a::UInt32, b::UInt32)
    key = (UInt64(a) << 32) | b
    i = searchsortedfirst(t.pairs, key)
    return i <= length(t.pairs) && @inbounds(t.pairs[i]) == key ? @inbounds(t.result[i]) : UInt32(0)
end

"""
    Normalizer

The tables of normalization: the categories (what is a mark, what is not assigned), the combining classes, which characters are ignorable, the layers of the decomposition (canonical and compatible decompositions, case foldings, and
the characters that are lumped), the pairs that compose, and utf8proc's messages of the errors that it gives.
"""
struct Normalizer
    category::RunTable{UInt8}
    combining::RunTable{UInt8}
    ignorable::BoolRunTable
    decomposition::SequenceTable
    compatibility::SequenceTable
    casefolding::SequenceTable
    lumping::SequenceTable
    composition::CompositionTable
    invalid::String
    unassigned::String
end

# what utf8proc makes of `cp` with `options` if it is something other than `cp` (and not a Hangul syllable, which is done by arithmetic)
function changed_by(cp::UInt32, options::Integer)
    HANGUL_SBASE <= cp < HANGUL_SBASE + HANGUL_SCOUNT && return nothing
    r = utf8proc_sequence(cp, options)
    return r === nothing || (length(r) == 1 && r[1] == cp) ? nothing : r
end

function Normalizer(category::RunTable{UInt8})
    decomposition = SequenceTable(cp -> changed_by(cp, UTF8PROC_DECOMPOSE))
    return Normalizer(category,
                      RunTable(cp -> UInt8(unsafe_load(Ptr{UInt16}(utf8proc_property(cp) + 2))), UInt8),
                      BoolRunTable(cp -> (r = utf8proc_sequence(cp, UTF8PROC_IGNORE); r !== nothing && isempty(r))),
                      decomposition,
                      SequenceTable(cp -> changed_by(cp, UTF8PROC_DECOMPOSE | UTF8PROC_COMPAT)),
                      SequenceTable(cp -> changed_by(cp, UTF8PROC_CASEFOLD)),
                      SequenceTable(cp -> changed_by(cp, UTF8PROC_LUMP)),
                      CompositionTable(decomposition),
                      unsafe_string(ccall(:utf8proc_errmsg, Cstring, (Cssize_t,), -3)),
                      unsafe_string(ccall(:utf8proc_errmsg, Cstring, (Cssize_t,), -4)))
end

const NORMALIZER = Normalizer(CATEGORY)

@inline is_mark(n::Normalizer, cp::UInt32) = Base.Unicode.UTF8PROC_CATEGORY_MN <= lookup(n.category, cp) <= Base.Unicode.UTF8PROC_CATEGORY_ME
@inline is_unassigned(n::Normalizer, cp::UInt32) = lookup(n.category, cp) == Base.Unicode.UTF8PROC_CATEGORY_CN

## What a code point is made into

# `cp` through the layers of the options, written to `out`; `false` if `rejectna` refuses it
function decompose_codepoint!(n::Normalizer, out::Vector{UInt32}, cp::UInt32, options::Int)
    dec = options & (UTF8PROC_COMPOSE | UTF8PROC_DECOMPOSE) != 0
    if dec && HANGUL_SBASE <= cp < HANGUL_SBASE + HANGUL_SCOUNT
        s = cp - HANGUL_SBASE
        push!(out, HANGUL_LBASE + s ÷ HANGUL_NCOUNT)
        push!(out, HANGUL_VBASE + (s % HANGUL_NCOUNT) ÷ HANGUL_TCOUNT)
        t = s % HANGUL_TCOUNT
        t == 0 || push!(out, HANGUL_TBASE + t)
        return true
    end
    options & UTF8PROC_REJECTNA != 0 && is_unassigned(n, cp) && return false
    options & UTF8PROC_IGNORE != 0 && lookup(n.ignorable, cp) && return true
    if options & UTF8PROC_LUMP != 0
        i = sequence_index(n.lumping, cp)
        i == 0 || (cp = @inbounds n.lumping.pool[n.lumping.starts[i]])
    end
    options & UTF8PROC_STRIPMARK != 0 && is_mark(n, cp) && return true
    if options & UTF8PROC_CASEFOLD != 0
        i = sequence_index(n.casefolding, cp)
        if i != 0
            for j in n.casefolding.starts[i]:n.casefolding.starts[i + 1] - 1
                decompose_codepoint!(n, out, @inbounds(n.casefolding.pool[j]), options) || return false
            end
            return true
        end
    end
    if dec
        table = options & UTF8PROC_COMPAT != 0 ? n.compatibility : n.decomposition
        i = sequence_index(table, cp)
        if i != 0
            for j in table.starts[i]:table.starts[i + 1] - 1
                decompose_codepoint!(n, out, @inbounds(table.pool[j]), options) || return false
            end
            return true
        end
    end
    push!(out, cp)
    return true
end

## utf8proc_map

# The next code point of the UTF-8 in `s` from `i`, and the index after it: 0xffffffff for what utf8proc refuses (the sequences that are too long or cut short, overlong, the surrogates, and what is beyond U+10FFFF;
# it accepts the noncharacters)
@inline function next_utf8(s::AbstractVector{UInt8}, i::Int)
    n = length(s)
    b = @inbounds s[i]
    b < 0x80 && return UInt32(b), i + 1
    if 0xc2 <= b <= 0xdf
        (i + 1 <= n && (@inbounds(s[i + 1]) & 0xc0) == 0x80) || return 0xffffffff, i
        return (UInt32(b & 0x1f) << 6) | UInt32(@inbounds(s[i + 1]) & 0x3f), i + 2
    elseif 0xe0 <= b <= 0xef
        (i + 2 <= n && (@inbounds(s[i + 1]) & 0xc0) == 0x80 && (@inbounds(s[i + 2]) & 0xc0) == 0x80) || return 0xffffffff, i
        cp = (UInt32(b & 0x0f) << 12) | (UInt32(@inbounds(s[i + 1]) & 0x3f) << 6) | UInt32(@inbounds(s[i + 2]) & 0x3f)
        (cp < 0x800 || 0xd800 <= cp < 0xe000) && return 0xffffffff, i
        return cp, i + 3
    elseif 0xf0 <= b <= 0xf4
        (i + 3 <= n && (@inbounds(s[i + 1]) & 0xc0) == 0x80 && (@inbounds(s[i + 2]) & 0xc0) == 0x80 && (@inbounds(s[i + 3]) & 0xc0) == 0x80) || return 0xffffffff, i
        cp = (UInt32(b & 0x07) << 18) | (UInt32(@inbounds(s[i + 1]) & 0x3f) << 12) | (UInt32(@inbounds(s[i + 2]) & 0x3f) << 6) | UInt32(@inbounds(s[i + 3]) & 0x3f)
        (cp < 0x10000 || cp > 0x10ffff) && return 0xffffffff, i
        return cp, i + 4
    end
    return 0xffffffff, i
end

function push_utf8!(out::Vector{UInt8}, cp::UInt32)
    if cp < 0x80
        push!(out, UInt8(cp))
    elseif cp < 0x800
        push!(out, UInt8(0xc0 | (cp >> 6)))
        push!(out, UInt8(0x80 | (cp & 0x3f)))
    elseif cp < 0x10000
        push!(out, UInt8(0xe0 | (cp >> 12)))
        push!(out, UInt8(0x80 | ((cp >> 6) & 0x3f)))
        push!(out, UInt8(0x80 | (cp & 0x3f)))
    else
        push!(out, UInt8(0xf0 | (cp >> 18)))
        push!(out, UInt8(0x80 | ((cp >> 12) & 0x3f)))
        push!(out, UInt8(0x80 | ((cp >> 6) & 0x3f)))
        push!(out, UInt8(0x80 | (cp & 0x3f)))
    end
    return out
end

# the marks in the order of their combining classes, as `utf8proc_decompose` leaves them (a pair that is out of order is swapped, and the one before it is looked at again)
function order_marks!(n::Normalizer, buffer::Vector{UInt32})
    pos = 1
    len = length(buffer)
    while pos < len
        c1 = lookup(n.combining, @inbounds buffer[pos])
        c2 = lookup(n.combining, @inbounds buffer[pos + 1])
        if c1 > c2 && c2 > 0
            @inbounds buffer[pos], buffer[pos + 1] = buffer[pos + 1], buffer[pos]
            pos > 1 ? (pos -= 1) : (pos += 1)
        else
            pos += 1
        end
    end
    return buffer
end

# the newlines and the control characters (`utf8proc_reencode`)
function convert_newlines(buffer::Vector{UInt32}, options::Int)
    out = UInt32[]
    r = 1
    len = length(buffer)
    while r <= len
        uc = @inbounds buffer[r]
        if uc == 0x0d && r < len && @inbounds(buffer[r + 1]) == 0x0a
            r += 1
        end
        if uc == 0x0a || uc == 0x0d || uc == 0x85 || (options & UTF8PROC_STRIPCC != 0 && (uc == 0x0b || uc == 0x0c))
            if options & UTF8PROC_NLF2LS != 0
                push!(out, options & UTF8PROC_NLF2PS != 0 ? 0x0000000a : 0x00002028)
            else
                push!(out, options & UTF8PROC_NLF2PS != 0 ? 0x00002029 : 0x00000020)
            end
        elseif options & UTF8PROC_STRIPCC != 0 && (uc < 0x20 || (uc >= 0x7f && uc < 0xa0))
            uc == 0x09 && push!(out, 0x00000020)
        else
            push!(out, uc)
        end
        r += 1
    end
    return out
end

# the characters that are composed, in place; the length of what is left
function compose!(n::Normalizer, buffer::Vector{UInt32})
    wpos = 0
    starter = 0
    max_class = -1
    for rpos in 1:length(buffer)
        cur = @inbounds buffer[rpos]
        class = Int(lookup(n.combining, cur))
        if starter != 0 && class > max_class
            st = @inbounds buffer[starter]
            l = st - HANGUL_LBASE
            if l < HANGUL_LCOUNT
                v = cur - HANGUL_VBASE
                if v < HANGUL_VCOUNT
                    @inbounds buffer[starter] = HANGUL_SBASE + (l * HANGUL_VCOUNT + v) * HANGUL_TCOUNT
                    continue
                end
            end
            s = st - HANGUL_SBASE
            if s < HANGUL_SCOUNT && s % HANGUL_TCOUNT == 0
                t = cur - HANGUL_TBASE
                if 0 < t < HANGUL_TCOUNT
                    @inbounds buffer[starter] = st + t
                    continue
                end
            end
            c = composed(n.composition, st, cur)
            if c != 0
                @inbounds buffer[starter] = c
                continue
            end
        end
        wpos += 1
        @inbounds buffer[wpos] = cur
        if class != 0
            class > max_class && (max_class = class)
        else
            starter = wpos
            max_class = -1
        end
    end
    return wpos
end

function normalize_utf8(n::Normalizer, str::Union{String, SubString{String}}, options::Int, chartransform::F) where {F}
    bytes = codeunits(str)
    buffer = UInt32[]
    i = 1
    while i <= length(bytes)
        cp, i = next_utf8(bytes, i)
        cp == 0xffffffff && error(n.invalid)
        decompose_codepoint!(n, buffer, UInt32(chartransform(cp)), options) || error(n.unassigned)
    end
    options & (UTF8PROC_COMPOSE | UTF8PROC_DECOMPOSE) != 0 && order_marks!(n, buffer)
    options & (UTF8PROC_NLF2LS | UTF8PROC_NLF2PS | UTF8PROC_STRIPCC) != 0 && (buffer = convert_newlines(buffer, options))
    options & UTF8PROC_COMPOSE != 0 && resize!(buffer, compose!(n, buffer))
    out = UInt8[]
    for cp in buffer
        push_utf8!(out, cp)
    end
    return String(out)
end

@override Base.Unicode.utf8proc_map(str::Union{String, SubString{String}}, options::Integer, chartransform::F) where {F} = normalize_utf8(NORMALIZER, str, Int(options), chartransform)
