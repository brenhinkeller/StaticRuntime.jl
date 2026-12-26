# `fuse_sincos`: the sine and the cosine of the same number, where one is always followed by the other (in one block, or in blocks that are always run together), are made by one call of `sincos` (`sincospi` for `sinpi` and
# `cospi`), which is on by default (src/inference/sincos.jl). The results are those of the separate calls, bit for bit.

hidden_number(x::Float64) = reinterpret(Float64, reinterpret(UInt64, x) | (time_ns() >> 63)) # (the compiler does not know the number)
hidden_number(x::Float32) = reinterpret(Float32, reinterpret(UInt32, x) | UInt32(time_ns() >> 63))
sin_and_cos(x::Float64) = sin(x) * cos(x)
sin_and_cos_32(x::Float32) = sin(x) + cos(x)
pi_pair(x::Float64) = sinpi(x) - cospi(x)
only_sine(x::Float64) = sin(x) * sin(x)
two_numbers(x::Float64, y::Float64) = sin(x) * cos(y)
# (the sine and the cosine of one number in different blocks: when each is in a branch of its own, the one is not run where the other is)
different_blocks(x::Float64, b::Bool) = b ? sin(x) : cos(x)
# (only the cosine is in a branch: a way through the code has the sine and not the cosine, so the cosine is not made with it)
cosine_in_a_branch(x::Float64, b::Bool) = (s = sin(x); b ? s * cos(x) : s)
@noinline not_inlined(y::Float64) = y + 1.0
# (a branch between the two, and both in blocks that are run together: the sine is first, and the block of the cosine is always the one that follows it)
across_a_branch(x::Float64, b::Bool) = (s = sin(x); y = b ? not_inlined(x) : x - 1.0; s * cos(x) + y)
# (the number is another where the cosine is asked for: the sine is of the one before the step and the cosine of the one after)
steps(x::Float64, n::Int) = (s = 0.0; for _ in 1:n; s += sin(x); x += 0.125; s += cos(x); end; s)
# (the pair of two numbers, in a loop that gives each its own)
in_a_loop(n::Int) = (s = 0.0; for i in 1:n; x = hidden_number(i * 1.0e-3); s += sin(x) * cos(x) + sinpi(x) * cospi(x); end; s)

# the bits of the results for numbers of every kind: the checksum of them, which is the same for the separate calls and the fused one
function fuse_checksum()
    h = UInt64(0)
    for x in (0.0, -0.0, 1.0e-300, 5.0e-324, 0.3, -0.3, 0.7853981633974483, 1.5707963267948966, 3.141592653589793, 1.0e5, -1.0e5, 1.0e10, 1.0e22, 1.0e300)
        y = hidden_number(x)
        h = h * 0x100000001b3 + reinterpret(UInt64, sin_and_cos(y))
        h = h * 0x100000001b3 + reinterpret(UInt64, pi_pair(y))
        abs(y) < 1.0e30 && (h = h * 0x100000001b3 + reinterpret(UInt32, sin_and_cos_32(Float32(y))))
    end
    for i in 1:2000
        y = hidden_number(sin(i * 1.0) * 10.0^(i % 9 - 4))
        h = h * 0x100000001b3 + reinterpret(UInt64, sin_and_cos(y))
        h = h * 0x100000001b3 + reinterpret(UInt64, pi_pair(y))
    end
    for i in 1:200
        y = hidden_number(i * 0.37)
        h = h * 0x100000001b3 + reinterpret(UInt64, across_a_branch(y, i % 3 == 0)) + reinterpret(UInt64, cosine_in_a_branch(y, i % 2 == 0)) + reinterpret(UInt64, steps(y, 7))
    end
    println(h)
    println(reinterpret(UInt64, in_a_loop(100_000)))
    return 0
end

# an infinite number is an error, as it is without the fusing (`DomainError`)
function fuse_error()
    x = hidden_number(Inf)
    try
        println(sin_and_cos(x))
    catch e
        println(e isa DomainError)
    end
    return 0
end

