# Regex without PCRE2 (`libraries = :replace`): a matcher in Julia, over tables that are made when the program is compiled.
#
# `Regex` of Base keeps a compiled pattern as an address of PCRE2 (`regex.regex`), and calls the functions of `Base.PCRE` with it: `compile`, `exec`, the vector of
# offsets that `ovec_ptr` gives, the names of the groups. With `libraries = :replace` each of those is replaced (`replace_on_target!(:replace, ...)`, see registry.jl)
# by one here, so that what Base does with a `Regex` (`match`, `occursin`, `eachmatch`, `replace`, `split`) is Base's, and only what is under it is not PCRE2's.
#
# The pattern is made into a deterministic automaton over the bytes of UTF-8 when the program is compiled, by the extension for Automa (`ext/StaticRuntimeAutomaExt.jl`: the
# parser of the patterns, and Automa for the automaton, with the groups as its actions), and the program has the tables of it: the matcher here only follows them. So
# a pattern is known when the program is compiled (a literal, `r"..."`, or a `Regex` that is a constant of the program: the compiling finds them), and one that is made when the program
# runs, and is not one of those, is an error. The meaning of a pattern is that of PCRE2 for what is accepted (the parser says what is not, when compiling), with
# the match that is the longest at the first place where there is one (PCRE2 takes the first that its rules give, which is the same for a pattern that does not have `|` or
# `?` where the shorter way is the one that those prefer, and is not for the others).

# What a pattern is made into: `trans` and `actions` are the tables of states by the 256 values of a byte, `ends` the actions at the end of a match in a state, and an action is
# `k` (the group `k` starts here) or `-k` (it ends here), in the lists that `list_start` and `list_data` have
struct RegexProgram
    pattern::String
    options::UInt32
    ngroups::Int
    names::Vector{String}      # of the groups 1..ngroups ("" for one that has none)
    nstates::Int
    start::Int32
    trans::Vector{Int32}       # (state - 1) * 256 + byte + 1: the next state, 0 for none
    actions::Vector{Int32}     # the same index: the list of actions on that transition (0 for none)
    final::Vector{Bool}        # of each state
    ends::Vector{Int32}        # of each state: the list of actions when a match ends there (0 for none)
    list_start::Vector{Int32}  # of each list: where its actions start in `list_data` (and `list_start[id + 1]` is where they end)
    list_data::Vector{Int32}
    anchor_start::UInt8        # 0: none, 1: the start of the subject (`^`, `\A`), 2: the start of a line (`^` with `m`), 3: a word boundary (`\b`), 4: not one (`\B`), 5: the offset that the match starts from (`\G`)
    anchor_end::UInt8          # 0: none, 1: the end of the subject (`\z`), 2: that or before a newline that ends it (`$`, `\Z`), 3: the end of a line (`$` with `m`), 4: a word boundary (`\b`), 5: not one (`\B`)
    first::Vector{Bool}        # of each byte: whether a match can start with it
    nullable::Bool             # whether it matches the empty string
    word::Vector{UInt32}       # for `\b` and `\B`: the code points of `\w`, as ranges (first, last, first, last, ...), in order
end

# The programs of the patterns that a program has, by the pattern and the options of the `Regex`, and the list that an address of a program is the number in: an object of the program (see `per_program`). It has those
# that are registered when the compilation starts, and the compiling adds those of the `Regex`es that are constants of the program.
struct RegexTable
    index::Dict{Tuple{String,UInt32},Int}
    programs::Vector{RegexProgram}
end
regex_table() = per_program(RegexTable, RegexTable)

function add_regex!(table::RegexTable, key::Tuple{String,UInt32}, program)
    haskey(table.index, key) && return nothing
    push!(table.programs, program)
    table.index[key] = length(table.programs)
    return nothing
end

function new_program_object(::Type{RegexTable}, c)
    table = RegexTable(Dict{Tuple{String,UInt32},Int}(), RegexProgram[])
    for key in sort!(collect(keys(c.registered.regexes))) # (in the order of the patterns: the program is the same however they were registered)
        add_regex!(table, key, c.registered.regexes[key])
    end
    return table
end

