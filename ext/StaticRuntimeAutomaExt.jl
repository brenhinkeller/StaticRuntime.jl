# The patterns of `Regex` for `libraries = :replace` (see `src/overrides/regex_replace.jl`): a pattern is parsed here, made into a deterministic automaton over the bytes of UTF-8 by Automa, and
# the tables of the automaton are what the program has.
#
# What is accepted: literals, `.`, bracket classes and the escapes of classes (`\d \w \s \p{..}` ...), groups (capturing, named, `(?:..)`, flags as `(?i)` and `(?i:..)`), `|`, the repetitions
# `* + ? {n} {n,} {n,m}`, and the anchors `^`, `$`, `\A`, `\z`, `\Z` at the start and the end of the pattern. What is not (an `ArgumentError` says which): the repetitions that are lazy or
# possessive, backreferences, assertions of what is before and after (`\b`, `(?=..)`, `(?<=..)`), atomic groups, recursion, conditions and the verbs of PCRE2; and the groups that
# can not be told apart by an automaton (`(a*)(a*)`: Automa refuses the actions that are not determined). A class of characters is not parsed here: the code points that PCRE2 says it matches (all of
# them are asked, once for each class) are made into the bytes that encode them, so a class is what PCRE2 says it is (its flags, `\w` of Unicode, `[[:alpha:]]`, caseless) by construction.
module StaticRuntimeAutomaExt

using StaticRuntime: StaticRuntime, RegexProgram
using Automa: Automa
using Automa: RE, ByteSet

## What a pattern is, once parsed

abstract type Node end
struct Chars <: Node; ranges::Vector{UnitRange{UInt32}}; end   # the code points that a character matches
struct Cat <: Node; items::Vector{Node}; end
struct Alt <: Node; items::Vector{Node}; end
struct Rep <: Node; item::Node; lo::Int; hi::Int; end            # `hi` is -1 for no limit
struct Group <: Node; item::Node; index::Int; end                # `index` is 0 for a group that is not captured
struct Anchor <: Node; kind::Symbol; end                         # `:bos`, `:bol`, `:eos`, `:eosnl`, `:eol`

unsupported(pattern, what) = throw(ArgumentError("a Regex with $what is not supported with `libraries = :replace` (pattern: $(repr(pattern)))"))

mutable struct Flags
    caseless::Bool
    dotall::Bool
    multiline::Bool
    extended::Bool
end
Base.copy(f::Flags) = Flags(f.caseless, f.dotall, f.multiline, f.extended)

mutable struct Parser
    pattern::String
    options::UInt32
    pos::Int            # the byte that is next
    flags::Flags
    ngroups::Int
    names::Vector{String}
end

peek(p::Parser) = p.pos <= ncodeunits(p.pattern) ? p.pattern[p.pos] : nothing
function advance!(p::Parser)
    c = p.pattern[p.pos]
    p.pos = nextind(p.pattern, p.pos)
    return c
end
looking_at(p::Parser, s::AbstractString) = startswith(SubString(p.pattern, p.pos), s)

## Sets of code points, asked of PCRE2

const ORACLES = Dict{Tuple{String, UInt32}, Vector{UnitRange{UInt32}}}()

# Whether a code point is valid text (not a surrogate)
valid_point(cp) = cp < 0xd800 || cp > 0xdfff

# The ranges of the code points that the expression (a class, an escape, `.`) matches, as the options (those of the pattern, with the flags in effect) say
function oracle_ranges(expr::String, options::UInt32)
    get!(ORACLES, (expr, options)) do
        re = Regex(string("\\A(?:", expr, ")\\z"), options, Base.DEFAULT_MATCH_OPTS)
        Base.compile(re)
        data = Base.PCRE.create_match_data(re.regex)
        ranges = UnitRange{UInt32}[]
        start = UInt32(0)
        inside = false
        buffer = Vector{UInt8}(undef, 4)
        for cp in UInt32(0):UInt32(0x110000)
            hit = false
            if cp <= 0x10ffff && valid_point(cp)
                text = string(Char(cp))
                hit = Base.PCRE.exec(re.regex, text, 0, re.match_options, data)
            end
            if hit && !inside
                start, inside = cp, true
            elseif !hit && inside
                push!(ranges, start:(cp - 1))
                inside = false
            end
        end
        Base.PCRE.free_match_data(data)
        ranges
    end
end