@testset "fuse_sincos: a sine and a cosine of one number are made together" begin
    host = StaticRuntime.default_target().triple
    ir(f, T; kwargs...) = read(compile_executable(StaticRuntime.make_main(() -> (println(f(hidden_number(T(0.5)))); 0)), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, optimize = false, kwargs...), String)
    fused(text) = occursin("sincos", text)
    split_calls(text) = occursin(r"@julia_sin_\d", text) || occursin(r"@julia_cos_\d", text)

    @testset "the option" begin
        @test StaticRuntime.resolve_fuse_sincos(:auto) && StaticRuntime.resolve_fuse_sincos(true) && !StaticRuntime.resolve_fuse_sincos(false)
        @test_throws ArgumentError StaticRuntime.resolve_fuse_sincos(:sometimes)
    end

    @testset "what is fused" begin
        @test fused(ir(sin_and_cos, Float64; fuse_sincos = true)) && !fused(ir(sin_and_cos, Float64; fuse_sincos = false))
        @test fused(ir(sin_and_cos_32, Float32; fuse_sincos = true)) && !fused(ir(sin_and_cos_32, Float32; fuse_sincos = false))
        @test fused(ir(pi_pair, Float64; fuse_sincos = true)) && !fused(ir(pi_pair, Float64; fuse_sincos = false))
        # (`:auto`, the default, is on, with `optimize` or without: with it the module is that after the optimizer of LLVM, which has made `sincos` a part of the code that calls it, so the name is not in the text there)
        @test fused(ir(sin_and_cos, Float64)) && fused(ir(sin_and_cos, Float64; fuse_sincos = :auto))
        @test fused(ir((x -> across_a_branch(x, x > 0.25)), Float64; fuse_sincos = true)) && !fused(ir((x -> across_a_branch(x, x > 0.25)), Float64; fuse_sincos = false))
    end

    @testset "what is not" begin
        @test !fused(ir(only_sine, Float64; fuse_sincos = true))
        @test !fused(ir((x -> two_numbers(x, x + 1.0)), Float64; fuse_sincos = true))
        @test !fused(ir((x -> different_blocks(x, x > 0.25)), Float64; fuse_sincos = true))
        @test !fused(ir((x -> cosine_in_a_branch(x, x > 0.25)), Float64; fuse_sincos = true))
        @test !fused(ir((x -> steps(x, 3)), Float64; fuse_sincos = true))
    end

    @testset "the results are the same bit for bit" begin
        exe(f; kwargs...) = compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; optimize = false, kwargs...)
        plain = read(`$(exe(fuse_checksum; fuse_sincos = false))`, String)
        @test read(`$(exe(fuse_checksum; fuse_sincos = true))`, String) == plain
        # (and Julia's own: the same checksum as the separate calls compute here)
        @test split(plain)[1:2] == split(sprint(io -> begin
            h = UInt64(0)
            for x in (0.0, -0.0, 1.0e-300, 5.0e-324, 0.3, -0.3, 0.7853981633974483, 1.5707963267948966, 3.141592653589793, 1.0e5, -1.0e5, 1.0e10, 1.0e22, 1.0e300)
                h = h * 0x100000001b3 + reinterpret(UInt64, sin_and_cos(x))
                h = h * 0x100000001b3 + reinterpret(UInt64, pi_pair(x))
                abs(x) < 1.0e30 && (h = h * 0x100000001b3 + reinterpret(UInt32, sin_and_cos_32(Float32(x))))
            end
            for i in 1:2000
                x = sin(i * 1.0) * 10.0^(i % 9 - 4)
                h = h * 0x100000001b3 + reinterpret(UInt64, sin_and_cos(x))
                h = h * 0x100000001b3 + reinterpret(UInt64, pi_pair(x))
            end
            for i in 1:200
                y = i * 0.37
                h = h * 0x100000001b3 + reinterpret(UInt64, across_a_branch(y, i % 3 == 0)) + reinterpret(UInt64, cosine_in_a_branch(y, i % 2 == 0)) + reinterpret(UInt64, steps(y, 7))
            end
            println(io, h)
            println(io, reinterpret(UInt64, in_a_loop(100_000)))
        end))
        @test read(`$(exe(fuse_error; fuse_sincos = true))`, String) == read(`$(exe(fuse_error; fuse_sincos = false))`, String) == "true\n0\n"
    end
end
