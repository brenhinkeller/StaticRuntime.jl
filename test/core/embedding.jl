# Constants that are referenced by address, which `Runtime.embed_constants!` copies into the binary.
#
# A constant can point into the middle of an object (e.g. at the data of a string: LLVM folds the
# offset into the address). Objects are recognized by their type tag, which is the word before
# them, and for a pointer into a string, that word is the string's length: which looks like a valid
# tag for some lengths. Check that, for every length, the right object is found.

mutable struct EmbedTagField; a::Int64; b::Int64; c::Int64; end

@testset "Interior pointers" begin
    SC = StaticRuntime.StaticCompiler
    Runtime = StaticRuntime.Runtime

    # a module with a function that loads a byte from `addr`; returns the (name of the global,
    # offset into it) that the address was replaced by, or `nothing`
    function embedded(addr::UInt)
        SC.GPUCompiler.JuliaContext() do ctx
            mod = LLVM.Module("embedding_test")
            try
                fn = LLVM.Function(mod, "f", LLVM.FunctionType(LLVM.Int8Type()))
                @dispose builder = LLVM.IRBuilder() begin
                    LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(fn, "entry")))
                    ptr = LLVM.const_inttoptr(LLVM.ConstantInt(Int64(addr)), LLVM.PointerType())
                    LLVM.ret!(builder, LLVM.load!(builder, LLVM.Int8Type(), ptr))
                end
                Runtime.embed_constants!(mod)
                load = first(LLVM.instructions(first(LLVM.blocks(fn))))
                op = LLVM.operands(load)[1]
                text = string(op)
                occursin("inttoptr", text) && return nothing
                name = match(r"@(static_object_[0-9a-f]+)", text)
                # the object itself, or a constant offset into it (`getelementptr (i8, ptr @object, i64 offset)`)
                offset = if op isa LLVM.ConstantExpr && (m = match(r"i64 (\d+)\)$", text)) !== nothing
                    parse(Int, m.captures[1])
                else
                    0 # (not possible now: there is always the header)
                end
                return name === nothing ? nothing : (name.captures[1], offset)
            finally
                LLVM.dispose(mod)
            end
        end
    end

    strings = String[] # keep them alive: we look at their addresses
    failures = String[]
    for len in 0:1100
        s = String(rand('a':'z', len))
        push!(strings, s)
        base = UInt(pointer_from_objref(s))
        # the object itself, the length word, and (when there is room) the first data words
        for offset in (0, 8, 16, 24)
            offset == 0 || len >= offset - 8 + 1 || continue
            got = embedded(base + offset)
            expected = ("static_object_" * string(base, base = 16), StaticRuntime.Runtime.EMBED_HEADER + offset)
            got == expected || push!(failures, "length $len, offset $offset: got $got, expected $expected")
        end
    end
    # the same for binary data, which is more likely to contain words that look like type tags
    memories = Memory{UInt8}[]
    for len in 1:600
        m = Memory{UInt8}(undef, len)
        m .= rand(UInt8, len)
        push!(memories, m)
        base = UInt(pointer_from_objref(m))
        # the object, and the first bytes of its data, which follow the header of 16 bytes
        for offset in (0, 16, 24)
            offset == 0 || len > offset - 16 || continue
            got = embedded(base + offset)
            expected = ("static_object_" * string(base, base = 16), StaticRuntime.Runtime.EMBED_HEADER + offset)
            got == expected || push!(failures, "Memory{UInt8} of length $len, offset $offset: got $got, expected $expected")
        end
    end
    # and for a field of a struct that follows a number that is the tag of a builtin type (16 is one, and an `Int64` of 16 in a
    # struct before a `Symbol` made one of the programs of the fuzzing read a null `Symbol`): the address of the field is in the
    # struct, and not the start of an object of that type
    objects = EmbedTagField[]
    for tag in (16, 384) # (`Union{}` and `nothing`: the types that have one object, which no other address is. Other numbers that are tags of types are not told apart this way)
        m = EmbedTagField(0, Int64(tag), 0)
        push!(objects, m)
        base = UInt(pointer_from_objref(m))
        got = embedded(base + 16)
        expected = ("static_object_" * string(base, base = 16), StaticRuntime.Runtime.EMBED_HEADER + 16)
        got == expected || push!(failures, "a field after the number $tag: got $got, expected $expected")
    end
    @test isempty(failures)
    isempty(failures) || println(join(first(failures, 10), "\n"), "\n... ", length(failures), " in total")