"""
    register_regex!(pattern, options = Base.DEFAULT_COMPILER_OPTS)

Register a pattern for the programs that are made with `libraries = :replace`, for a `Regex` that the program makes when it runs: the programs of the `Regex`es that are constants of a program are made when it is
compiled, without this. It needs the extension for Automa (`using Automa`), and throws an `ArgumentError` for a pattern that it does not accept. What it returns is the program of the pattern.
"""
function register_regex!(pattern::AbstractString, options::Integer = Base.DEFAULT_COMPILER_OPTS)
    key = (String(pattern), UInt32(options))
    haskey(REGISTRY.regexes, key) && return REGISTRY.regexes[key]::RegexProgram
    program = build_regex_program(key[1], key[2])::RegexProgram
    register_regex_program!(key, program)
    return program
end

# (the extension has the method for a `String` and a `UInt32`)
build_regex_program(pattern, options) =
    throw(ArgumentError("`libraries = :replace` makes Regex with Automa: `using Automa` first (pattern: $(repr(pattern)))"))

## What replaces the functions of `Base.PCRE`

# the address of a program is its number in the list (`compile`), and what has it is a `Regex` that is a field of a program
regex_program(re::Ptr{Cvoid}) = @inbounds regex_table().programs[Int(UInt(re))]

function replaced_pcre_compile(pattern::AbstractString, options::Integer)
    index = get(regex_table().index, (String(pattern), UInt32(options)), 0)
    index == 0 && error("Regex made when the program runs is not supported with `libraries = :replace`: only the patterns that are in the program when it is compiled")
    return Ptr{Cvoid}(UInt(index))
end

replaced_pcre_jit_compile(re::Ptr{Cvoid}) = true
replaced_pcre_free_re(re::Ptr{Cvoid}) = nothing
replaced_pcre_get_local_match_context() = Ptr{Cvoid}(0)

# the match data: the number of pairs of offsets, the pairs of the match, and the pairs that the matcher works on (as many again)
replaced_pcre_create_match_data(re::Ptr{Cvoid}) = create_match_data(regex_program(re))
function create_match_data(program::RegexProgram)
    pairs = program.ngroups + 1
    data = Ptr{Csize_t}(malloc(8 * (1 + 4 * pairs)))
    data == C_NULL && error("PCRE error: could not allocate memory")
    unsafe_store!(data, Csize_t(pairs), 1)
    return Ptr{Cvoid}(data)
end

function replaced_pcre_free_match_data(match_data::Ptr{Cvoid})
    free(Ptr{UInt8}(match_data))
    return nothing
end

replaced_pcre_ovec_length(match_data::Ptr{Cvoid}) = 2 * Int(unsafe_load(Ptr{Csize_t}(match_data), 1))
replaced_pcre_ovec_ptr(match_data::Ptr{Cvoid}) = Ptr{Csize_t}(match_data) + 8

function replaced_pcre_capture_names(re::Ptr{Cvoid})
    names = Dict{Int,String}()
    program = regex_program(re)
    for k in 1:program.ngroups
        isempty(program.names[k]) || (names[k] = program.names[k])
    end
    return names
end

function replaced_pcre_substring_number_from_name(re::Ptr{Cvoid}, name)
    program = regex_program(re)
    text = String(name) # (a `Symbol`, for `m[:name]`)
    for k in 1:program.ngroups
        program.names[k] == text && return k
    end
    return -49 # (`PCRE2_ERROR_NOSUBSTRING`)
end

function replaced_pcre_substring_length_bynumber(match_data::Ptr{Cvoid}, number)
    pairs = Int(unsafe_load(Ptr{Csize_t}(match_data), 1))
    number < pairs || error("PCRE error: unknown substring")
    p = Ptr{Csize_t}(match_data) + 8
    first, last = unsafe_load(p, 2number + 1), unsafe_load(p, 2number + 2)
    return first == Base.PCRE.UNSET ? 0 : Int(last - first)
end

# the match of the program at `subject`, from the offset (in bytes, from 0): `true` if there is one, and the offsets in the match data
replaced_pcre_exec(re::Ptr{Cvoid}, subject, offset, options, match_data::Ptr{Cvoid}) = exec_program(regex_program(re), subject, offset, options, match_data)
function exec_program(program::RegexProgram, subject, offset, options, match_data::Ptr{Cvoid})
    s = subject isa String ? subject : String(subject)
    return regex_match!(program, s, Int(offset), UInt32(options), Ptr{Csize_t}(match_data))
