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
    # what JavaScript could not give or take is refused, with the reason
    @test_throws "can not take" compile_shlib(length, (String,), dir, "refused"; target = "wasm64-unknown-unknown")
    @test_throws "can not return" compile_shlib(string, (Int,), dir, "refused"; target = "wasm64-unknown-unknown")
end
