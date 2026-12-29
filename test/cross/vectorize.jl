# A program for a CPU of an architecture that Julia's LLVM has no code generator for (x86-64 on Apple Silicon) is optimized by the `opt` next to the `llc` that makes its objects, which is told the CPU: the loops of
# `vector_math` are vectorized for the vectors that it has. What is looked at is the instructions of the object (`llvm-objdump`, next to the `llc` as well), so it is not made where there is no `llc` for x86-64.
@testset "Objects for a CPU that Julia's LLVM has no code generator for are vectorized for it" begin
    llc = StaticRuntime.julia_llvm_has("x86_64-unknown-linux-gnu") ? nothing : other_llc("x86_64")
    objdump = llc === nothing ? nothing : joinpath(dirname(llc.exec[1]), "llvm-objdump")
    if llc === nothing || !isfile(objdump) || !isfile(joinpath(dirname(llc.exec[1]), "opt"))
        @info "The objects for x86-64 are not looked at: no `llc`, `opt` and `llvm-objdump` for it (here, or Julia's LLVM has it)"
    else
        triple = "x86_64-unknown-linux-gnu"
        function main()
            n = 1000 + Int(time_ns() >> 63)
            x = Vector{Float64}(undef, n)
            y = Vector{Float64}(undef, n)
            for i in 1:n
                x[i] = 0.001 * i
            end
            @inbounds for i in 1:n
                y[i] = sin(x[i])
            end
            println(y[n])
            return 0
        end
        # (the number of arithmetic instructions on vectors of 2, 4 and 8 numbers)
        function widths(target; kwargs...)
            dir = mktempdir()
            object = compile_executable(StaticRuntime.make_main(main), (Int, Ptr{Ptr{UInt8}}), dir, "p"; target, output = :object, optimize = true, vector_math = true, kwargs...)
            code = read(`$objdump -d --no-show-raw-insn $object`, String)
            return map(r -> count(_ -> true, eachmatch(Regex("(mul|add|sub|fmadd[0-9]*|div)pd[^\\n]*$r"), code)), ("xmm", "ymm", "zmm"))
        end
        target(cpu) = StaticRuntime.cross_target(triple; cpu, llc)
        generic = widths(target("generic"))
        @test generic[1] > 20 && generic[2] == 0 && generic[3] == 0
        avx2 = widths(target("x86-64-v3"))
        @test avx2[2] > 20 && avx2[3] == 0
        # (the CPU prefers vectors of 256 bits, and `vector_width` asks for 512, or for fewer)
        @test widths(target("skylake-avx512"))[3] == 0
        wide = widths(target("skylake-avx512"); vector_width = 512)
        @test wide[3] > 20 # (the loop for what is left over may use vectors of 256 bits: only those of 512 are counted)
        @test widths(target("skylake-avx512"); vector_width = 128)[2:3] == (0, 0)
    end
end
