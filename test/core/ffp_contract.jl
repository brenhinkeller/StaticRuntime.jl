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
    # (the same program with the same options is made once: the tests below ask for some of them more than once)
    made = Dict{Any, String}()
    ir(f; optimize = false, kwargs...) = get!(made, (f, optimize, NamedTuple(kwargs))) do
        read(compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, optimize, kwargs...), String)
    end
    # (the flag is on the instructions of the author's code. `Base` has some of its own, where it is meant to (`@fastmath`, `muladd`): the option does not add any to the code of `Base`)
    flagged(text) = count("contract double", text)
    @test flagged(ir(contract_main; ffp_contract = true)) > flagged(ir(contract_main))
    @test flagged(ir(power_main; ffp_contract = true)) == flagged(ir(power_main)) # (`x^y` is exact only if each operation is rounded)
    # `:auto` (the default) is on with `optimize` (LLVM's) and off without; asked for, it is as it is asked
    @test flagged(ir(contract_main; optimize = true)) == flagged(ir(contract_main; ffp_contract = true, optimize = true)) > flagged(ir(contract_main; optimize = true, ffp_contract = false))
    @test_throws ArgumentError ir(contract_main; ffp_contract = :sometimes)
    # the results: the same as `fma` where the CPU has it (on AArch64 it always does), and as Julia gives without
    exe(f; optimize = false, kwargs...) = compile_executable(StaticRuntime.make_main(f), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; optimize, kwargs...)
    unfused = split(read(`$(exe(contract_main))`, String))[1]
    @test unfused == string(fused_difference(1.0 + 2.0^-27, 1.0 + 2.0^-26)) == "0.0"
    if Sys.ARCH === :aarch64
        @test split(read(`$(exe(contract_main; ffp_contract = true))`, String))[1] == string(fma(1.0 + 2.0^-27, 1.0 + 2.0^-27, -(1.0 + 2.0^-26)))
    end
    @test split(read(`$(exe(power_main; ffp_contract = true))`, String))[1] == string(power(1.2345, 7.5))
    # (WebAssembly has no scalar `fma`: `:auto` is off there, with `optimize` too, and `true` asks for it: the fused operations are made, and not refused)
    wasm_ir(; optimize = false, kwargs...) = read(compile_executable(StaticRuntime.make_main(contract_main), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = "wasm64-unknown-unknown", output = :llvmir, optimize, kwargs...), String)
    @test flagged(wasm_ir(; optimize = :llvm)) == flagged(wasm_ir(; optimize = :llvm, ffp_contract = false))
    @test flagged(wasm_ir(; ffp_contract = true)) > flagged(wasm_ir(; optimize = :llvm))
end

