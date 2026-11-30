# An experiment, for a Windows host (it does nothing elsewhere, and nothing here fails): the same programs made twice, by the two ways that a Windows host can link a program for Windows, and what each does compared
# with what Julia does. `native` is the host's own target (the IR goes to `clang`, which links it: what `compile_executable` does by default there), and `lld` is `cross_target("x86_64-w64-mingw32")` (the objects are made
# here and linked by `lld` with the libraries of MinGW-w64: what the matrix makes, and passes). The code that is made is the same for both, so a program that fails in one way and not in the other fails because of the link or
# the C library, and one that fails in both because of the code, or of what the host puts in it.
#
# What it prints is a line for each program: `name`, then `native` (and `lld`, and `no gc`: the host's own route with the collector left out, `gc = false`, if what they say is not the same), each `ok` or the status and the first of what it said.

using Pkg # (with `Mingw_jll`, which StaticRuntime loads: the extension of StaticCompiler that finds the libraries of MinGW-w64 for `lld`)

struct RoutesPoint
    x::Int
    s::String
end
routes_mk(s) = s * string(opaque(1)) # a string that the compiler does not know

const ROUTES_CASES = [
    "nothing"            => () -> opaque(1),
    "a string made"      => () -> ncodeunits(routes_mk("a")),
    "a vector of Any"    => () -> (v = Any[opaque(1), 2.5, 'c']; length(v) + (v[1] isa Int)),
    "a vector of Any and a string" => () -> (v = Any[opaque(1), 2.5, routes_mk("s"), :sym]; c = 0; for i in 1:length(v); c = 7 * c + (v[i] isa Int ? 1 : v[i] isa Float64 ? 2 : v[i] isa String ? 3 : 4); end; c),
    "a tuple in a box"   => () -> (a = Any[(opaque(1), routes_mk("a"))]; length(a[1])),
    "a struct in a box"  => () -> (a = Any[RoutesPoint(opaque(1), routes_mk("p"))]; a[1].x),
    "egal of tuples"     => () -> (a = Any[(routes_mk("a"), 1)]; b = Any[(routes_mk("a"), 1)]; (a[1] === b[1]) + 2 * (a[1] === Any[(routes_mk("b"), 1)][1])),
    "a Dict of Int"      => () -> (d = Dict{Int,Int}(); d[opaque(1)] = 2; d[3] = 4; sum(values(d))),
    "a Dict of strings"  => () -> (d = Dict{String,Int}(); d[routes_mk("a")] = 2; d[routes_mk("b")] = 3; d[routes_mk("a")] + length(d)),
    "a Dict of structs"  => () -> (d = Dict{RoutesPoint,Int}(); d[RoutesPoint(opaque(1), "a")] = 5; get(d, RoutesPoint(1, "a"), 0)),
    "objectid"           => () -> (a = Any[RoutesPoint(1, "a")]; Int(objectid(a[1]) == objectid(a[1]))),
    "a BigInt"           => () -> (x = big(opaque(2))^100; Int(x % 1000)),
    "a BigInt constant"  => () -> Int(big(2)^100 % 1000),
    "println of a Vector" => () -> (println([opaque(1), 2]); 1),
    # what allocates what: by the type of the element and the size (all of these are Julia's own code, with nothing of a string or a Dict)
    "Vector{Int} of n"      => () -> length(Vector{Int}(undef, opaque(5))),
    "Vector{UInt8} of n"    => () -> length(Vector{UInt8}(undef, opaque(5))),
    "Vector{Float64} of n"  => () -> length(Vector{Float64}(undef, opaque(5))),
    "Vector{UInt8} of 100"  => () -> length(Vector{UInt8}(undef, opaque(100))),
    "Memory{UInt8} of n"    => () -> length(Memory{UInt8}(undef, opaque(5))),
    "Memory{Int} of n"      => () -> length(Memory{Int}(undef, opaque(5))),
    "zeros(UInt8, n)"       => () -> Int(sum(zeros(UInt8, opaque(5)))),
    "push! to Vector{Int}"  => () -> (v = Int[]; for i in 1:opaque(10); push!(v, i); end; length(v)),
    "push! to Vector{UInt8}" => () -> (v = UInt8[]; for i in 1:opaque(10); push!(v, UInt8(i)); end; length(v)),
    "a String from bytes"   => () -> ncodeunits(String(UInt8[0x61 + UInt8(opaque(0)), 0x62])),
    "string of an Int"      => () -> ncodeunits(string(opaque(12345))),
    "a String of chars"     => () -> ncodeunits(String([Char(0x61 + opaque(0)), 'b'])),
    "a Dict{Int,Int} made"  => () -> length(Dict{Int,Int}()),
    "a Dict{Int,Int} of one" => () -> (d = Dict{Int,Int}(); d[opaque(1)] = 2; length(d)),
    "a Set{Int}"            => () -> (s = Set{Int}(); push!(s, opaque(1)); length(s)),
    "a Vector{String} of constants" => () -> length(String[routes_const_string(opaque(1)), "b"]),
]
routes_const_string(i) = i == 1 ? "a" : "z"

if Sys.iswindows()
    SR = StaticRuntime
    lld_target = SR.cross_target("x86_64-w64-mingw32")
    # (the process is `Process(`path`, ProcessExited(code))`: the path is left out, and what the program said on the standard error is what is left)
    short(x) = (s = replace(string(x), '\n' => ' ', r"Process\(`[^`]*`, " => "Process("); length(s) > 260 ? string(first(s, 260), "…") : s)
    report(r) = r[1] === :ok ? "ok" : string(r[1], ": ", short(r[2]))
    println("\nTwo routes for a program for Windows (a Windows host): `native` links by the host's `clang`, `lld` by `lld` with MinGW-w64's libraries")
    for (name, f) in ROUTES_CASES
        native = try SR.static_status(f) catch e; (:exception, sprint(showerror, e)) end
        lld = try SR.static_status(f; target = lld_target) catch e; (:exception, sprint(showerror, e)) end
        nogc = try SR.static_status(f; gc = false) catch e; (:exception, sprint(showerror, e)) end
        println(rpad(name, 32), " native: ", report(native), report(native) == report(lld) ? "   (the same by lld)" : string("\n", " "^32, " lld:    ", report(lld)),
                report(native) == report(nogc) ? "   (the same without the collector)" : string("\n", " "^32, " no gc:  ", report(nogc)))
    end
    println()
end
