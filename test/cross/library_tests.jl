# `compile_shlib` for WebAssembly: the functions of `library.jl` made into a library, and called from JavaScript (`check_library.mjs`)
module LibraryFunctions
include("library.jl")
end

@testset "A library for a page" begin
    dir = mktempdir()
    wasm = compile_shlib(LibraryFunctions.LIBRARY, dir, "library"; target = "wasm64-unknown-unknown")
    @test isfile(wasm) && isfile(joinpath(dir, "library.browser.mjs"))
    node = node_command()
    if node !== nothing
        @test readchomp(ignorestatus(`$node $(joinpath(@__DIR__, "check_library.mjs")) $(joinpath(dir, "library.mjs"))`)) |> output -> endswith(output, "ok")
    end
    # in ordinary Julia the body of a function of `@jsimport` is run
    @test LibraryFunctions.steps(4) == 4 && LibraryFunctions.narrowed(1) == 0
    @test_throws ArgumentError @eval @jsimport function takes_a_dict(d::Dict{Int,Int})::Nothing end
    @test_throws ArgumentError @eval @jsimport function returns_a_string(n::Int)::String end
    # what JavaScript could not give or take is refused, with the reason
    @test_throws "can not take" compile_shlib(length, (String,), dir, "refused"; target = "wasm64-unknown-unknown")
    @test_throws "can not return" compile_shlib(string, (Int,), dir, "refused"; target = "wasm64-unknown-unknown")
end
