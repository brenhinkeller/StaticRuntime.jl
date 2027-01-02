# Bonito: a library of Julia compiled to WebAssembly (`WasmLibrary`) in the JavaScript of a page (`ext/StaticRuntimeBonitoExt.jl`). Nothing runs in a browser here: the test
# makes the page, exports it to a folder, and looks at what is there and what the page says (`examples/bonito` and `examples/sciml` are built with the manual, and the library
# that such a page has, and its client, are run in Node.js by `test/cross`).
using Bonito

add_three!(out::Ptr{Float64}, n::Int) = (for i in 1:n; unsafe_store!(out, 3.0 * i, i); end; nothing)

@testset "Bonito" begin
    library = WasmLibrary([(add_three!, (Ptr{Float64}, Int))], "triple")
    @test library isa WasmLibrary
    @test all(isfile, values(StaticRuntime.files(library)))

    app = App() do session
        page = Bonito.DOM.div("a page")
        Bonito.onload(session, page, js"""function (page) {
            (async () => { const julia = await $(library); await julia.latest('add_three_', new Float64Array(3), 3); })();
        }""")
        return page
    end
    folder = mktempdir()
    export_static(folder, Routes("/" => app))
    html = read(joinpath(folder, "index.html"), String)
    # (with `/` between the folders, as Bonito writes them in the page: a path on Windows has `\\`)
    found = String[]
    for (root, _, names) in walkdir(folder), name in names
        push!(found, replace(relpath(joinpath(root, name), folder), '\\' => '/'))
    end
    # the three files of the library are assets of the page, in the folder of the export, and the page says where they are
    @test any(contains(r"^bonito/wasm/triple.*\.wasm$"), found)
    @test any(contains(r"^bonito/js/triple\.worker.*\.mjs$"), found)
    @test any(contains(r"^bonito/js/triple\.browser.*\.mjs$"), found)
    bundled = read(joinpath(folder, "bonito", "bin", only(filter(startswith("bonito/bin"), found)) |> basename), String)
    @test contains(bundled, "triple.worker") && contains(bundled, "keep: true")

    # the client that the page gets can be told where its files are, and has `latest`
    worker = read(StaticRuntime.files(library).worker, String)
    @test contains(worker, "files = undefined") && contains(worker, "latest(name")

    # a script that has no `SIGNATURES` is refused, and says what to do
    script = joinpath(mktempdir(), "nothing.jl")
    write(script, "f(x::Int) = x + 1\n")
    @test_throws ArgumentError WasmLibrary(script)
end
