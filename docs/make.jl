using StaticRuntime
using Documenter
using Literate

# The worked examples (`examples/`) are pages of the manual. Each is made from the source files of the example, which are Julia that runs as it is and has the
# text of the page in its comments (Literate.jl): `example_page` turns the files into markdown and joins them in one page, and nothing is run when the manual is made.
# The pages are written to `docs/src/examples/` (which is not kept in the repository).
const EXAMPLES = joinpath(@__DIR__, "..", "examples")
const EXAMPLE_PAGES = joinpath(@__DIR__, "src", "examples")

function example_page(name::AbstractString, directory::AbstractString, sources::AbstractString...)
    mkpath(EXAMPLE_PAGES)
    parts = map(sources) do source
        text = Literate.markdown(joinpath(EXAMPLES, directory, source), mktempdir(); execute = false, documenter = false, credit = false, name = "part")
        return replace(read(text, String), r"```@meta\nEditURL = [^\n]*\n```\n+" => "")
    end
    edit = "https://github.com/brenhinkeller/StaticRuntime.jl/blob/main/examples/$directory/$(first(sources))"
    write(joinpath(EXAMPLE_PAGES, name * ".md"), "```@meta\nEditURL = \"$edit\"\n```\n\n", join(parts, "\n"))
    return "examples/$name.md"
end

example_pages = [
    "Overview" => "examples.md",
    "A page with compiled Julia" => example_page("bonito", "bonito", "wave.jl", "build.jl"),
    "SciML in a page" => example_page("sciml", "sciml", "lorenz.jl", "build.jl"),
    "SciML on four threads" => example_page("sciml_native", "sciml", "native.jl"),
    "Threads" => example_page("threads", "threads", "mandelbrot.jl", "build.jl"),
    "MPI" => example_page("mpi", "mpi", "heat.jl", "build.jl"),
]

# The pages that the examples make (the examples for WebAssembly), built with the manual and served with it, at `live/`, when the manual is made in CI (or with `DOCS_EXAMPLES=true`):
# each is built in its own environment, and its `site/` is copied to `build/live/<name>`, where the pages of the manual link to it.
function build_live_examples(names::AbstractString...)
    for name in names
        directory = joinpath(EXAMPLES, name)
        julia = Base.julia_cmd()
        run(`$julia --startup-file=no --project=$directory -e "using Pkg; Pkg.instantiate()"`)
        run(`$julia --startup-file=no --project=$directory $(joinpath(directory, "build.jl"))`)
        cp(joinpath(directory, "site"), joinpath(mkpath(joinpath(@__DIR__, "build", "live")), name); force = true)
    end
end

DocMeta.setdocmeta!(StaticRuntime, :DocTestSetup, :(using StaticRuntime); recursive=true)

makedocs(;
    modules=[StaticRuntime, StaticRuntime.Runtime],
    authors="C. Brenhin Keller",
    repo="https://github.com/brenhinkeller/StaticRuntime.jl/blob/{commit}{path}#{line}",
    sitename="StaticRuntime.jl",
    format=Documenter.HTML(;
        prettyurls=get(ENV, "CI", "false") == "true",
        edit_link="main",
        canonical="https://brenhinkeller.github.io/StaticRuntime.jl",
        assets=String[],
    ),
    pages=[
        "Home" => "index.md",
        "Basic Usage" => "usage.md",
        "Compiling scripts" => "scripts.md",
        "Cross-compiling" => "cross.md",
        "Worked examples" => example_pages,
        "The Runtime" => "runtime.md",
        "Binary size and performance" => "performance.md",
        "Compiling: overrides, passes, and inference" => "compiling.md",
        "Supported libraries and packages" => "support.md",
        "Known Limitations" => "limits.md",
        "API Reference" => "reference.md",
    ],
)

if get(ENV, "CI", "false") == "true" || get(ENV, "DOCS_EXAMPLES", "false") == "true"
    build_live_examples("bonito", "sciml")
end

deploydocs(;
    repo="github.com/brenhinkeller/StaticRuntime.jl",
    devbranch="main",
)
