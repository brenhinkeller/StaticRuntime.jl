using Automa # (the patterns are made into automata by it: the extension of StaticRuntime for it)
using Random

# Regexes that the code of a program does not have as constants, but the objects that it refers to do
struct RxHolder; re::Regex; end
const RX_BY_NAME = Dict{String, Regex}("o" => r"o+", "x" => r"x")
const RX_HOLDER = RxHolder(r"\d+")

# `libraries = :replace`: Regex without PCRE2. The matcher is in Julia and the patterns are automata that are made when the program is compiled (`src/overrides/regex_replace.jl`, `ext/StaticRuntimeAutomaExt.jl`).
# What a pattern matches is what PCRE2 says, and the match is the longest where there are others that begin at the same place (PCRE2 takes the first by its rules): so the programs are compared with Julia's
# for patterns that do not differ in that, and the matcher with PCRE2 for all.

@testset "Regex with libraries = :replace" begin
    s(x) = Base.inferencebarrier(x)::String
    SR = StaticRuntime

    @testset "Programs" begin
        check_cases([common_regex_cases(s)...,
            "offsets"        => () -> (m = match(r"(\w+)@(\w+)\.com", s("mail bob@example.com now")); m === nothing ? 0 : m.offset * 100 + m.offsets[1] * 10 + m.offsets[2]),
            "replace, groups" => () -> length(replace(s("a1b22"), r"([a-z])(\d+)" => s"\2\1")),
            "empty matches"  => () -> count(_ -> true, eachmatch(r"x*", s("axxb"))),
            "endswith"       => () -> Int(endswith(s("abc"), r"bc")),
            "unicode class"  => () -> (m = match(r"\w+", s("héllo wörld")); m === nothing ? 0 : length(m.match)),
            "dot and newline" => () -> Int(occursin(r"a.b", s("a\nb"))) + 2 * Int(occursin(r"a.b"s, s("a\nb"))),
            "multiline"      => () -> (m = match(r"^b+$"m, s("aa\nbbb\ncc")); m === nothing ? 0 : length(m.match)),
            "dollar before the last newline" => () -> Int(occursin(r"a$", s("a\n"))) + 2 * Int(occursin(r"a\z", s("a\n"))),
            "counted"        => () -> (m = match(r"a{2,3}", s("a aaaa")); m === nothing ? 0 : length(m.match)),
            "classes"        => () -> (m = match(r"[^a-c\s]+", s("abc def")); m === nothing ? 0 : length(m.match)),
            "free-spacing"   => () -> (m = match(r"""(\d+) # digits
                                                    -  (\d+)"""x, s("12-34")); m === nothing ? 0 : length(m[1]) * 10 + length(m[2])),
            "quoted"         => () -> Int(occursin(r"\Qa.b\E", s("a.b"))) + 2 * Int(occursin(r"\Qa.b\E", s("axb"))),
            "inline flags"   => () -> Int(occursin(r"(?i)abc", s("ABC"))) + 2 * Int(occursin(r"a(?i:b)c", s("aBc"))) + 4 * Int(occursin(r"a(?i:b)c", s("aBC"))),
            "word boundaries" => () -> (m = match(r"\bfoo\b", s("a foo b")); Int(m !== nothing) + 2 * Int(occursin(r"\bfoo\b", s("afoob"))) + 4 * Int(occursin(r"\Boo", s("afoob"))) + 8 * Int(occursin(r"\w+\b", s("héllo")))),
            "word boundaries, replace" => () -> length(replace(s("cat concat cat"), r"\bcat\b" => "dog!")),
            "regexes in a Dict"   => () -> Int(occursin(RX_BY_NAME[s("o")], s("foo"))) + 2 * Int(occursin(RX_BY_NAME[s("x")], s("foo"))),
            "a regex in a struct that is a constant" => () -> Int(occursin(RX_HOLDER.re, s("a1"))),
            "a regex in a struct" => () -> (v = Any[r"o+", r"x"]; Int(occursin(v[1]::Regex, s("foo"))) + 2 * Int(occursin(v[2]::Regex, s("foo")))),
        ]; libraries = :replace)
    end

    @testset "The program is not linked with PCRE2" begin
        f = () -> (m = match(r"(\d+)", s("a12")); m === nothing ? 0 : parse(Int, m[1]))
        mod = StaticRuntime.static_llvm_module(f, (); libraries = :replace)
        has_pcre = mentions(mod, "pcre2_")
        @test !has_pcre
        exe = compile_main(f; libraries = :replace)
        @test !isdir(joinpath(dirname(exe), "lib")) || !any(contains("pcre"), readdir(joinpath(dirname(exe), "lib")))
        @test strip(read(`$exe`, String)) == "12"
    end

    @testset "What is not supported is said" begin
        for (pattern, what) in (("a\\bb", "anchor"), ("(?=a)b", "lookahead"), ("a*?b", "lazy"), ("(a)\\1", "backreference"), ("a++", "possessive"), ("(?>a)", "atomic"), ("a|^b", "anchor"))
            err = try; SR.build_regex_program(String(pattern), UInt32(Base.DEFAULT_COMPILER_OPTS)); nothing; catch e; e; end
            @test err isa ArgumentError && occursin("libraries = :replace", err.msg) && occursin(what, err.msg)
        end
        # (a pattern that the compilation is given is in the program, for a Regex that it makes when it runs: and in no other compilation)
        g = () -> (m = match(Regex(s("q+r")), s("aqqr")); m === nothing ? 0 : m.offset)
        @test static_status(g; libraries = :replace, regexes = ["q+r"]) == (:ok, "")
        @test static_status(g; libraries = :replace, regexes = [r"q+r"]) == (:ok, "")
        @test static_status(g; libraries = :replace, regexes = [("q+r", Base.DEFAULT_COMPILER_OPTS)]) == (:ok, "")
        status, detail = static_status(g; libraries = :replace) # (the pattern of the compilation before is not in this one)
        @test status == :runtime_error && occursin("only the patterns that are in the program when it is compiled", string(detail))
        # (what is not a pattern, and a pattern that is not accepted, are said when the compilation is made: `static_status` gives the error that the compilation has as its status)
        status, detail = static_status(g; libraries = :replace, regexes = [1])
        @test status == :compile_error && occursin("`regexes` are patterns", string(detail))
        status, detail = static_status(g; libraries = :replace, regexes = ["a\\bb"])
        @test status == :compile_error && occursin("anchor", string(detail))
        # (a Regex that is made when the program runs says so, and does not crash)
        f = () -> (m = match(Regex(s("x+y")), s("axxy")); m === nothing ? 0 : m.offset)
        status, detail = static_status(f; libraries = :replace)
        @test status == :runtime_error && occursin("only the patterns that are in the program when it is compiled", string(detail))
    end

    # The match data is exactly the size that it is made of, and nothing is written after it (a word over the end is not seen where `malloc` makes the block larger, as it does on Linux and macOS, and is a corrupted heap on Windows)
    @testset "The matcher stays in its match data" begin
        for (pattern, subject) in (("b+", "aabbb"), ("(\\d+)-(\\d+)", "tel 555-1234 x"), ("(a)(b)?(c)?", "ab"), ("x*", "axxb"), ("(?<k>[a-z]+)=(?<v>\\d+)", "key=42"), ("((a)|(b))+", "abab"), ("z", "a"))
            re = Regex(pattern)
            Base.compile(re)
            program = SR.build_regex_program(String(re.pattern), UInt32(re.compile_options))
            pairs = program.ngroups + 1
            canary = typemax(UInt) - 12345
            block = fill(UInt(canary), 1 + 4 * pairs + 3) # (the words of the match data, and three that are not)
            block[1] = pairs
            GC.@preserve block begin
                for offset in 0:ncodeunits(subject), options in (0, Base.PCRE.ANCHORED | Base.PCRE.NOTEMPTY_ATSTART)
                    SR.regex_match!(program, subject, offset, UInt32(options), Ptr{Csize_t}(pointer(block)))
                end
            end
            @test all(==(UInt(canary)), block[end-2:end])
        end
    end

    # The matcher and PCRE2, for patterns that are the same by the rule of the first match and by the rule of the longest, and for any pattern by the place where the match starts and that it is at least as long
    @testset "The matcher is PCRE2's" begin
        function exec(program, subject, offset, options)
            md = SR.create_match_data(program)
            ok = SR.exec_program(program, subject, offset, UInt32(options), md)
            p = SR.replaced_pcre_ovec_ptr(md)
            n = SR.replaced_pcre_ovec_length(md) ÷ 2
            spans = ok ? [unsafe_load(p, 2i + 1) == Base.PCRE.UNSET ? nothing : (Int(unsafe_load(p, 2i + 1)), Int(unsafe_load(p, 2i + 2))) for i in 0:n-1] : nothing
            SR.replaced_pcre_free_match_data(md)
            return spans
        end
        function pcre(re::Regex, subject, offset, options)
            md = Base.PCRE.create_match_data(re.regex)
            ok = Base.PCRE.exec(re.regex, subject, offset, UInt32(options), md)
            p = Base.PCRE.ovec_ptr(md)
            n = Base.PCRE.ovec_length(md) ÷ 2
            spans = ok ? [unsafe_load(p, 2i + 1) == Base.PCRE.UNSET ? nothing : (Int(unsafe_load(p, 2i + 1)), Int(unsafe_load(p, 2i + 2))) for i in 0:n-1] : nothing
            Base.PCRE.free_match_data(md)
            return spans
        end
        subjects = ["foo", "a foo b", "afoob", "foo_bar", "", "a", "ab", "aabbb", "bbb", "abab", "tel 555-1234 x", "key=42", "x=1 yy=22", "HeLLo wörld", "caféé!", "a\nb\n", "a1b22c333", "  a , b,c ,d ", "é", "😀a😀"]
        patterns = [("b+", ""), ("(\\d+)-(\\d+)", ""), ("(?<k>[a-z]+)=(?<v>\\d+)", ""), ("^a+b", ""), ("a+\$", ""), ("a+\$", "m"), ("hello", "i"), ("é+", ""), ("\\w+", ""), ("a{2,3}", ""),
                    ("\\s*,\\s*", ""), ("[^a-c\\s]+", ""), ("(a)(b)?", ""), ("x*", ""), (".", ""), (".", "s"), ("^\$", "m"), ("\\p{L}+", ""), ("\\d\\d?", ""), ("(\\w)(\\w)", ""), ("😀+", ""), ("[😀a]+", ""), ("\\bfoo\\b", ""), ("\\b\\w+\\b", ""), ("\\w+\\b", ""), ("\\Bo", ""), ("\\bé", ""), ("\\b", ""), ("a\\b", ""), ("\\Gab", "")]
        for (pattern, flags) in patterns
            re = Regex(pattern, flags)
            Base.compile(re)
            program = SR.build_regex_program(String(re.pattern), UInt32(re.compile_options))
            bad = 0
            for subject in subjects, offset in 0:ncodeunits(subject), options in (0, Base.PCRE.ANCHORED, Base.PCRE.NOTEMPTY_ATSTART, Base.PCRE.ANCHORED | Base.PCRE.NOTEMPTY_ATSTART)
                offset < ncodeunits(subject) && !isvalid(subject, offset + 1) && continue
                exec(program, subject, offset, options) == pcre(re, subject, offset, options) || (bad += 1)
            end
            @test bad == 0
        end

        # random patterns: where the match starts, and that it is not shorter (patterns that an automaton can not tell the groups of are not made)
        rng = Random.Xoshiro(0x5eed)
        atoms = ["a", "b", "[ab]", "\\d", ".", "é", "(a)", "(?:ab)", "([ab]+)", "[^a]"]
        quants = ["", "", "*", "+", "?", "{2}", "{1,2}"]
        function random_pattern()
            parts = [rand(rng, atoms) * rand(rng, quants) for _ in 1:rand(rng, 1:4)]
            p = join(parts)
            rand(rng) < 0.2 && (p = p * "|" * rand(rng, atoms) * rand(rng, quants))
            return p
        end
        alphabet = ['a', 'b', '1', ' ', 'é', '\n']
        made = skipped = bad = 0
        for _ in 1:150
            pattern = random_pattern()
            re = Regex(pattern)
            Base.compile(re)
            program = try; SR.build_regex_program(String(re.pattern), UInt32(re.compile_options)); catch e; e isa ArgumentError || rethrow(); nothing; end
            program === nothing && (skipped += 1; continue)
            made += 1
            for _ in 1:8
                subject = String(rand(rng, alphabet, rand(rng, 0:7)))
                got, want = exec(program, subject, 0, 0), pcre(re, subject, 0, 0)
                if (got === nothing) != (want === nothing) || (got !== nothing && (got[1][1] != want[1][1] || got[1][2] < want[1][2]))
                    bad += 1
                    bad <= 3 && @info "A random pattern differs" pattern subject got want
                end
            end
        end
        @test bad == 0
        @test made > 50
    end
end