end

# Constants are shared by all the functions of a library: they are compiled separately (and then
# linked), and a mutable object that they all refer to has to remain one object
@testset "Shared state across functions" begin
    @eval const SHARED_COUNTER = Ref(0)
    @eval shared_inc() = (SHARED_COUNTER[] += 1; Int(SHARED_COUNTER[]))
    @eval shared_get() = Int(SHARED_COUNTER[])
    lib = compile_shlib([(shared_inc, ()), (shared_get, ())], mktempdir())
    handle = dlopen(lib)
    try
        inc() = ccall(dlsym(handle, :shared_inc), Int, ())
        get() = ccall(dlsym(handle, :shared_get), Int, ())
        @test get() == 0
        @test inc() == 1
        @test inc() == 2
        @test get() == 2 # the same counter
    finally
        dlclose(handle)
    end
end

# The functions of a library are made as one module, with one runtime: more than one of them can allocate and throw, and the heap, the collector and the exceptions are of the library
lib_words(n::Int) = (words = [string("w", i) for i in 1:n]; length(join(words)))
lib_checked(x::Float64) = x < 0 ? throw(ArgumentError("negative")) : sqrt(x)
lib_caught(x::Float64) = try lib_checked(x) catch; -1.0 end
const LIB_SEEN = Dict{Int, String}()
lib_remember(k::Int) = (for i in 1:2000; join(string.(1:20)); end; LIB_SEEN[k] = string(k)^3; sum(length, values(LIB_SEEN); init = 0))
lib_ignores(a::Int, b::Float64, c::Int) = c
lib_nothing(p::Ptr{Int}) = (unsafe_store!(p, 7); nothing)

@testset "A library of functions that allocate and throw: gc = $gc" for gc in (:auto, 3)
    funcs = [(lib_words, (Int,)), (lib_checked, (Float64,)), (lib_caught, (Float64,)), (lib_remember, (Int,)), (lib_ignores, (Int, Float64, Int)), (lib_nothing, (Ptr{Int},))]
    lib = compile_shlib(funcs, mktempdir(), "several"; gc)
    handle = dlopen(lib)
    try
        f(name) = dlsym(handle, name)
        @test ccall(f(:lib_words), Int, (Int,), 12) == lib_words(12)
        @test ccall(f(:lib_checked), Float64, (Float64,), 16.0) == 4.0
        @test ccall(f(:lib_caught), Float64, (Float64,), -1.0) == -1.0
        total = 0
        for k in 1:20
            total = ccall(f(:lib_remember), Int, (Int,), k)
        end
        @test total == sum(k -> 3 * ndigits(k), 1:20)
        @test ccall(f(:lib_ignores), Int, (Int, Float64, Int), 1, 2.0, 3) == 3
        out = Ref(0)
        ccall(f(:lib_nothing), Cvoid, (Ptr{Int},), out)
        @test out[] == 7
        @test dlsym(handle, :static_library_call; throw_error = false) === nothing
    finally
        dlclose(handle)
    end
end

lib_twice(x::Int) = 2x
lib_twice(x::Float64) = 2x
@testset "The names of a library of several functions: demangle = $demangle" for demangle in (true, false, :itanium)
    # (the names are those that StaticCompiler gives, which tell the methods of one function apart where they say the types)
    funcs = demangle === true ? [(lib_twice, (Int,)), (lib_checked, (Float64,))] : [(lib_twice, (Int,)), (lib_twice, (Float64,))]
    # (for the host: `long` is 32 bits on Windows, where the name of an `Int` in `:itanium` is that of `long long`)
    names = StaticRuntime.StaticCompiler.compiled_names(funcs; demangle, target = StaticRuntime.StaticCompiler.StaticTarget())
    @test allunique(names)
    handle = dlopen(compile_shlib(funcs, mktempdir(), "named"; demangle))
    try
        @test ccall(dlsym(handle, Symbol(names[1])), Int, (Int,), 21) == 42
        second = dlsym(handle, Symbol(names[2]))
        @test demangle === true ? ccall(second, Float64, (Float64,), 4.0) == 2.0 : ccall(second, Float64, (Float64,), 4.0) == 8.0
    finally
        dlclose(handle)
    end