# The options of a pattern with the flags that are in effect where a part of it is
function options_with(p::Parser)
    o = p.options & ~(Base.PCRE.CASELESS | Base.PCRE.DOTALL | Base.PCRE.MULTILINE | Base.PCRE.EXTENDED)
    p.flags.caseless && (o |= Base.PCRE.CASELESS)
    p.flags.dotall && (o |= Base.PCRE.DOTALL)
    p.flags.multiline && (o |= Base.PCRE.MULTILINE)
    p.flags.extended && (o |= Base.PCRE.EXTENDED)
    return o
end

# The characters that are the same letter in another case (a letter of each case: the characters that have the same lowercase of their uppercase)
const ORBITS = Ref{Dict{UInt32, Vector{UInt32}}}()
function case_orbit(cp::UInt32)
    if !isassigned(ORBITS)
        d = Dict{UInt32, Vector{UInt32}}()
        for c in UInt32(0):UInt32(0x10ffff)
            valid_point(c) || continue
            key = UInt32(lowercase(uppercase(Char(c))))
            if key != c || uppercase(Char(c)) != Char(c) || lowercase(Char(c)) != Char(c)
                push!(get!(Vector{UInt32}, d, key), c)
            end
        end
        ORBITS[] = d
    end
    key = UInt32(lowercase(uppercase(Char(cp))))
    members = get(ORBITS[], key, UInt32[])
    return unique!(UInt32[cp; key; members])
end

function sorted_ranges(points::Vector{UInt32})
    sort!(points)
    ranges = UnitRange{UInt32}[]
    for cp in points
        if !isempty(ranges) && cp == last(ranges[end]) + 1
            ranges[end] = first(ranges[end]):cp
        elseif isempty(ranges) || cp > last(ranges[end])
            push!(ranges, cp:cp)
        end
    end
    return ranges
end

literal(p::Parser, c::Char) = Chars(p.flags.caseless ? sorted_ranges(case_orbit(UInt32(c))) : [UInt32(c):UInt32(c)])

## The parser

function parse_pattern(pattern::String, options::UInt32)
    options & Base.PCRE.UTF != 0 || throw(ArgumentError("a Regex that is not in UTF-8 mode (the `a` flag) is not supported with `libraries = :replace` (pattern: $(repr(pattern)))"))
    options & Base.PCRE.LITERAL == 0 || unsupported(pattern, "the option `LITERAL`")
    flags = Flags(options & Base.PCRE.CASELESS != 0, options & Base.PCRE.DOTALL != 0, options & Base.PCRE.MULTILINE != 0, options & Base.PCRE.EXTENDED != 0)
    p = Parser(pattern, options, 1, flags, 0, String[])
    startswith(pattern, "(*") && unsupported(pattern, "a verb or an option at the start (`(*UCP)`, `(*UTF)`, ...)")
    node = parse_alt(p)
    p.pos <= ncodeunits(pattern) && throw(ArgumentError("unmatched closing parenthesis in the pattern $(repr(pattern))"))
    return node, p
end

function parse_alt(p::Parser)
    saved = copy(p.flags)
    alts = Node[parse_seq(p)]
    while peek(p) == '|'
        advance!(p)
        push!(alts, parse_seq(p))
    end
    p.flags = saved # (flags that a group sets last to its end)
    return length(alts) == 1 ? alts[1] : Alt(alts)
end

function parse_seq(p::Parser)
    items = Node[]
    while true
        skip_extended!(p)
        c = peek(p)
        (c === nothing || c == '|' || c == ')') && break
        atom = parse_atom(p)
        atom === nothing && continue
        push!(items, parse_quantifiers(p, atom))
    end
    return length(items) == 1 ? items[1] : Cat(items)
end

# in free-spacing mode (`x`): whitespace is not part of the pattern, and `#` starts a comment to the end of the line
function skip_extended!(p::Parser)
    p.flags.extended || return
    while (c = peek(p)) !== nothing
        if c in (' ', '\t', '\n', '\r', '\f', '\v')
            advance!(p)
        elseif c == '#'
            while (c = peek(p)) !== nothing && c != '\n'
                advance!(p)
            end
        else
            break
        end
    end
end

