# [Bonito](https://github.com/SimonDanisch/Bonito.jl), the framework for web pages: a `WasmLibrary` (a library of Julia compiled to WebAssembly) in the JavaScript of a page.
#
#     library = WasmLibrary(signatures, "name")
#     Bonito.onload(session, page, js"""function (page) {
#         (async () => {
#             const julia = await $(library);                    // the client of the library, which runs it in a Web Worker
#             const { value } = await julia.f(x);                // or `julia.latest("f", x)`, for a slider
#         })();
#     }""")
#
# The three files of the library are assets of the page: a server serves them, and `export_static(folder, Routes("/" => app))` writes them into the folder, next to the page
# (Bonito gives them names of its own, so the client is told where each is: `files` of `Julia`, see `runtime/wasm/worker.mjs`).

module StaticRuntimeBonitoExt

using StaticRuntime: StaticRuntime, WasmLibrary, files
using Bonito: Bonito, Asset, JSSourceContext, url

# the address of a file of the library, as the page has it (the address that Bonito gives is relative to the page where the files are written into a folder)
function file_url(context::JSSourceContext, path::AbstractString)
    return url(context.session, Asset(path))
end

function Bonito.print_js_code(io::IO, library::WasmLibrary, context::JSSourceContext)
    paths = files(library)
    worker = file_url(context, paths.worker)
    browser = file_url(context, paths.browser)
    wasm = file_url(context, paths.wasm)
    print(io, """(async () => {
        const where = (address) => new URL(address, document.baseURI).href;
        const { Julia } = await import(where($(repr(worker))));
        return new Julia({}, { keep: true, files: { browser: where($(repr(browser))), wasm: where($(repr(wasm))) } });
    })()""")
    return context
end

end