end
@testset "Functions of a library that would have one name" begin
    @test_throws ArgumentError compile_shlib([(lib_twice, (Int,)), (lib_twice, (Float64,))], mktempdir(), "same")
end

# What a function returns and does with its arguments is all there, whatever the others in the library need of it; and values that are narrower than a register
lib_constant(n::Int) = 42
lib_store_zero(p::Ptr{Int}) = (unsafe_store!(p, 5); 0)
lib_narrow(a::Int8, b::UInt16, c::Bool, x::Float32) = c ? Int16(a) : (b % Int16)
lib_negate(a::Int32) = -a
struct LibraryPair
    a::Int
    b::Int
end
lib_pair(n::Int) = LibraryPair(n, 2n)
lib_other(n::Int) = 41
@testset "A native library does what its Julia code does (compare_library)" begin
    signatures = [(lib_constant, (Int,)), (lib_store_zero, (Ptr{Int},)), (lib_narrow, (Int8, UInt16, Bool, Float32)), (lib_negate, (Int32,))]
    library = NativeLibrary(signatures, "compared")
    @test isfile(StaticRuntime.files(library).library)
    @test isempty(compare_library(library; trials = 8, rtol = 0))
    # a library that is not what its Julia code is is found, one call at a time
    wrong = NativeLibrary(Val(:made), library.name, library.directory, [(lib_other, (Int,))], ["lib_constant"])
    found = compare_library(wrong; trials = 3)
    @test length(found) == 3 && all(c -> c.library.value == 42 && c.julia.value == 41, found)
end
@testset "The results and arguments of the functions of a library" begin
    handle = dlopen(compile_shlib([(lib_constant, (Int,)), (lib_store_zero, (Ptr{Int},)), (lib_narrow, (Int8, UInt16, Bool, Float32)), (lib_negate, (Int32,))], mktempdir(), "results"))
    try
        f(name) = dlsym(handle, name)
        @test ccall(f(:lib_constant), Int, (Int,), 1) == 42
        out = Ref(11)
        @test ccall(f(:lib_store_zero), Int, (Ptr{Int},), out) == 0 && out[] == 5
        @test ccall(f(:lib_narrow), Int16, (Int8, UInt16, Bool, Float32), -3, 7, true, 1f0) == -3
        @test ccall(f(:lib_narrow), Int16, (Int8, UInt16, Bool, Float32), -3, 7, false, 1f0) == 7
        @test ccall(f(:lib_negate), Int32, (Int32,), 5) == -5
        @test dlsym(handle, :static_library_call; throw_error = false) === nothing
    finally
        dlclose(handle)
    end
    # (structs are not passed in slots: such a library is made as StaticCompiler makes it)
    handle = dlopen(compile_shlib([(lib_pair, (Int,)), (lib_constant, (Int,))], mktempdir(), "structs"))
    try
        # (a struct is not returned as C returns it, which is why StaticCompiler warns of one: `lib_pair` is not called, since a call that is wrong about where the result goes writes to memory that is anything)
        @test dlsym(handle, :lib_pair; throw_error = false) !== nothing
        @test ccall(dlsym(handle, :lib_constant), Int, (Int,), 1) == 42
    finally
        dlclose(handle)
    end
end

# A function of `@jsimport` is the page's in WebAssembly (`test/cross/library_tests.jl`): in a native program its body is run
@jsimport function lib_report(x::Int)::Int
    return x + 1
end
@jsimport function lib_note(x::Float64)::Nothing
    println("noted ", x)
end
@jsimport function lib_path(x::Vector{Float64}, label::String)::Int
    return length(x) + ncodeunits(label)
end
@jsimport function lib_samples(n::Int)::Vector{Float64}
    return fill(0.5, n)
end
@jsimport function lib_name(n::Int)::String
    return "name" * string(n)