function parse_quantifiers(p::Parser, atom::Node)
    while true
        skip_extended!(p)
        c = peek(p)
        lo, hi = if c == '*'
            advance!(p)
            (0, -1)
        elseif c == '+'
            advance!(p)
            (1, -1)
        elseif c == '?'
            advance!(p)
            (0, 1)
        elseif c == '{'
            bounds = parse_braces!(p)
            bounds === nothing && return atom
            bounds
        else
            return atom
        end
        atom isa Anchor && unsupported(p.pattern, "a repeated assertion")
        after = peek(p)
        after == '?' && unsupported(p.pattern, "a lazy repetition (`$(c)?`)")
        after == '+' && unsupported(p.pattern, "a possessive repetition (`$(c)+`)")
        (lo > 1000 || hi > 1000) && unsupported(p.pattern, "a repetition of more than 1000")
        atom = Rep(atom, lo, hi)
    end
end

# `{n}`, `{n,}` and `{n,m}`: the bounds, or `nothing` (and nothing consumed) where it is not a repetition, as in PCRE2, where `{` is then a character
function parse_braces!(p::Parser)
    m = match(r"\G\{(\d+)(?:(,)(\d*))?\}", p.pattern, p.pos)
    m === nothing && return nothing
    lo = parse(Int, m.captures[1])
    hi = m.captures[2] === nothing ? lo : isempty(m.captures[3]) ? -1 : parse(Int, m.captures[3])
    hi != -1 && hi < lo && throw(ArgumentError("numbers out of order in {} quantifier in the pattern $(repr(p.pattern))"))
    p.pos += ncodeunits(m.match)
    return lo, hi
end

function parse_atom(p::Parser)
    c = advance!(p)
    if c == '('
        return parse_group(p)
    elseif c == '['
        return Chars(oracle_ranges(read_class!(p), options_with(p)))
    elseif c == '.'
        return Chars(oracle_ranges(".", options_with(p)))
    elseif c == '^'
        return Anchor(p.flags.multiline ? :bol : :bos)
    elseif c == '$'
        return Anchor(p.options & Base.PCRE.DOLLAR_ENDONLY != 0 && !p.flags.multiline ? :eos : p.flags.multiline ? :eol : :eosnl)
    elseif c == '\\'
        return parse_escape(p)
    elseif c in ('*', '+', '?')
        throw(ArgumentError("quantifier does not follow a repeatable item in the pattern $(repr(p.pattern))"))
    else
        return literal(p, c)
    end
end

# the text of a bracket class, with its `[` (which is read) and `]`: a `]` first is a character, `\` escapes, and `[:alpha:]` is inside it
function read_class!(p::Parser)
    start = p.pos - 1
    peek(p) == '^' && advance!(p)
    peek(p) == ']' && advance!(p)
    while true
        c = peek(p)
        c === nothing && throw(ArgumentError("missing terminating ] for character class in the pattern $(repr(p.pattern))"))
        if c == '\\'
            advance!(p)
            peek(p) === nothing || advance!(p)
        elseif c == '[' && (looking_at(p, "[:") || looking_at(p, "[.") || looking_at(p, "[="))
            close = findnext(string(p.pattern[nextind(p.pattern, p.pos)], ']'), p.pattern, p.pos)
            close === nothing ? advance!(p) : (p.pos = last(close) + 1)
        elseif c == ']'
            advance!(p)
            break
        else
            advance!(p)
        end
    end
    return p.pattern[start:prevind(p.pattern, p.pos)]
end

