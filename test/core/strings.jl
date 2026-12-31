# Strings and characters: construction, interpolation, parsing and searching, `SubString`, and the properties of characters (case, category, width), compared with Julia, and the tables
# that those use (src/overrides/unicode.jl), compared with utf8proc's for every character.

using Unicode, Random

@testset "Characters" begin
    check_cases([
            "lowercase/uppercase"   => () -> (println(lowercase("HeLLo ÀÉÎ"), uppercase("HeLLo àéî"), uppercasefirst("élan")); 1),
            "isletter etc"          => () -> (cs = ('a', 'Z', '5', ' ', 'é', '∑', '\n'); println(count(isletter, cs), count(isuppercase, cs), count(islowercase, cs), count(isdigit, cs), count(isspace, cs)); 1),
            "textwidth"             => () -> (println(textwidth("abc"), textwidth("日本"), textwidth('é')); 1),
            "isspace of characters that are not ASCII" => () -> (cs = ('\u00a0', '\u2003', '\u3000', 'é', ' ', '\u2028', 'a', '\u0085', '\u200b'); println(count(isspace, cs), " ", [isspace(Char(opaque(UInt32(c)))) for c in cs]); 0),
            "strip and parse of spaces that are not ASCII" => () -> (t = strip(opaque("\u00a0 \u2003 42\u3000 ")); parse(Int, t) + length(t) * 100 + parse(Int, opaque(" 7\u00a0"))),
            "unicode" => @opaque(() -> (println("héllo ∑ 日本"); println('λ'); 1)),
        ])
end

# a String that C reads as a text ends with a NUL, as Julia's does: the ones of a few kilobytes (which are not made of the small cells, that are zero) have it too
@testset "NUL of a String" begin
    check_cases([
            "strlen of large strings" => () -> (total = 0; for k in 1:20; s = Base._string_n(3000 + k); GC.@preserve s (for i in 1:sizeof(s); unsafe_store!(pointer(s), 0x78, i); end; total += Int(@ccall strlen(pointer(s)::Ptr{UInt8})::Csize_t)); end; println(total); 0),
        ])
end

# the two letters of the category of a character, from the table of categories (the same as utf8proc's for every character)
pl_category_abbrevs() = (n = 0; for cp in 0x00:0x2ff; n = 31 * n + codeunit(Base.Unicode.category_abbrev(Char(cp)), 1) + 7 * codeunit(Base.Unicode.category_abbrev(Char(cp)), 2); end; n)
@testset "Categories of characters" begin
    @test static_status(pl_category_abbrevs)[1] == :ok
end