end
@testset "A function of `@jsimport` in a native program" begin
    @test lib_path([1.0, 2.0], "ab") == 4
    @test lib_samples(3) == [0.5, 0.5, 0.5] && lib_name(7) == "name7"
    @test readchomp(`$(compile_executable(() -> (println(sum(lib_samples(opaque(4))), " ", lib_name(opaque(2))); 0), (), mktempdir(), "arrays"))`) == "2.0 name2"
    @test lib_report(41) == 42
    exe = compile_executable(() -> (println(lib_report(opaque(41))); lib_note(1.5); 0), (), mktempdir(), "report")
    @test readchomp(`$exe`) == "42\nnoted 1.5"
end

# The type objects that a program has are there to be told apart (the tag of an object, the type of an `isa`), and to be named: the
# supertypes, the wrappers and the names of the fields of them are not copied, which is most of the objects of a small program
@testset "Types are not copied with their supertypes" begin
    Runtime = StaticRuntime.Runtime
    embedded = Any[]
    main = StaticRuntime.make_main(() -> (println(42); 1))
    mod = static_llvm_module(main, Tuple{Int, Ptr{Ptr{UInt8}}}; llvm_postprocess = mod -> begin
        Runtime.link_runtime!(mod; strict = true, allow = (), gc = false)
        for g in LLVM.globals(mod)
            m = match(r"^static_object_([0-9a-f]+)$", LLVM.name(g))
            m === nothing && continue
            addr = parse(UInt, m.captures[1]; base = 16)
            Runtime.object_type(addr) === DataType && push!(embedded, unsafe_pointer_to_objref(Ptr{Cvoid}(addr)))
        end
    end)
    LLVM.dispose(mod)
    @test !isempty(embedded)
    @test !any(T -> T in (Number, Real, Integer, Signed, Any), embedded)
    # and what a program asks of a type that it has is still there
    named() = (n = 0; for x in Any[1, [1.5], (1, "a"), "s"]; n += length(String(nameof(typeof(x)))) + length(typeof(x).parameters); end; n)
    @test static_result(named) == named()
end

# A constant that is an immutable struct of many fields (392 bytes in one real case): its fields
# beyond 256 bytes were looked for as objects of their own, and not found
struct ManyFields
    a1::Vector{Int}
    a2::Vector{Int}
    a3::Vector{Int}
    a4::Vector{Int}
    a5::Vector{Int}
    a6::Vector{Int}
    a7::Vector{Int}
    a8::Vector{Int}
    b1::Vector{Int}
    b2::Vector{Int}
    b3::Vector{Int}
    b4::Vector{Int}
    b5::Vector{Int}
    b6::Vector{Int}
    b7::Vector{Int}
    b8::Vector{Int}
    c1::Vector{Int}
    c2::Vector{Int}
    c3::Vector{Int}
    c4::Vector{Int}
    c5::Vector{Int}
    c6::Vector{Int}
    c7::Vector{Int}
    c8::Vector{Int}
    d1::Vector{Int}
    d2::Vector{Int}
    d3::Vector{Int}
    d4::Vector{Int}
    d5::Vector{Int}
    d6::Vector{Int}
    d7::Vector{Int}
    d8::Vector{Int}
    e1::Vector{Int}
    e2::Vector{Int}
    e3::Vector{Int}
    e4::Vector{Int}
    e5::Vector{Int}
    e6::Vector{Int}
    e7::Vector{Int}
    e8::Vector{Int}
    name::String
end
const MANY = ManyFields((([i] for i in 1:40)..., "many")...)
many_sum(m::ManyFields) = m.a1[1] + m.b8[1] + m.c3[1] + m.d8[1] + m.e1[1] + m.e8[1] + ncodeunits(m.name)
@testset "Structs of many fields" begin
    @test sizeof(MANY) > 256
    @static_test many_sum(MANY)
end

# A field of a constant is read at its own address by the compiled code, which is inside the constant. A number in the field before it (`ntypes = 19` here)
# looks like the small number that is the tag of a type of Julia's own, so the address looked like the start of an object of that type, and not like what it is
struct InteriorTable{T}
    starts::Vector{UInt32}
    values::Vector{T}