function parse_group(p::Parser)
    if peek(p) == '*'
        unsupported(p.pattern, "a verb (`(*...)`)")
    elseif peek(p) != '?'
        p.ngroups += 1
        index = p.ngroups
        push!(p.names, "")
        return finish_group(p, index)
    end
    advance!(p) # the `?`
    if looking_at(p, ":")
        advance!(p)
        return finish_group(p, 0)
    elseif looking_at(p, "<=") || looking_at(p, "<!") || looking_at(p, "=") || looking_at(p, "!")
        unsupported(p.pattern, "an assertion of what comes before or after (a lookahead or lookbehind)")
    elseif looking_at(p, ">")
        unsupported(p.pattern, "an atomic group")
    elseif looking_at(p, "#")
        while (c = peek(p)) !== nothing && c != ')'
            advance!(p)
        end
        peek(p) == ')' || throw(ArgumentError("missing ) after (?# comment in the pattern $(repr(p.pattern))"))
        advance!(p)
        return nothing
    elseif looking_at(p, "<") || looking_at(p, "P<") || looking_at(p, "'")
        looking_at(p, "P") && advance!(p)
        close = advance!(p) == '<' ? '>' : '\''
        name = IOBuffer()
        while (c = peek(p)) !== nothing && c != close
            write(name, advance!(p))
        end
        peek(p) == close || throw(ArgumentError("syntax error in subpattern name (missing terminator?) in the pattern $(repr(p.pattern))"))
        advance!(p)
        p.ngroups += 1
        push!(p.names, String(take!(name)))
        return finish_group(p, p.ngroups)
    elseif looking_at(p, "|")
        unsupported(p.pattern, "a branch reset group")
    elseif looking_at(p, "P=") || looking_at(p, "P>") || looking_at(p, "R") || looking_at(p, "(") || looking_at(p, "&") || looking_at(p, "C") || (peek(p) !== nothing && (isdigit(peek(p)) || peek(p) in ('+', '-') && p.pos < ncodeunits(p.pattern) && isdigit(p.pattern[nextind(p.pattern, p.pos)])))
        unsupported(p.pattern, "a backreference, a recursion, a subroutine or a condition")
    end
    # flags: `(?i)`, `(?-i)`, `(?i-s:...)`
    on = true
    flags = copy(p.flags)
    while (c = peek(p)) !== nothing
        c == ')' || c == ':' ? break : advance!(p)
        if c == '-'
            on = false
        elseif c == 'i'
            flags.caseless = on
        elseif c == 's'
            flags.dotall = on
        elseif c == 'm'
            flags.multiline = on
        elseif c == 'x'
            flags.extended = on
        else
            unsupported(p.pattern, "the flag `$c` in a group")
        end
    end
    c = peek(p)
    c === nothing && throw(ArgumentError("missing closing parenthesis in the pattern $(repr(p.pattern))"))
    advance!(p)
    if c == ')' # the flags last to the end of the group that is open
        p.flags = flags
        return nothing
    end
    saved = p.flags
    p.flags = flags
    node = finish_group(p, 0)
    p.flags = saved
    return node
end

function finish_group(p::Parser, index::Int)
    inner = parse_alt(p)
    peek(p) == ')' || throw(ArgumentError("missing closing parenthesis in the pattern $(repr(p.pattern))"))
    advance!(p)
    return Group(inner, index)
end

const SIMPLE_ESCAPES = Dict('n' => '\n', 't' => '\t', 'r' => '\r', 'f' => '\f', 'e' => '\e', 'a' => '\a', 'v' => '\v')

function parse_escape(p::Parser)
    c = peek(p)
    c === nothing && throw(ArgumentError("\\ at end of the pattern $(repr(p.pattern))"))
    advance!(p)
    if c in ('d', 'D', 'w', 'W', 's', 'S', 'h', 'H', 'N')
        return Chars(oracle_ranges(string('\\', c), options_with(p)))
    elseif c in ('p', 'P')
        start = p.pos - 2
        if peek(p) == '{'
            while (d = peek(p)) !== nothing && d != '}'
                advance!(p)
            end
            advance!(p)
        else
            advance!(p)
        end
        return Chars(oracle_ranges(p.pattern[start:prevind(p.pattern, p.pos)], options_with(p)))
    elseif c == 'A'
        return Anchor(:bos)
    elseif c == 'z'
        return Anchor(:eos)
    elseif c == 'Z'
        return Anchor(:eosnl)
    elseif c == 'b'
        return Anchor(:wordb)
    elseif c == 'B'
        return Anchor(:notwordb)
    elseif c == 'G'
        return Anchor(:offset)
    elseif c == 'K'
        unsupported(p.pattern, "the escape `\\K`")
    elseif c in ('R', 'X', 'C')
        unsupported(p.pattern, "the escape `\\$c`")
    elseif c in ('1', '2', '3', '4', '5', '6', '7', '8', '9', 'g', 'k')
        unsupported(p.pattern, "a backreference")
    elseif c == 'Q'
        stop = findnext("\\E", p.pattern, p.pos)
        text = stop === nothing ? p.pattern[p.pos:end] : p.pattern[p.pos:prevind(p.pattern, first(stop))]
        p.pos = stop === nothing ? ncodeunits(p.pattern) + 1 : last(stop) + 1
        return Cat(Node[literal(p, ch) for ch in text])
    elseif c == 'E'
        return nothing
    elseif haskey(SIMPLE_ESCAPES, c)
        return literal(p, SIMPLE_ESCAPES[c])
    elseif c == '0'
        return literal(p, '\0')
    elseif c == 'x'
        if peek(p) == '{'
            close = findnext('}', p.pattern, p.pos)
            close === nothing && throw(ArgumentError("missing terminating } in the pattern $(repr(p.pattern))"))
            cp = parse(UInt32, p.pattern[nextind(p.pattern, p.pos):prevind(p.pattern, close)]; base = 16)
            p.pos = close + 1
            return literal(p, Char(cp))
        end
        m = match(r"\G[0-9a-fA-F]{0,2}", p.pattern, p.pos)
        digits = m.match
        p.pos += ncodeunits(digits)
        return literal(p, Char(isempty(digits) ? 0x00 : parse(UInt8, digits; base = 16)))
    elseif c == 'u' # (`ALT_BSUX`, which the options of a `Regex` have)
        m = match(r"\G[0-9a-fA-F]{4}", p.pattern, p.pos)
        m === nothing && throw(ArgumentError("PCRE2 does not support \\F, \\L, \\l, \\N{name}, \\U, or \\u in the pattern $(repr(p.pattern))"))
        p.pos += 4
        return literal(p, Char(parse(UInt32, m.match; base = 16)))
    elseif isletter(c) || isdigit(c)
        unsupported(p.pattern, "the escape `\\$c`")
    else
        return literal(p, c)
    end
