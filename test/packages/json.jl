# JSON.jl (version 1): a document parsed to the types of Julia (`Vector{Any}`, `JSON.Object`, numbers, strings), into a type that is given (a `Dict`, a vector of numbers, a struct), and
# values written as JSON. The text is made by `opaque`, so that the parsing is done by the program. What is done with the elements of a parsed array or of an object (`sum` of them, a loop over them) needs a sample of the documents (`record_types!`), as the types that the value can have are too many to call over (see `split_limit`). Not yet: `JSON.lazy`.
using JSON

struct JSONPoint
    x::Int
    y::Float64
end
struct JSONPerson
    name::String
    age::Int
    tags::Vector{String}
end

@testset "JSON.jl" begin
    @testset "parse" begin
        check_cases([
            "an object and a number"     => () -> (v = JSON.parse(opaque("{\"a\": 1, \"b\": [1, 2, 3]}")); println(v["a"], " ", length(v["b"])); 0),
            "a string"                   => () -> (v = JSON.parse(opaque("{\"s\": \"hello\"}")); println(v["s"], " ", length(v["s"])); 0),
            "nested objects"             => () -> (v = JSON.parse(opaque("{\"a\": {\"b\": {\"c\": 42}}}")); println(v["a"]["b"]["c"]); 0),
            "null and booleans"          => () -> (v = JSON.parse(opaque("[null, true, false]")); println(v[1] === nothing, " ", v[2], " ", v[3]); 0),
            "escapes"                    => () -> (v = JSON.parse(opaque("\"a\\nb\\u00e9\"")); println(v, " ", length(v)); 0),
            "into a Dict"                => () -> (v = JSON.parse(opaque("{\"a\": 1, \"b\": 2}"), Dict{String, Any}); println(v["a"] + v["b"]); 0),
            "into a vector of numbers"   => () -> (v = JSON.parse(opaque("[1, 2, 3.5]"), Vector{Float64}); println(sum(v)); 0),
            "into a struct"              => () -> (p = JSON.parse(opaque("{\"x\": 3, \"y\": 4.5}"), JSONPoint); println(p.x, " ", p.y); 0),
            "into a struct with a vector" => () -> (p = JSON.parse(opaque("{\"name\": \"Ann\", \"age\": 30, \"tags\": [\"a\", \"b\"]}"), JSONPerson); println(p.name, " ", p.age, " ", p.tags); 0),
            "a document that is not valid" => () -> (try; JSON.parse(opaque("{\"a\": ")); println("no error"); catch e; println("error"); end; 0),
        ])
    end
    @testset "write" begin
        check_cases([
            "a Dict"                     => () -> (println(JSON.json(Dict("a" => opaque(1)))); 0),
            "a vector"                   => () -> (println(JSON.json([opaque(1), 2, 3])); 0),
            "a struct"                   => () -> (println(JSON.json(JSONPoint(opaque(1), 2.5))); 0),
            "a struct with strings"      => () -> (println(JSON.json(JSONPerson(opaque("Bo"), 40, ["x", "y"]))); 0),
            "a string with escapes"      => () -> (println(JSON.json(opaque("a\"b\nc"))); 0),
            "floats"                     => () -> (println(JSON.json([opaque(1.5), 2.0, 1e-10, 1e20])); 0),
            "nothing and booleans"       => () -> (println(JSON.json([nothing, opaque(true), false])); 0),
            "pretty"                     => () -> (println(JSON.json(Dict("a" => [1, 2]); pretty = true)); 0),
            "print to an IOBuffer"       => () -> (io = IOBuffer(); JSON.print(io, [opaque(1), 2]); println(String(take!(io))); 0),
        ])
    end
    # (the value that `parse` gives is `Any`, and so are the elements of the arrays and the values of the objects in it: a call over one is made over more types than the limit
    # on how many a call is split in. A parse of samples of the documents says which types there are, for the function and for the places that hold them)
    record_types!(JSON.parse, "[1.5, 2.5, 3]")
    record_types!(JSON.parse, "{\"b\": [1, 2, 3]}")
    check_cases([
        "sum of a parsed array"          => () -> (v = JSON.parse(opaque("[1.5, 2.5, 3]")); println(sum(v)); 0),
        "a loop over a parsed array"     => () -> (v = JSON.parse(opaque("[1.5, 2.5, 3]")); s = 0.0; for x in v; s += x; end; println(s); 0),
        "sum of an array in an object"   => () -> (v = JSON.parse(opaque("{\"b\": [1, 2, 3]}")); println(sum(v["b"])); 0),
        "lazy"                           => () -> (x = JSON.lazy(opaque("{\"a\": 1, \"b\": [1, 2]}")); println(x.a[], " ", x.b[2][]); 0),
    ]; broken = ("lazy",))
end