end

function replaced_pcre_exec_r(re::Ptr{Cvoid}, subject, offset, options)
    data = replaced_pcre_create_match_data(re)
    matched = replaced_pcre_exec(re, subject, offset, options, data)
    replaced_pcre_free_match_data(data)
    return matched
end

function replaced_pcre_exec_r_data(re::Ptr{Cvoid}, subject, offset, options)
    data = replaced_pcre_create_match_data(re)
    return replaced_pcre_exec(re, subject, offset, options, data), data
end

## The matcher

# the code point that starts at the byte `i` (from 1) of `s`, which has `n` bytes
@inline function regex_decode(s::String, n::Int, i::Int)
    b = UInt32(@inbounds codeunit(s, i))
    b < 0x80 && return b
    c(k) = i + k <= n ? UInt32(@inbounds codeunit(s, i + k)) & 0x3f : UInt32(0)
    b < 0xe0 && return (b & 0x1f) << 6 | c(1)
    b < 0xf0 && return (b & 0x0f) << 12 | c(1) << 6 | c(2)
    return (b & 0x07) << 18 | c(1) << 12 | c(2) << 6 | c(3)
end

# whether the code point is one of the ranges of `\w`
@inline function regex_is_word(program::RegexProgram, cp::UInt32)
    word = program.word
    lo, hi = 1, length(word) ÷ 2
    while lo <= hi
        mid = (lo + hi) >>> 1
        first, last = @inbounds(word[2mid - 1]), @inbounds(word[2mid])
        cp < first ? (hi = mid - 1) : cp > last ? (lo = mid + 1) : return true
    end
    return false
end

# whether there is a word boundary at `pos` (from 0): a character of a word on one side of it, and not on the other
function regex_boundary(program::RegexProgram, s::String, n::Int, pos::Int)
    before = false
    if pos > 0
        j = pos
        while j > 1 && (@inbounds(codeunit(s, j)) & 0xc0) == 0x80
            j -= 1
        end
        before = regex_is_word(program, regex_decode(s, n, j))
    end
    after = pos < n && regex_is_word(program, regex_decode(s, n, pos + 1))
    return before != after
end

# whether a match can end at `pos` (from 0) of the subject `s`, by the anchor of the end
@inline function regex_end_ok(program::RegexProgram, s::String, n::Int, pos::Int)
    kind = program.anchor_end
    kind == 0x00 && return true
    kind >= 0x04 && return regex_boundary(program, s, n, pos) == (kind == 0x04)
    pos == n && return true
    kind == 0x01 && return false
    next = @inbounds codeunit(s, pos + 1)
    kind == 0x03 && return next == 0x0a
    return next == 0x0a && pos + 1 == n # (`$`: before a newline that ends the subject)
end

# run the automaton from `start` (from 0): the end of the longest match there, or -1. The offsets of the groups of it are written to `scratch`, which has a pair for each group
# (and what a match that is longer overwrites is not: the groups are copied when a match is found, and the actions at its end are run on the copy)
function regex_run!(program::RegexProgram, s::String, n::Int, start::Int, endanchored::Bool, notempty::Bool, scratch::Ptr{Csize_t}, best::Ptr{Csize_t})
    pairs = program.ngroups + 1
    unset = Base.PCRE.UNSET
    # (the offsets of the groups, which are the words from the third on of the pairs: the words `2` to `2pairs - 1` from 0, and no more than that: the block has no word after them)
    w = 2
    while w < 2pairs
        unsafe_store!(scratch, unset, w + 1)
        w += 1
    end
    state = Int(program.start)
    pos = start
    found = -1
    while true
        # a match can end here
        if @inbounds(program.final[state]) && regex_end_ok(program, s, n, pos) && (!endanchored || pos == n) && !(notempty && pos == start)
            found = pos
            j = 2
            while j < 2pairs
                unsafe_store!(best, unsafe_load(scratch, j + 1), j + 1)
                j += 1
            end
            regex_actions!(program, @inbounds(program.ends[state]), pos, best)
        end
        pos >= n && break
        byte = @inbounds codeunit(s, pos + 1)
        at = (state - 1) * 256 + Int(byte) + 1
        next = @inbounds program.trans[at]
        next == 0 && break
        regex_actions!(program, @inbounds(program.actions[at]), pos, scratch)
        state = Int(next)
        pos += 1
    end
    return found