end
struct InteriorHolder
    table::InteriorTable{UInt8}
    flag::UInt8
    count::Int
    first::Vector{Bool}
    second::Vector{UInt8}
    third::Vector{Bool}
end
const INTERIOR = InteriorHolder(InteriorTable{UInt8}(UInt32[0, 5], UInt8[1, 2]), 0x3, 19, [false, true, true], UInt8[7, 8, 9], [true, false, false])
interior_sum(i::Int) = Int(INTERIOR.first[i]) * 100 + Int(INTERIOR.second[i]) * 10 + Int(INTERIOR.third[i]) + INTERIOR.count
@testset "A field of a constant that follows a number" begin
    @test static_result(() -> interior_sum(opaque(2))) == interior_sum(2)
    @test static_result(() -> interior_sum(opaque(3))) == interior_sum(3)
end

# Constants that are vectors of unions of types without references (a byte for the type of each element), and one that was shifted, so that its reference is an element number
const UNION_VEC = Union{Int, Nothing}[1, nothing, 2, 3]
const UNION_VEC_SHIFTED = (v = Union{Int8, Float32, Nothing}[Int8(1), 2.5f0, nothing, Int8(4)]; popfirst!(v); v)
@testset "Vectors of unions" begin
    check_cases([
        "const Vector{Union{Int,Nothing}}" => () -> sum(x -> x === nothing ? 0 : x, UNION_VEC),
        "const Union vector, shifted"      => () -> (s = 0.0; for x in UNION_VEC_SHIFTED; s += x === nothing ? 100 : Float64(x); end; s),
    ])
end

# Elements that have no size (the type of a function, a struct with no fields): the reference into the memory of a vector of them is the number of an element, not a pointer
struct NoSize end
const NOSIZE_EMPTY = NoSize[]
const NOSIZE_TWO = [NoSize(), NoSize()]
const FUNCTIONS_OF_A_TYPE = typeof(sin)[]
@testset "Vectors of elements that have no size" begin
    check_cases([
        "an empty one, pushed to" => () -> (push!(NOSIZE_EMPTY, NoSize()); length(NOSIZE_EMPTY) + opaque(0)),
        "one with elements"       => () -> (push!(NOSIZE_TWO, NoSize()); length(NOSIZE_TWO) * 10 + Int(NOSIZE_TWO[1] === NoSize()) + opaque(0)),
        "of the type of a function" => () -> (push!(FUNCTIONS_OF_A_TYPE, sin); length(FUNCTIONS_OF_A_TYPE) + round(Int, FUNCTIONS_OF_A_TYPE[1](0.0)) + opaque(0)),
    ])
end