# the tables of the properties of characters (src/overrides/strings.jl) agree with utf8proc for every code point
@testset "Unicode tables" begin
    U = StaticRuntime
    function mismatches()
        bad = 0
        for cp in UInt32(0):UInt32(0x10ffff)
            bad += U.lookup(U.CATEGORY, cp) != UInt8(@ccall utf8proc_category(cp::UInt32)::Cint)
            bad += U.lookup(U.CHARWIDTH, cp) != UInt8(@ccall utf8proc_charwidth(cp::UInt32)::Cint)
            bad += U.lookup(U.ISLOWER, cp) != !iszero(@ccall utf8proc_islower(cp::UInt32)::Cint)
            bad += U.lookup(U.ISUPPER, cp) != !iszero(@ccall utf8proc_isupper(cp::UInt32)::Cint)
            bad += U.lookup(U.ISPRINT, cp) != Base.Unicode.isprint(Char(cp))
            bad += (isvalid(Char, cp) && U.lookup(U.ISSPACE, cp)) != (isvalid(Char, cp) && Base.isspace(Char(cp)))
            bad += UInt32(Int32(cp) + U.lookup(U.TOLOWER, cp)) != @ccall(utf8proc_tolower(cp::UInt32)::UInt32)
            bad += UInt32(Int32(cp) + U.lookup(U.TOUPPER, cp)) != @ccall(utf8proc_toupper(cp::UInt32)::UInt32)
            bad += UInt32(Int32(cp) + U.lookup(U.TOTITLE, cp)) != @ccall(utf8proc_totitle(cp::UInt32)::UInt32)
        end
        return bad
    end
    @test mismatches() == 0
    # the characters of identifiers (`Meta.isidentifier`), as the parser has them
    ids = count(cp -> (isvalid(Char, cp) && U.lookup(U.ID_START, cp)) != (isvalid(Char, cp) && ccall(:jl_id_start_char, Cint, (UInt32,), cp) != 0) ||
                (isvalid(Char, cp) && U.lookup(U.ID_CHAR, cp)) != (isvalid(Char, cp) && ccall(:jl_id_char, Cint, (UInt32,), cp) != 0), UInt32(0):UInt32(0x10ffff))
    @test ids == 0
    # the characters that are not valid are not printable, as in Base (a `Char` is any 32 bits)
    @testset "isprint of any `Char`" begin
        rng = Random.Xoshiro(1)
        bad = 0
        for _ in 1:100_000
            c = reinterpret(Char, rand(rng, UInt32))
            ours = !Base.ismalformed(c) && U.lookup(U.ISPRINT, UInt32(c))
            bad += ours != Base.Unicode.isprint(c)
            bad += (c == ' ' || '\t' <= c <= '\r' || c == '\u85' || '\ua0' <= c && !Base.ismalformed(c) && U.lookup(U.ISSPACE, UInt32(c))) != isspace(c)
        end
        @test bad == 0
    end
end

@testset "Basic strings" begin
    check_cases([
            "String length"         => () -> length("hello" * " world"),
            "string(Int)" => @opaque(() -> length(string(12345))),
            "parse Int"             => () -> parse(Int, "42"),
            "parse Float64"         => () -> round(Int, parse(Float64, "3.14159") * 1000),
            "findfirst String"      => () -> first(findfirst("lo", "hello")), # a pointer into the middle of a string
            "SubString"             => () -> (s = SubString("hello world", 7, 11); length(s) + (s == "world")),
            "split loop"            => () -> (n = 0; for w in split("a b a c b a"); n += length(w); end; n), # a vector of structs with references, grown
            "string(1, x::Any)"       => () -> (println(string(1, any_value(5), 2.5, any_value("q"), :s, 'c')); 0),
            "interpolating an Any"    => () -> (x = any_value(7); println("x=$(1 + 1) y=$(x) z=$(any_value("w"))"); 0),
            "string of a few ints"    => () -> (println(string(1, 2, 3)); 0),
        ])
end

# `string` of strings, characters and integers makes the string of its size at once, and writes each to it (the others are printed to a buffer)
@testset "string of pieces of a known size" begin
    check_cases([
            "negative and zero"       => () -> (println(string("a", -45, 0, "b", 7)); 0),
            "the least and greatest"  => () -> (println(string(typemin(Int64), "|", typemax(Int64), "|", typemin(Int8), "|", typemax(UInt64), "|", typemin(Int128))); 0),
            "unsigned and small ints" => () -> (println(string(0x05, UInt16(65535), Int8(-128), UInt8(255), 'x')); 0),
            "characters of each size" => () -> (println(string('a', 'é', '€', '😀', "ü")); 0),
            "empty strings"           => () -> (println(string("", 12, "", "", 'c', "")); 0),
            "a pair of ints"          => () -> (n = 0; for i in (-1000, -99, -10, -9, 0, 9, 10, 99, 100, 12345, 999999); n += 31n + length(string(i, i)); end; n),
            "with a Bool and a float" => () -> (println(string("a", 1, true, 2.5, 'c', "z")); 0),
            "ints parsed back"        => () -> (s = 0; for i in -50:50:5000; s += parse(Int, string(i, "")); end; s),
        ])
end