end

## From the tree to Automa

# the sequences of byte ranges that encode the code points `lo` to `hi` (UTF-8), as the ones that are made of ranges of bytes of the same length
function utf8_sequences!(out::Vector{Vector{UnitRange{UInt8}}}, lo::UInt32, hi::UInt32)
    lo > hi && return
    if lo <= 0xdfff && hi >= 0xd800 # (the surrogates are not characters)
        lo < 0xd800 && utf8_sequences!(out, lo, UInt32(0xd7ff))
        hi > 0xdfff && utf8_sequences!(out, UInt32(0xe000), hi)
        return
    end
    for max in (UInt32(0x7f), UInt32(0x7ff), UInt32(0xffff))
        if lo <= max < hi
            utf8_sequences!(out, lo, max)
            utf8_sequences!(out, max + UInt32(1), hi)
            return
        end
    end
    if hi <= 0x7f
        push!(out, [UInt8(lo):UInt8(hi)])
        return
    end
    for i in 1:3
        m = (UInt32(1) << (6i)) - UInt32(1)
        if lo & ~m != hi & ~m
            if lo & m != 0
                utf8_sequences!(out, lo, lo | m)
                utf8_sequences!(out, (lo | m) + UInt32(1), hi)
                return
            end
            if hi & m != m
                utf8_sequences!(out, lo, (hi & ~m) - UInt32(1))
                utf8_sequences!(out, hi & ~m, hi)
                return
            end
        end
    end
    a, b = codeunits(string(Char(lo))), codeunits(string(Char(hi)))
    push!(out, UnitRange{UInt8}[a[k]:b[k] for k in eachindex(a)])
    return
end

function chars_re(node::Chars)
    sequences = Vector{Vector{UnitRange{UInt8}}}()
    for r in node.ranges
        utf8_sequences!(sequences, first(r), last(r))
    end
    isempty(sequences) && return RE(:set, Any[ByteSet()]) # (no character: matches nothing)
    alternatives = RE[RE(:cat, Any[RE(:set, Any[ByteSet(r)]) for r in seq]) for seq in sequences]
    return length(alternatives) == 1 ? alternatives[1] : RE(:alt, Any[alternatives...])
end

function to_re(node::Node)
    if node isa Chars
        return chars_re(node)
    elseif node isa Cat
        return RE(:cat, Any[to_re(x) for x in node.items])
    elseif node isa Alt
        return RE(:alt, Any[to_re(x) for x in node.items])
    elseif node isa Group
        inner = to_re(node.item)
        node.index == 0 && return inner
        wrapped = RE(:cat, Any[inner]) # (a node of its own, for the actions: the one of a group inside it is not the same)
        Automa.onenter!(wrapped, Symbol("s", node.index))
        Automa.onexit!(wrapped, Symbol("e", node.index))
        return wrapped
    elseif node isa Rep
        item = node.item
        parts = Any[to_re(item) for _ in 1:node.lo]
        if node.hi == -1
            push!(parts, RE(:rep, Any[to_re(item)]))
        elseif node.hi > node.lo
            tail = RE(:cat, Any[])
            for _ in 1:(node.hi - node.lo)
                tail = RE(:alt, Any[RE(:cat, Any[to_re(item), tail]), RE(:cat, Any[])])
            end
            push!(parts, tail)
        end
        return RE(:cat, parts)
    else
        error("an assertion that is in the middle of the pattern")
    end
