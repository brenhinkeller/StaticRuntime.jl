# `ffp_contract = true`: the multiplications and additions of the code of the program are allowed to fuse (src/runtime/contract.jl). Only the author's code is: not `Base`.

# `x * x - y` is one rounding when it is fused, and two when it is not: for `x = 1 + 2^-27` the product is `1 + 2^-26 + 2^-54`, which rounds to `1 + 2^-26`
fused_difference(x::Float64, y::Float64) = x * x - y
power(x::Float64, y::Float64) = x^y
# (the numbers are hidden from the compiler, which would otherwise do the arithmetic when compiling: an `or` with a bit that is zero, which is not known; there is no arithmetic of floats in it)
hidden(x::Float64) = reinterpret(Float64, reinterpret(UInt64, x) | (time_ns() >> 63))
contract_main() = (println(fused_difference(hidden(1.0 + 2.0^-27), hidden(1.0 + 2.0^-26))); 0)
power_main() = (println(power(hidden(1.2345), hidden(7.5))); 0)

@testset "The fusing of multiplications and additions" begin
    host = StaticRuntime.default_target().triple
    # (`optimize` is `false` unless it is asked for: the environment variable `STATIC_RUNTIME_OPTIMIZE` can change what it is by default)
    ir(f; optimize = false, kwargs...) = read(compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, optimize, kwargs...), String)
    # (the flag is on the instructions of the author's code. `Base` has some of its own, where it is meant to (`@fastmath`, `muladd`): the option does not add any to the code of `Base`)
    flagged(text) = count("contract double", text)
    @test flagged(ir(contract_main; ffp_contract = true)) > flagged(ir(contract_main))
    @test flagged(ir(power_main; ffp_contract = true)) == flagged(ir(power_main)) # (`x^y` is exact only if each operation is rounded)
    # `:auto` (the default) is on with `optimize` (LLVM's) and off without; asked for, it is as it is asked
    @test flagged(ir(contract_main; optimize = true)) == flagged(ir(contract_main; ffp_contract = true, optimize = true)) > flagged(ir(contract_main; optimize = true, ffp_contract = false))
    @test flagged(ir(contract_main)) == flagged(ir(contract_main; ffp_contract = false))
    @test_throws ArgumentError ir(contract_main; ffp_contract = :sometimes)
    # the results: the same as `fma` where the CPU has it (on AArch64 it always does), and as Julia gives without
    exe(f; optimize = false, kwargs...) = compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; optimize, kwargs...)
    unfused = split(read(`$(exe(contract_main))`, String))[1]
    @test unfused == string(fused_difference(1.0 + 2.0^-27, 1.0 + 2.0^-26)) == "0.0"
    if Sys.ARCH === :aarch64
        @test split(read(`$(exe(contract_main; ffp_contract = true))`, String))[1] == string(fma(1.0 + 2.0^-27, 1.0 + 2.0^-27, -(1.0 + 2.0^-26)))
    end
    @test split(read(`$(exe(power_main; ffp_contract = true))`, String))[1] == string(power(1.2345, 7.5))
    # (WebAssembly has no scalar `fma`: `:auto` is off there, with `optimize` too)
    wasm_ir(; optimize = false, kwargs...) = read(compile_executable(StaticRuntime.make_main(contract_main), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = "wasm64-unknown-unknown", output = :llvmir, optimize, kwargs...), String)
    @test flagged(wasm_ir(; optimize = :llvm)) == flagged(wasm_ir(; optimize = :llvm, ffp_contract = false))
    @test_throws ArgumentError compile_executable(StaticRuntime.make_main(contract_main), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = "wasm64-unknown-unknown", ffp_contract = true)
end