# the keys of a dictionary that are Strings are compared by their text (`===` of two Strings is `jl_egal__unboxed`),
# also when they are not the same object
@testset "Strings as dict keys" begin
    keys_by_text() = (d = Dict("one" => 1, "two" => 2); n = 0;
                      for i in 1:2; n = 10 * n + d[i == 1 ? string("o", "ne") : "t" * "wo"]; end;
                      n + 100 * haskey(d, "thr" * "ee") + 1000 * (("a" * "b") == "ab") + 10000 * (Set(["x"]) == Set(["x" * ""])))
    @test static_result(keys_by_text) == keys_by_text()
end

# The tables of the properties of characters (src/overrides/strings.jl) are the functions that they were made of at every code point: a table of runs is kept as the low 16 bits of
# the first code point of each run and where each plane starts, so the ends of the runs, the planes and what is not a code point are where it can go wrong
@testset "Tables of runs of code points are the functions that they stand for" begin
    S = StaticRuntime
    refs = [
        :ISPRINT => cp -> Base.Unicode.UTF8PROC_CATEGORY_LU <= Base.Unicode.category_code(cp) <= Base.Unicode.UTF8PROC_CATEGORY_ZS,
        :ISLOWER => cp -> !iszero(ccall(:utf8proc_islower, Cint, (UInt32,), cp)),
        :ISUPPER => cp -> !iszero(ccall(:utf8proc_isupper, Cint, (UInt32,), cp)),
        :ISSPACE => cp -> isvalid(Char, cp) && Base.isspace(Char(cp)),
        :ID_START => cp -> isvalid(Char, cp) && ccall(:jl_id_start_char, Cint, (UInt32,), cp) != 0,
        :ID_CHAR => cp -> isvalid(Char, cp) && ccall(:jl_id_char, Cint, (UInt32,), cp) != 0,
    ]
    for (name, f) in refs
        table = getfield(S, name)
        @test count(cp -> S.lookup(table, cp) != f(cp), UInt32(0):UInt32(0x10ffff)) == 0
        # (what is not a code point is in the last run, as it was when the first code points were kept whole)
        @test all(x -> S.lookup(table, UInt32(x)) == S.lookup(table, UInt32(0x10ffff)), (0x110000, 0x1fffff, 0xffff0000, 0xffffffff))
        @test length(table.planes) == 18 && issorted(table.planes) && Int(table.planes[end]) == length(table.low)
    end
end

# Grapheme breaks ("Grapheme breaks" in src/overrides/unicode.jl): the automaton that is tabulated from utf8proc answers as utf8proc does, for sequences of characters of the kinds that the rules need (combining marks,
# emoji and their joiners, regional indicators, Hangul, Indic scripts), with the state carried from each pair to the next; and a program that uses them does what Julia does
@testset "Grapheme breaks" begin
    S = StaticRuntime
    rng = Random.Xoshiro(7)
    interesting = Char[Char(cp) for cp in UInt32(0):UInt32(0x10ffff) if isvalid(Char, cp) &&
                       (cp < 0x300 || cp in 0x300:0x36f || cp in 0x900:0xdff || cp in 0x1100:0x11ff || cp in 0x1f1e6:0x1f1ff || cp in 0x1f300:0x1f3ff || cp in (0x200d, 0x200c) || cp in 0xac00:0xac40 || cp in 0xe0000:0xe00ff)]
    everything = Char[Char(cp) for cp in UInt32(0):UInt32(0x10ffff) if isvalid(Char, cp)]
    mismatches = 0
    for trial in 1:3000
        seq = rand(rng, trial % 3 == 0 ? everything : interesting, rand(rng, 2:10))
        s1, s2 = Ref{Int32}(0), Ref{Int32}(0)
        c0 = Char(0)
        for c in seq
            mismatches += Base.Unicode.isgraphemebreak!(s1, c0, c) != S.automaton_break!(S.GRAPHEMES, s2, c0, c)
            c0 = c
        end
        for k in 1:length(seq)-1
            mismatches += Base.Unicode.isgraphemebreak(seq[k], seq[k + 1]) != S.automaton_break(S.GRAPHEMES, seq[k], seq[k + 1])
        end
    end
    @test mismatches == 0

    check_cases([
            "graphemes"  => () -> (s = "éa🇸🇪🇳🇴👨‍👩‍👧xक्षy"; println(length(graphemes(s)), " ", [length(g) for g in graphemes(opaque(s))]); 1),
            "titlecase of a string" => () -> (println(titlecase(opaque("hello wörld foo-bar")), " ", titlecase("ǆ is a digraph")); 1),
            "textwidth of a string" => () -> (println(textwidth(opaque("é 日本 🇸🇪"))); 1),
        ])