end

## The program

function StaticRuntime.build_regex_program(pattern::String, options::UInt32)
    node, p = parse_pattern(pattern, options)
    # the anchors: only as the first and the last of the pattern
    items = node isa Cat ? copy(node.items) : Node[node]
    anchor_start = anchor_end = 0x00
    if !isempty(items) && items[1] isa Anchor && items[1].kind in (:bos, :bol, :wordb, :notwordb, :offset)
        kind = popfirst!(items).kind
        anchor_start = kind === :bos ? 0x01 : kind === :bol ? 0x02 : kind === :wordb ? 0x03 : kind === :notwordb ? 0x04 : 0x05
    end
    if !isempty(items) && items[end] isa Anchor && items[end].kind in (:eos, :eosnl, :eol, :wordb, :notwordb)
        kind = pop!(items).kind
        anchor_end = kind === :eos ? 0x01 : kind === :eosnl ? 0x02 : kind === :eol ? 0x03 : kind === :wordb ? 0x04 : 0x05
    end
    any(x -> contains_anchor(x), items) && unsupported(pattern, "an anchor in the middle of the pattern, or in an alternative")
    re = to_re(Cat(items))
    machine = try
        Automa.compile(re; unambiguous = true)
    catch err
        err isa ErrorException || rethrow()
        throw(ArgumentError("the groups of the pattern $(repr(pattern)) can not be told apart by an automaton: $(err.msg)"))
    end
    # (what `\b` looks at: the characters of a word, which are asked of PCRE2 as the others are)
    word = UInt32[]
    if anchor_start in (0x03, 0x04) || anchor_end in (0x04, 0x05)
        for r in oracle_ranges("\\w", p.options & ~(Base.PCRE.CASELESS | Base.PCRE.DOTALL | Base.PCRE.MULTILINE | Base.PCRE.EXTENDED))
            push!(word, first(r), last(r))
        end
    end
    return make_program(pattern, options, p, machine, anchor_start, anchor_end, word)
end

contains_anchor(node::Anchor) = true
contains_anchor(node::Union{Cat, Alt}) = any(contains_anchor, node.items)
contains_anchor(node::Union{Rep, Group}) = contains_anchor(node.item)
contains_anchor(node::Chars) = false

# the code of an action: `s3` is 3 (the group starts), `e3` is -3 (it ends)
function action_code(name::Symbol)
    s = String(name)
    k = parse(Int, s[2:end])
    return s[1] == 's' ? k : -k
end

function make_program(pattern, options, p::Parser, machine, anchor_start, anchor_end, word)
    n = machine.n_states
    trans = zeros(Int32, n * 256)
    actions = zeros(Int32, n * 256)
    lists = Vector{Vector{Int32}}()
    list_ids = Dict{Vector{Int32}, Int32}()
    list_id(codes::Vector{Int32}) = isempty(codes) ? Int32(0) : get!(list_ids, codes) do
        push!(lists, codes)
        Int32(length(lists))
    end
    for node in Automa.traverse(machine.start)
        for (edge, target) in node.edges
            codes = Int32[action_code(a.name) for a in edge.actions]
            id = list_id(codes)
            for b in edge.labels
                at = (node.state - 1) * 256 + Int(b) + 1
                trans[at] = Int32(target.state)
                actions[at] = id
            end
        end
    end
    final = [s in machine.final_states for s in 1:n]
    ends = zeros(Int32, n)
    for (state, list) in machine.eof_actions
        ends[state] = list_id(Int32[action_code(a.name) for a in list])
    end
    list_start = Int32[1]
    list_data = Int32[]
    for codes in lists
        append!(list_data, codes)
        push!(list_start, length(list_data) + 1)
    end
    start = machine.start.state
    first_bytes = [trans[(start - 1) * 256 + b + 1] != 0 for b in 0:255]
    return RegexProgram(pattern, options, p.ngroups, copy(p.names), n, Int32(start), trans, actions, final, ends, list_start, list_data,
                        anchor_start, anchor_end, first_bytes, final[start], word)
end

end