# A number in the code can be the address of an object of the process that compiles (found on aarch64 Linux, where Julia has memory at low addresses:
# the constant `115938146` was inside a symbol, and the program printed the address of a copy of it instead). A number is only an address if it is used as one.
const NUMBER_STRING = "a string that is long enough to hold an address"
@testset "Numbers that are data are not addresses" begin
    SC = StaticRuntime.StaticCompiler
    Runtime = StaticRuntime.Runtime
    i64() = LLVM.Int64Type() # (types are made in the context that is active)

    # whether the number `N` is still a number (an integer constant) in the instruction that `make` makes of it, after the constants are embedded
    function kept(N::UInt, make)
        SC.GPUCompiler.JuliaContext() do ctx
            mod = LLVM.Module("number_test")
            try
                fn = LLVM.Function(mod, "f", LLVM.FunctionType(i64(), [i64()]))
                inst, index = nothing, 0
                @dispose builder = LLVM.IRBuilder() begin
                    LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(fn, "entry")))
                    inst, index = make(builder, mod, fn, LLVM.ConstantInt(Int64(N)))
                end
                Runtime.embed_constants!(mod)
                return LLVM.operands(inst)[index] isa LLVM.ConstantInt
            finally
                LLVM.dispose(mod)
            end
        end
    end
    add(b, mod, fn, n) = (r = LLVM.add!(b, LLVM.parameters(fn)[1], n); LLVM.ret!(b, r); (r, 2))
    ret(b, mod, fn, n) = (r = LLVM.ret!(b, n); (r, 1))
    compare(b, mod, fn, n) = (c = LLVM.icmp!(b, LLVM.API.LLVMIntEQ, LLVM.parameters(fn)[1], n); LLVM.ret!(b, LLVM.zext!(b, c, i64())); (c, 2))
    function call(b, mod, fn, n)
        callee = LLVM.Function(mod, "c", LLVM.FunctionType(i64(), [i64()]))
        c = LLVM.call!(b, LLVM.function_type(callee), callee, [n])
        LLVM.ret!(b, c)
        return (c, 1)
    end
    function variadic_call(b, mod, fn, n)
        ft = LLVM.FunctionType(LLVM.Int32Type(), [LLVM.PointerType()]; vararg = true)
        callee = LLVM.Function(mod, "printf", ft)
        c = LLVM.call!(b, ft, callee, [LLVM.null(LLVM.PointerType()), n])
        LLVM.ret!(b, LLVM.sext!(b, c, i64()))
        return (c, 2)
    end

    type_address = UInt(pointer_from_objref(Int))               # the address of the type `Int64`
    symbol_field = UInt(pointer_from_objref(:abc)) + 16         # in the middle of a symbol (its hash)
    string_data = UInt(pointer_from_objref(NUMBER_STRING)) + 8  # the characters of a string, as a `Cstring` is made

    # the address of a type is replaced where the tag of an object is compared, and not where it is a number to compute with
    @test !kept(type_address, compare)
    @test kept(type_address, add)
    @test kept(type_address, ret)
    @test kept(type_address, variadic_call)
    # what is in the middle of a symbol is not an address that a call is given (a number, mostly)
    @test kept(symbol_field, call)
    @test kept(symbol_field, add)
    # the characters of a string are, as a `Cstring` of a literal (but not as an argument of `printf`'s `...`, or in arithmetic)
    @test !kept(string_data, call)
    @test kept(string_data, variadic_call)
    @test kept(string_data, add)
end

# The limbs of a `BigInt` constant are memory that GMP allocated: they are in the binary, and `d` points to them (and not null)
const EMBED_BIG = big(2)^100 + 7
@testset "A BigInt that is a constant" begin
    check_cases([
        "mod"        => () -> Int(EMBED_BIG % 1000) + opaque(0),
        "plus a variable" => () -> Int((EMBED_BIG + opaque(5)) % 1000),
        "a zero"     => () -> Int(big(0) + opaque(3)),
    ]; batch = false)
end

# An object of a mutable type that has no data (`Ref(nothing)`, or a `mutable struct` with no fields) is an object of its own, and not the one instance of its type: there are many of them
mutable struct EmbedEmptyMut end
const EMBED_EMPTY_A = EmbedEmptyMut()
const EMBED_EMPTY_B = EmbedEmptyMut()
const EMBED_REF_NOTHING = Ref(nothing)
const EMBED_REFS = [Ref(nothing), Ref(nothing)]
@testset "Objects of a mutable type that has no data" begin
    check_cases([
        "an empty mutable struct"   => () -> Int(EMBED_EMPTY_A === EMBED_EMPTY_A) + 10 * Int(EMBED_EMPTY_A === EMBED_EMPTY_B) + opaque(0),
        "Ref(nothing)"              => () -> Int(EMBED_REF_NOTHING[] === nothing) + opaque(0),
        "two of them in a vector"   => () -> Int(EMBED_REFS[1] === EMBED_REFS[2]) + 2 * Int(EMBED_REFS[1] === EMBED_REFS[1]) + opaque(0),
    ]; batch = false)
end