end

# Normalization (`Unicode.normalize`, `isequal_normalized`; "Normalization" in src/overrides/unicode.jl, ext/StaticRuntimeUnicodeExt.jl): the tables are made from utf8proc's functions, and what is done with them is utf8proc's algorithm in Julia.
# What it gives has to be what utf8proc gives, for every character alone and for strings of the characters that the algorithm has to take care of (marks of different classes, Hangul, the composites that
# have decompositions of more than two characters, newlines), and for the errors; `bench/unicode_layers.jl` has the check of what each character is made into, for all of the 128 sets of options.

@testset "Unicode normalization in Julia is utf8proc's" begin
    SR = StaticRuntime
    U = Base.Unicode
    S, C, D, K = U.UTF8PROC_STABLE, U.UTF8PROC_COMPOSE, U.UTF8PROC_DECOMPOSE, U.UTF8PROC_COMPAT
    forms = ["NFC" => S | C, "NFD" => S | D, "NFKC" => S | C | K, "NFKD" => S | D | K]
    more = ["casefold" => S | C | U.UTF8PROC_CASEFOLD, "casefold and stripmark" => S | D | K | U.UTF8PROC_STRIPMARK | U.UTF8PROC_CASEFOLD, "lump" => S | C | K | U.UTF8PROC_LUMP,
            "ignore" => S | C | U.UTF8PROC_IGNORE, "rejectna" => S | C | U.UTF8PROC_REJECTNA, "newlines" => S | C | U.UTF8PROC_NLF2LS | U.UTF8PROC_NLF2PS, "stripcc" => S | C | U.UTF8PROC_STRIPCC,
            "compose only" => C, "no form" => 0]
    # (what each character alone is made into: all of the code points, with the forms; the others with the characters that matter)
    function differences(options, strings)
        n = 0
        for s in strings
            a = try; U.utf8proc_map(s, options); catch e; sprint(showerror, e); end
            b = try; SR.normalize_utf8(SR.NORMALIZER, s, options, identity); catch e; sprint(showerror, e); end
            n += a != b
        end
        return n
    end
    singles = String[string(Char(cp)) for cp in 0:0x10ffff if isvalid(Char, UInt32(cp))]
    @testset "$name, every character" for (name, options) in forms
        d = differences(options, singles)
        @test d == 0
    end
    rng = MersenneTwister(11)
    interesting = Char[Char(cp) for cp in 0:0x10ffff if isvalid(Char, UInt32(cp)) && (cp < 0x250 || 0x300 <= cp <= 0x36f || 0x1100 <= cp <= 0x11ff || 0xac00 <= cp <= 0xac40 || 0x1e00 <= cp <= 0x1eff ||
        0x2000 <= cp <= 0x2100 || 0xfb00 <= cp <= 0xfb4f || 0x0900 <= cp <= 0x0980 || cp in (0x2126, 0x212a, 0x212b, 0x0344, 0x0f73, 0x0f75, 0x0f81, 0x1f80, 0x1f82, 0x3099, 0x309a, 0xfdd0, 0x10ffff, 0x0378, 0xe0001))]
    strings = String[String(rand(rng, interesting, rand(rng, 1:10))) for _ in 1:3000]
    @testset "$name, strings" for (name, options) in vcat(forms, more)
        d = differences(options, strings)
        @test d == 0
    end
    @testset "$name, every character" for (name, options) in more
        d = differences(options, singles)
        @test d == 0
    end
    @testset "Invalid UTF-8 and the user's function" begin
        for bytes in ([0xc0, 0x80], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80], [0x61, 0xe2, 0x82], [0x80], UInt8[])
            @test differences(S | C, [String(copy(bytes))]) == 0
        end
        f = cp -> cp == 0x41 ? 0x42 : cp
        a, b = U.utf8proc_map("xAyé", S | C, f), SR.normalize_utf8(SR.NORMALIZER, "xAyé", S | C, f)
        @test a == b
    end
    # (the pieces that `isequal_normalized` asks of the library, and the composition of the pairs: all of them)
    @testset "The pieces" begin
        n_class = count(cp -> Unicode.combining_class(UInt32(cp)) != UInt16(SR.lookup(SR.NORMALIZER.combining, UInt32(cp))), 0x301:0x10ffff)
        @test n_class == 0
        n_dec = 0
        for cp in 0:0x10ffff, options in (D, D | U.UTF8PROC_CASEFOLD | U.UTF8PROC_STRIPMARK)
            isvalid(Char, UInt32(cp)) || continue
            expected = SR.utf8proc_sequence(UInt32(cp), options)
            made = UInt32[]
            SR.decompose_codepoint!(SR.NORMALIZER, made, UInt32(cp), options)
            n_dec += expected != made
        end
        @test n_dec == 0
    end