# The sum of a loop is not fused where its product is not in the chain of the sum (`chain_product` of src/runtime/contract.jl): the loop of a dot product, which is made longer by the fusing
# (an `fma` takes 4 cycles on an M1, and an `fadd` 3). Where the product has the sum in it (`x += h * x`) the chain is made shorter, and where the order of the additions is not that of the program
# (`reassoc` too: where the loop is not vectorized the sum is still a chain).
@testset "The sum of a loop is not fused when the product is not in its chain" begin
    loop(flags, product) = """
        define double @f(ptr %a, ptr %b, i64 %n, double %h) {
        entry:
          br label %loop
        loop:
          %i = phi i64 [ 0, %entry ], [ %i1, %loop ]
          %s = phi double [ 0.0, %entry ], [ %s1, %loop ]
          %pa = getelementptr double, ptr %a, i64 %i
          %pb = getelementptr double, ptr %b, i64 %i
          %x = load double, ptr %pa
          %y = load double, ptr %pb
          %m = $product
          %s1 = fadd $flags double %s, %m
          %i1 = add i64 %i, 1
          %c = icmp eq i64 %i1, %n
          br i1 %c, label %exit, label %loop
        exit:
          ret double %s1
        }"""
    function chain_of(text)
        LLVM.@dispose ctx = LLVM.Context() begin
            mod = parse(LLVM.Module, text)
            found = nothing
            for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
                found === nothing && LLVM.opcode(inst) == LLVM.API.LLVMFAdd && (found = StaticRuntime.Runtime.chain_product(inst))
            end
            result = found === nothing ? nothing : LLVM.opcode(found)
            LLVM.dispose(mod)
            return result
        end
    end
    @test chain_of(loop("", "fmul double %x, %y")) == LLVM.API.LLVMFMul   # s += a[i] * b[i]
    @test chain_of(loop("", "fmul double %h, %s")) === nothing              # s += h * s: the product has the sum in it
    @test chain_of(loop("", "fmul double %x, %s")) === nothing
    # (also a sum that may be reordered: it is a chain where the loop is not vectorized)
    @test chain_of(loop("reassoc", "fmul double %x, %y")) == LLVM.API.LLVMFMul
    @test chain_of(loop("", "fadd double %x, %y")) === nothing              # (not a product)
    # a loop where a division takes longer than the sum does, and a sum that is made under a condition (the loop has more than a block): not a chain that matters
    divides = replace(loop("", "fmul double %x, %y"), "%y = load double, ptr %pb" => "%z = load double, ptr %pb\n  %y = fdiv double 1.0, %z")
    @test chain_of(divides) === nothing
    conditional = """
        define double @f(ptr %a, ptr %b, i64 %n) {
        entry:
          br label %loop
        loop:
          %i = phi i64 [ 0, %entry ], [ %i1, %latch ]
          %s = phi double [ 0.0, %entry ], [ %s2, %latch ]
          %pa = getelementptr double, ptr %a, i64 %i
          %x = load double, ptr %pa
          %t = fcmp olt double %x, 1.0
          br i1 %t, label %then, label %latch
        then:
          %pb = getelementptr double, ptr %b, i64 %i
          %y = load double, ptr %pb
          %m = fmul double %x, %y
          %s1 = fadd double %s, %m
          br label %latch
        latch:
          %s2 = phi double [ %s, %loop ], [ %s1, %then ]
          %i1 = add i64 %i, 1
          %c = icmp eq i64 %i1, %n
          br i1 %c, label %exit, label %loop
        exit:
          ret double %s2
        }"""
    @test chain_of(conditional) === nothing
end

# `reassoc = true`: the operations of the author's code may be reordered (`allow_reassociation!`)
function sum_loop(a::Vector{Float64})
    s = 0.0
    for x in a
        s += x * x
    end
    return s
end
function reassoc_main()
    println(sum_loop(fill(hidden(0.1), 1000)))
    return 0
end
@testset "reassoc" begin
    host = StaticRuntime.default_target().triple
    function ir(f; kwargs...)
        main = StaticRuntime.make_main(f)
        return read(compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, kwargs...), String)
    end
    marked(text) = count(r"f(add|mul|sub|div) reassoc", text)
    @test marked(ir(reassoc_main; reassoc = false)) == 0
    @test marked(ir(reassoc_main; reassoc = true)) > 0
    # (the flag is there after the optimizer too: the sum of the loop is made of instructions that have it)
    @test occursin("fadd reassoc", ir(reassoc_main; reassoc = true, optimize = true))
    # (and it is there before the first optimization: the vectorizer, which runs in it, makes the sum in lanes that are added together, and not in the order of the loop)
    @test occursin(r"fadd reassoc[a-z ]* <\d+ x double>", ir(reassoc_main; reassoc = true))
    # (the result is the sum, up to the order that it is made in)
    main = StaticRuntime.make_main(reassoc_main)
    exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; reassoc = true, optimize = true)
    printed = parse(Float64, split(read(`$exe`, String))[1])
    @test isapprox(printed, sum_loop(fill(0.1, 1000)); rtol = 1e-12)
end

# `reassoc = true` makes a recursion that adds up floats a loop (`nsz` on that sum only: LLVM wants it to see the sum as associative), where the stack is not deep enough for it as it is written
@noinline recursive_sum(n::Int) = n == 0 ? 0.0 : Float64(n) + recursive_sum(n - 1)
function recursive_sum_main()
    println(recursive_sum(Base.inferencebarrier(300_000_000)::Int))
    return 0
end
@testset "reassoc: recursion that adds up" begin
    main = StaticRuntime.make_main(recursive_sum_main)
    exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; reassoc = true, optimize = true)
    @test parse(Float64, split(read(`$exe`, String))[1]) == 300_000_000 * 300_000_001 / 2
    # (and the sum of a loop does not have `nsz`)
    host = StaticRuntime.default_target().triple
    text = read(compile_executable(StaticRuntime.make_main(reassoc_main), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, reassoc = true), String)
    @test !occursin("nsz", text)
end