end

# the actions of a list at `pos`, on the offsets in `where`: the start of the group `k` is `k`, its end `-k` (a group that ends without having started is empty, here)
function regex_actions!(program::RegexProgram, list::Int32, pos::Int, where::Ptr{Csize_t})
    list == 0 && return nothing
    unset = Base.PCRE.UNSET
    i = Int(@inbounds program.list_start[list])
    stop = Int(@inbounds program.list_start[list + 1])
    while i < stop
        a = Int(@inbounds program.list_data[i])
        if a > 0
            unsafe_store!(where, Csize_t(pos), 2a + 1)
            unsafe_store!(where, unset, 2a + 2)
        else
            k = -a
            unsafe_load(where, 2k + 1) == unset && unsafe_store!(where, Csize_t(pos), 2k + 1)
            unsafe_store!(where, Csize_t(pos), 2k + 2)
        end
        i += 1
    end
    return nothing
end

function regex_match!(program::RegexProgram, s::String, offset::Int, options::UInt32, data::Ptr{Csize_t})
    n = ncodeunits(s)
    pairs = program.ngroups + 1
    out = data + 8                  # (the pairs of the match)
    best = out                      # the offsets are written here as they are found, and kept
    scratch = out + 8 * 2pairs      # (the pairs that the matcher works on)
    anchored = options & Base.PCRE.ANCHORED != 0
    endanchored = options & Base.PCRE.ENDANCHORED != 0
    notempty = options & Base.PCRE.NOTEMPTY != 0
    notempty_atstart = options & Base.PCRE.NOTEMPTY_ATSTART != 0
    start = offset
    while start <= n
        # (a place where a match can start: not inside a character, and by what the pattern starts with)
        ok = start == n || (@inbounds(codeunit(s, start + 1)) & 0xc0) != 0x80
        kind = program.anchor_start
        if ok && kind != 0x00
            if kind >= 0x05
                ok = start == offset
            elseif kind >= 0x03
                ok = regex_boundary(program, s, n, start) == (kind == 0x03)
            else
                # (the start of a line is after a newline, but not after the one that ends the subject)
                ok = start == 0 || (kind == 0x02 && start < n && @inbounds(codeunit(s, start)) == 0x0a)
            end
        end
        if ok && !program.nullable
            ok = start < n && @inbounds(program.first[Int(codeunit(s, start + 1)) + 1])
        end
        if ok
            last = regex_run!(program, s, n, start, endanchored, notempty || (notempty_atstart && start == offset), scratch, best)
            if last >= 0
                unsafe_store!(out, Csize_t(start), 1)
                unsafe_store!(out, Csize_t(last), 2)
                return true
            end
        end
        anchored && break
        start += 1
    end
    return false
end

## What replaces them, for `libraries = :replace`

for (f, g) in ((:compile, :replaced_pcre_compile), (:jit_compile, :replaced_pcre_jit_compile), (:free_re, :replaced_pcre_free_re), (:get_local_match_context, :replaced_pcre_get_local_match_context),
               (:create_match_data, :replaced_pcre_create_match_data), (:free_match_data, :replaced_pcre_free_match_data), (:ovec_length, :replaced_pcre_ovec_length), (:ovec_ptr, :replaced_pcre_ovec_ptr),
               (:capture_names, :replaced_pcre_capture_names), (:substring_number_from_name, :replaced_pcre_substring_number_from_name),
               (:substring_length_bynumber, :replaced_pcre_substring_length_bynumber), (:exec, :replaced_pcre_exec), (:exec_r, :replaced_pcre_exec_r), (:exec_r_data, :replaced_pcre_exec_r_data))
    @eval replace_on_target!(:replace, getfield(Base.PCRE, $(QuoteNode(f))), $g)
end
