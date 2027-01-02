# What compiles from the standard libraries and from the packages that programs use: a survey that is kept as tests, so that what works stays working. The programs compile to
# executables and have to print what Julia gives for the same code. It takes a few minutes (`GROUP=Packages`, or `GROUP=Core` for the tests of the package alone).
#
# `PACKAGES=Dates,StatsBase` (the names of the files, or parts of them) runs only some of them.
println("\n")
@info "Package tests, including stdlibs:"

@isdefined(check_cases) || include("../helpers.jl")
include_timed("common.jl")

const STDLIBS = String["dates", "delimitedfiles", "downloads", "encoding", "future", "libdl", "linearalgebra", "logging", "mmap", "printf", "serialization", "sha", "sockets", "sparsearrays", "statistics", "styledstrings", "uuids"]
const PACKAGES_TESTED = String["datastructures", "bonito", "distributions", "enzyme", "examples", "ferrite", "graphs", "json", "jump", "lsqfit", "makie", "mpi", "nanstatistics", "observables", "optparse", "orderedcollections", "parsers", "progressmeter", "sciml", "specialfunctions", "staticarrays", "statsbase", "unicodeplots"]
const ALL = [STDLIBS; PACKAGES_TESTED]
selected = get(ENV, "PACKAGES", "")
selected = isempty(selected) ? ALL : [lowercase(strip(s)) for s in split(selected, ',')]

# Each file is included in a module of its own, so that what one of them defines, or takes from a package with `using`, is not a name that another sees (StyledStrings and UnicodePlots both export `annotate!`: in one
# module, after both, it is neither). The helpers (`helpers.jl` and `common.jl`) are in a module of theirs, and each module of a test has them as constants.
const PACKAGE_TEST_HELPERS = Module(:PackageTestHelpers)
Base.include(PACKAGE_TEST_HELPERS, "../helpers.jl")
Base.include(PACKAGE_TEST_HELPERS, "common.jl")
const PACKAGE_TEST_HELPER_NAMES = Symbol[n for n in names(PACKAGE_TEST_HELPERS; all = true)
                                         if !startswith(string(n), "#") && !(n in (:eval, :include, nameof(PACKAGE_TEST_HELPERS))) &&
                                             isdefined(PACKAGE_TEST_HELPERS, n) && Base.binding_module(PACKAGE_TEST_HELPERS, n) === PACKAGE_TEST_HELPERS]

function include_package_test(name::AbstractString)
    m = Module(Symbol("PackageTest_", name))
    # (what the tests have from `runtests.jl`, as `Main` has it: the standard libraries that they use, which do not have names in common)
    Core.eval(m, :(using Test, Random, Printf, LinearAlgebra, Libdl, Future, Serialization, Dates, SparseArrays, Base64, CRC32c, Logging, Statistics))
    Core.eval(m, :(using SHA, UUIDs, Sockets, Unicode, TOML, Markdown, Mmap))
    Core.eval(m, :(using StaticRuntime))
    for n in PACKAGE_TEST_HELPER_NAMES
        Core.eval(m, :(const $n = $(getfield(PACKAGE_TEST_HELPERS, n))))
    end
    PACKAGE_TEST_HELPERS.reset_registrations!() # (what the files before registered is not what this one is compiled with: the tests of a package do not depend on those of another)
    isempty(get(ENV, "TEST_PROGRESS", "")) || (println(stderr, "TEST_PROGRESS ", name, ".jl (", length(StaticRuntime.REGISTRY.show), " registered types, ", length(StaticRuntime.REGISTRY.returns) + length(StaticRuntime.REGISTRY.fields), " assumptions)"); flush(stderr))
    t0 = time()
    Base.include(m, "$name.jl")
    push!(FILE_TIMES, "$name.jl" => time() - t0)
    return nothing
end

# Each file has testsets of its own, which print their summary when the file is done (as the groups of the Core tests do), and a file that fails does not keep those after it from running
const FAILED_FILES = String[]
for name in ALL
    any(s -> occursin(s, name) || occursin(name, s), selected) || continue
    try
        include_package_test(name)
    catch e
        e isa Test.TestSetException || rethrow()
        push!(FAILED_FILES, name)
    end
end

# End of Package tests
isempty(FAILED_FILES) || error("Package tests failed in: ", join(FAILED_FILES, ", "))
