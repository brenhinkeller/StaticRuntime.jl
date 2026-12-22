# Strings and characters: building strings (`string` of characters, strings and symbols), `@assert` messages, CRC32c,
# `LazyString`, and the properties of characters (category, width, case) without utf8proc. Symbols as strings are in
# symbols.jl, and `string` of values of other types (`print_to_string`) in printing.jl.

# `string(chars, strings, symbols...)` (`_string`) loops over its arguments twice, the first time to add up their
# lengths and the second to copy them, again with arguments of different types: so recurse over them, as
# `print_to_string` does (printing.jl)
@override function Base._string(a::Union{Char, String, SubString{String}, Symbol}...)
    out = Base._string_n(string_size(a...))
    string_fill!(out, 1, a...)
    return out
end

string_size() = 0

string_size(v::Char, rest...) = ncodeunits(v) + string_size(rest...)

string_size(v::Union{String, SubString{String}}, rest...) = sizeof(v) + string_size(rest...)

string_size(v::Symbol, rest...) = symbol_length(v) + string_size(rest...)

string_fill!(out, offs) = nothing

function string_fill!(out, offs, v, rest...)
    offs += Base.__unsafe_string!(out, v, offs)
    return string_fill!(out, offs, rest...)
end

# `@assert cond "message $x"` (a message that is not a literal) makes the message with `_assert_tostring`, which is
# opaque to the compiler on purpose (`Core.compilerbarrier`), so it is a call on an `Any`. The message is a `String`,
# nearly always, and then there is nothing to do.
@override Base._assert_tostring(msg::String) = msg

# CRC-32C (Castagnoli, as the standard library `CRC32c` and the instructions of the processors have it), where Base
# calls `jl_crc32c`: one byte at a time, with a table. `crc` is the value of the end of the data before, as it is for
# the C function (it starts as 0), so it is turned about at the start and the end.
const CRC32C_TABLE = let table = Vector{UInt32}(undef, 256)
    for i in 0:255
        c = UInt32(i)
        for _ in 1:8
            c = (c & 1) != 0 ? (c >> 1) ⊻ 0x82f63b78 : c >> 1
        end
        table[i + 1] = c
    end
    table
end

@override function Base.unsafe_crc32c(a, n, crc)
    c = ~convert(UInt32, crc) # (as `ccall` converts the arguments)
    holder = Base.cconvert(Ptr{UInt8}, a) # (what `ccall` makes of the argument: a pointer to the data of an array, a string, or a `Ref`)
    GC.@preserve holder begin
        p = Base.unsafe_convert(Ptr{UInt8}, holder)
        i = 0
        while i < n
            c = @inbounds(CRC32C_TABLE[((c ⊻ unsafe_load(p, i + 1)) & 0xff) + 1]) ⊻ (c >> 8)
            i += 1
        end
    end
    return ~c
end

# Base's methods of `_crc32c` for integers (and so for a `UUID`, by its `UInt128`) call `jl_crc32c` themselves, not
# `unsafe_crc32c`. (Only these types: an override is used over a method of Base that is more specific, so a wider one
# would take the place of the methods for strings, arrays and streams, which already end in `unsafe_crc32c`.)
@override function Base._crc32c(x::Union{UInt8, UInt16, UInt32, UInt64, UInt128}, crc::UInt32 = 0x00000000)
    r = Ref(x)
    return GC.@preserve r Base.unsafe_crc32c(Ptr{UInt8}(pointer_from_objref(r)), sizeof(x), crc)
end

## `LazyString`
#
# `lazy"..."` (what the messages of `SciMLLogging`, and of some other packages, are) keeps its parts in a field of the
# type `Tuple`, which is not a concrete type: what is in it, and where, is only known when the program runs, and there
# is no way to read the elements of a tuple of a type that is not known without the runtime. Code that makes such
# messages compiles (the messages are made, and kept as they are); one that is turned into a `String` (printed, ...) is
# an error when the program runs, which says so. (A string that was made before, `l.str`, is the one that is given.) The
# packages that make them make them for messages that are not shown by default (`SciMLLogging`).
#
# (Making the string from the types of the tuples that the program stores in the field, found as for any field of an
# abstract type, was tried: the messages of `SciMLLogging` have parts whose `print` does not compile, and every program
# that solves a differential equation was refused.)
@override function Base.String(l::Base.LazyString)
    old = @atomic :acquire l.str
    old === nothing || return old::String
    throw(ArgumentError("a lazy string (`lazy\"...\"`) is made into a string when the program runs, which a program can't do: its parts are a tuple whose types are not known when compiling"))
end