end

@testset "Unicode normalization in programs" begin
    s(x) = Base.inferencebarrier(x)::String
    check_cases([
        "NFC"                    => () -> (println(Unicode.normalize(s("éä 각"), :NFC)); 0),
        "NFD"                    => () -> (println(codeunits(Unicode.normalize(s("é각"), :NFD))); 0),
        "NFKC"                   => () -> (println(Unicode.normalize(s("ﬁ ① ½"), :NFKC)); 0),
        "NFKD"                   => () -> (println(length(Unicode.normalize(s("ﷺ"), :NFKD))); 0),
        "marks out of order"     => () -> (println(codeunits(Unicode.normalize(s("ạ̇́"), :NFC))); 0),
        "casefold and stripmark" => () -> (println(Unicode.normalize(s("Crème BRÛLÉE"), casefold = true, stripmark = true)); 0),
        "lump"                   => () -> (println(Unicode.normalize(s("“quoted” – dash"), lump = true)); 0),
        "newlines and control"   => () -> (println(codeunits(Unicode.normalize(s("a\r\nb\u0085c\td"), newline2lf = true, stripcc = true))); 0),
        "stripignore"            => () -> (println(codeunits(Unicode.normalize(s("a­b"), stripignore = true))); 0),
        "options that are not known when compiling" => () -> (f = s("x") == "x"; println(Unicode.normalize(s("É"), casefold = f, stripmark = !f)); 0),
        "a function of the characters" => () -> (println(Unicode.normalize(s("aµb"), chartransform = Unicode.julia_chartransform)); 0),
        "a SubString"            => () -> (println(Unicode.normalize(SubString(s("xéy"), 2, 3), :NFC)); 0),
        "isequal_normalized"     => () -> (println(Unicode.isequal_normalized(s("noël"), s("noël")), Unicode.isequal_normalized(s("noël"), s("NOEL"), casefold = true, stripmark = true), Unicode.isequal_normalized(s("a"), s("b"))); 0),
        "an unassigned character" => () -> (try; Unicode.normalize(s("a͸"), rejectna = true); 0; catch e; println(e isa ErrorException ? e.msg : "other"); 1; end),
        "invalid UTF-8"          => () -> (try; Unicode.normalize(String(UInt8[0x61, 0xc0, 0x80])); 0; catch e; println(e isa ErrorException ? e.msg : "other"); 1; end),
        "combining_class"        => () -> (println(Unicode.combining_class('́'), Unicode.combining_class('a')); 0),
    ])
end