# An address in a constant that is made of others (a vector of pointers, a struct) is embedded as one that is by itself. The optimizer makes `store <2 x ptr> <ptr inttoptr (...), ptr inttoptr (...)>` of
# the two stores of the roots of an object when the processor has the vector registers (x86; ARM did not), and the address of a string that was only there was left as the address that it had in the
# process that compiled: a program that read it crashed (a loop over `pairs` of a `NamedTuple` of strings of different lengths, on x86).
@testset "Addresses in constants that are made of others" begin
    SC = StaticRuntime.StaticCompiler
    Runtime = StaticRuntime.Runtime
    strings = ["first of the roots", "second of the roots"]
    GC.@preserve strings begin
        addrs = [UInt(pointer_from_objref(s)) for s in strings]
        SC.GPUCompiler.JuliaContext() do ctx
            for shape in (:vector, :struct, :array)
                mod = LLVM.Module("aggregate_test")
                try
                    ptrT = LLVM.PointerType()
                    fn = LLVM.Function(mod, "f", LLVM.FunctionType(LLVM.VoidType(), [ptrT]))
                    @dispose builder = LLVM.IRBuilder() begin
                        LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(fn, "entry")))
                        ptrs = [LLVM.const_inttoptr(LLVM.ConstantInt(Int64(a)), ptrT) for a in addrs]
                        value = shape === :vector ? LLVM.ConstantVector(ptrs) :
                                shape === :struct ? LLVM.ConstantStruct(ptrs; packed = false) :
                                LLVM.ConstantArray(ptrT, ptrs)
                        LLVM.store!(builder, value, LLVM.parameters(fn)[1])
                        LLVM.ret!(builder)
                    end
                    @test occursin("inttoptr", string(fn))
                    Runtime.embed_constants!(mod)
                    text = string(fn)
                    @test !occursin("inttoptr", text)
                    @test length(unique(m.captures[1] for m in eachmatch(r"@(static_object_[0-9a-f]+)", text))) == 2
                finally
                    LLVM.dispose(mod)
                end
            end
        end
    end
end

# A lookup in a constant `Dict` with a constant key gives the value that is looked up, and the program does not hold the table: a tracked_dict of thousands of
# entries (the colour schemes of ColorSchemes.jl: two megabytes) is not in the binary of a program that reads one entry
const FOLDED_TABLE = Dict(Symbol("k", i) => collect(1.0:1000.0) .+ i for i in 1:200)
folded_lookup() = (println(sum(FOLDED_TABLE[:k7])); 0)
folded_lookup_output(exe) = first(split(readchomp(`$exe`), '\n'))

@testset "A lookup in a constant Dict with a constant key is folded" begin
    exe = compile_main(folded_lookup)
    @test folded_lookup_output(exe) == "507500.0"
    @test filesize(exe) < 400_000 # (200 vectors of 8 kB are 1.6 MB)
end

# A field that its package says that programs do not read (`unread_field`) is an empty array in the program: a table of a million numbers that a constant holds is not in the binary, and what else the constant holds is
struct UnreadHolder; label::String; table::Vector{Float64}; end
StaticRuntime.unread_field(::Type{UnreadHolder}, ::Val{:table}) = true
const UNREAD_HOLDER = UnreadHolder("kept", zeros(1_000_000))
unread_field_program() = (println(UNREAD_HOLDER.label, " ", length(UNREAD_HOLDER.table)); 0)

@testset "A field that programs do not read is not copied" begin
    exe = compile_main(unread_field_program)
    @test folded_lookup_output(exe) == "kept 0"
    @test filesize(exe) < 400_000 # (the table is 8 MB)
end

# The lookup is not folded where the program changes a table of its type: it gives what the table holds when the program runs
const MUTATED_TABLE = Dict(Symbol("m", i) => collect(1.0:500.0) .+ i for i in 1:5)
mutated_lookup() = (MUTATED_TABLE[:m1] = [1.0, 2.0]; println(sum(MUTATED_TABLE[:m1])); 0)

@testset "A lookup in a table that the program changes is not folded" begin
    exe = compile_main(mutated_lookup)
    @test folded_lookup_output(exe) == "3.0"
end

# A name that is given to a function that looks it up in a table (a constant Dict of names that the program looks up with a name that is not known) is followed through the functions that pass it on,
# through the keywords of a call too, so that the program has the entry that it reads and not the tracked dict (the colour schemes that UnicodePlots is given by name: 2.4 MB)
const TRACKED_DICT = Dict(Symbol("entry", i) => collect(1.0:500.0) .+ i for i in 1:300)
tracked_dict_pick(name::Symbol) = TRACKED_DICT[name]
tracked_dict_inner(x::Int; scheme::Symbol = :entry1, scale::Int = 1) = sum(tracked_dict_pick(scheme)) * x * scale
tracked_dict_outer(x::Int; scheme::Symbol = :entry1, scale::Int = 1) = tracked_dict_inner(x + 1; scheme, scale)
tracked_dict_lookup() = (println(tracked_dict_outer(1; scheme = :entry7, scale = 2)); 0)

