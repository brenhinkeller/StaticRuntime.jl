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

# (in the order that they are read: programs and libraries for the host, then pages for a browser, starting with one in plain JavaScript, then programs that use several threads or processes)
example_pages = [
    "Overview" => "examples.md",
    "Programs and libraries" => [
        "A first executable" => example_page("executable", "executable", "words.jl", "build.jl"),
        "A shared library" => example_page("library", "library", "stats.jl", "build.jl"),
    ],
    "In a browser" => [
        "Plain JavaScript and TypeScript" => example_page("web", "web", "life.jl", "build.jl"),
        "Bonito" => example_page("bonito", "bonito", "wave.jl", "build.jl"),
        "SciML in a page" => example_page("sciml", "sciml", "lorenz.jl", "build.jl"),
    ],
    "Threads and processes" => [
        "Threads" => example_page("threads", "threads", "mandelbrot.jl", "build.jl"),
        "Threads in a page" => example_page("web_threads", "web_threads", "mandelbrot.jl", "build.jl"),
        "SciML on four threads" => example_page("sciml_native", "sciml", "native.jl"),
        "MPI" => example_page("mpi", "mpi", "heat.jl", "build.jl"),
    ],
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
        prettyurls=true, # (always: a page is in a folder of its own, so the links to `live/` are the same locally as they are online; open the manual with a server, `python3 -m http.server -d docs/build`)
        edit_link="main",
        canonical="https://brenhinkeller.github.io/StaticRuntime.jl",
        assets=String[],
    ),
    pages=[
        "Home" => "index.md",
        "Basic Usage" => "usage.md",
        "Writing code to be compiled" => "writing.md",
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

# Every link to a page that an example makes has to arrive at it (a link from a page that is in a folder of its own is `../live/...`, and the manual was once deployed with a link that was not),
# and the page of each example has to have one: `names` are the examples that make pages, and the page of each is `examples/<name>.md`
function check_live_links(names::AbstractString...)
    build = joinpath(@__DIR__, "build")
    problems = String[]
    for (directory, _, files) in walkdir(build), file in files
        endswith(file, ".html") || continue
        page = joinpath(directory, file)
        for m in eachmatch(r"href=\"([^\"#?]*live/[^\"#?]*)\"", read(page, String))
            target = normpath(joinpath(directory, m.captures[1]))
            isfile(target) || push!(problems, string(relpath(page, build), " links to ", m.captures[1], ", which is not there"))
        end
    end
    for name in names
        page = joinpath(build, "examples", name, "index.html")
        isfile(page) && occursin("live/$name/index.html", read(page, String)) || push!(problems, "the page of the example $name does not link to its page, live/$name/index.html")
    end
    isempty(problems) || error("the pages of the examples:\n", join(problems, "\n"))
    return
end

if get(ENV, "CI", "false") == "true" || get(ENV, "DOCS_EXAMPLES", "false") == "true"
    build_live_examples("bonito", "web", "sciml", "web_threads")
    check_live_links("bonito", "web", "sciml", "web_threads")
end

deploydocs(;
    repo="github.com/brenhinkeller/StaticRuntime.jl",
    devbranch="main",
)