@testset "A key of a tracked dict is followed to the lookup, through functions and keywords" begin
    exe = compile_main(tracked_dict_lookup)
    @test folded_lookup_output(exe) == string(tracked_dict_outer(1; scheme = :entry7, scale = 2))
    @test filesize(exe) < 500_000 # (300 vectors of 4 kB are 1.2 MB)
end

# `get` and `haskey` of a table are followed as `table[key]` is
table_get(name::Symbol) = get(TRACKED_DICT, name, nothing)
table_has(name::Symbol) = haskey(TRACKED_DICT, name)
table_get_lookup() = (println(sum(table_get(:entry7)::Vector{Float64})); println(table_has(:entry7), " ", table_has(:entry8)); 0)
table_has_missing() = (println(table_has(:entry7), " ", table_has(:missing)); 0)

@testset "get and haskey of a table are folded" begin
    exe = compile_main(table_get_lookup)
    @test split(readchomp(`$exe`), '\n')[1:2] == [string(sum(TRACKED_DICT[:entry7])), "true true"]
    @test filesize(exe) < 500_000
    # (a name that the table does not have is not one that is followed, so the program keeps the table, and gives what Julia does)
    exe = compile_main(table_has_missing)
    @test first(split(readchomp(`$exe`), '\n')) == "true false"
end

# The names that a constant named tuple is read with, when it holds data: the field that is read is the only one that the program has
const THEMES = (light = collect(1.0:5000.0), dark = collect(1.0:5000.0) .+ 1, other = collect(1.0:5000.0) .+ 2)
theme_pick(name::Symbol) = THEMES[name]
theme_inner(x::Int; theme::Symbol = :light) = sum(theme_pick(theme)) * x
theme_outer(x::Int; theme::Symbol = :light) = theme_inner(x + 1; theme)
theme_lookup() = (println(theme_outer(1; theme = :dark)); 0)
# (the same read with the name known: the program that has only the one array)
theme_direct() = (println(sum(THEMES.dark) * 2); 0)

@testset "A name that a constant named tuple is read with is followed to the read" begin
    exe = compile_main(theme_lookup)
    @test folded_lookup_output(exe) == string(theme_outer(1; theme = :dark))
    # (the size of a program is the platform's: the one array is all that it has more than the program that reads it directly. Three arrays would be 80 kB more)
    @test filesize(exe) < filesize(compile_main(theme_direct)) + 40_000
end

# What a lookup that is folded gives is a constant in the code, whatever it is: a string or a symbol is a value there, and not the name of a variable
const TEXT_VALUES = Dict(:a => "first", :b => :second)
const TEXT_FIELDS = (kind = :abc, label = "hello", names = [:x, :y], big = collect(1.0:5000.0))
text_values_lookup() = (println(TEXT_VALUES[:a], " ", get(TEXT_VALUES, :b, :none), " ", TEXT_FIELDS.kind, " ", TEXT_FIELDS.label, " ", TEXT_FIELDS[:label], " ", TEXT_FIELDS.names[2]); 0)

@testset "A string or a symbol that a lookup is folded to is a constant of the code" begin
    exe = compile_main(text_values_lookup)
    @test folded_lookup_output(exe) == "first second abc hello hello y"
end

# A type that has a free type variable is a constant that a lookup is made with or gives: the lookup is left as it is, and the program compiles
const TYPE_FIELDS = (kind = Vector{T} where T<:Integer, big = collect(1.0:5000.0))
const TYPE_TABLE = Dict(:a => Vector{T} where T<:Integer, :b => Matrix)
type_values_lookup() = (println(TYPE_FIELDS.kind <: AbstractVector, " ", TYPE_TABLE[:a] <: AbstractVector, " ", get(TYPE_TABLE, :b, nothing) === Matrix); 0)

@testset "A lookup that gives a type with a free type variable compiles" begin
    exe = compile_main(type_values_lookup)
    @test folded_lookup_output(exe) == "true true true"
end
