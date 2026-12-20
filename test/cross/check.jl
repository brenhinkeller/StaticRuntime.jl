# Runs the programs that `test/cross/matrix/matrix.jl` made, on the machine that they are for, and compares what they do with what the native programs did: `julia test/cross/check.jl <outdir>`.
# It needs only Julia (the standard library): no StaticRuntime. Exits with a status that is not 0 if a program does something else.
# (`check_programs(dir; node)` is also used by `test/cross/matrix/run.jl`, which says in its summary which programs did not and what they did: `node` is the command that runs Node.js 24 or later, for the programs for WebAssembly.)

# what a program does: what it prints to its standard output and to its standard error, and its exit status (also used by the tests, and by `test/cross/matrix/run.jl`)
function run_program(command::Cmd)
    out, err = tempname(), tempname()
    p = run(ignorestatus(pipeline(command; stdout = out, stderr = err)))
    return (read(out, String), read(err, String), p.exitcode)
end

# the programs of a directory that did not do what the native ones did: each is `(; name, got, want)`, where `got` and `want` are what it did and what it should have done (see `run_program`)
function check_programs(outdir::AbstractString; node = Cmd([get(ENV, "NODE", "node")]), skip = ())
    failures = NamedTuple[]
    for name in sort(readdir(outdir))
        name in skip && (println("skipped ", name); continue)
        dir = joinpath(outdir, name)
        # (a program for WebAssembly is `exe.wasm`, with the host `exe.mjs` that runs it with Node.js 24 or later: `NODE` is the path of `node`)
        # (a cosmopolitan executable, `exe.com`, is a shell script that the shell runs where the system would not, and the program that Windows runs: `StaticCompiler.ape_command`)
        command = isfile(joinpath(dir, "exe")) ? `$(joinpath(dir, "exe"))` : isfile(joinpath(dir, "exe.exe")) ? `$(joinpath(dir, "exe.exe"))` : isfile(joinpath(dir, "exe.mjs")) ? `$node $(joinpath(dir, "exe.mjs"))` :
                  isfile(joinpath(dir, "exe.com")) ? (Sys.iswindows() ? `$(joinpath(dir, "exe.com"))` : `/bin/sh $(joinpath(dir, "exe.com"))`) : continue
        # (an artifact that was downloaded has lost the permission to run, which a program made by a build has)
        # (a cosmopolitan executable needs it too: without it the script that starts it tries to extract its loader instead, and fails)
        for name in ("exe", "exe.com"); isfile(joinpath(dir, name)) && !Sys.iswindows() && chmod(joinpath(dir, name), 0o755); end
        got = run_program(command)
        # (what Windows says of the exit status of a cosmopolitan executable is the status in the second byte, as `wait` gives it (3 is 768): that is the status)
        if Sys.iswindows() && isfile(joinpath(dir, "exe.com")) && got[3] >= 256 && got[3] % 256 == 0
            got = (got[1], got[2], got[3] >> 8)
        end
        want = (read(joinpath(dir, "stdout"), String), read(joinpath(dir, "stderr"), String), parse(Int, read(joinpath(dir, "status"), String)))
        if got == want
            println("ok      ", name)
        else
            println("FAILED  ", name, "\n   got  ", repr(got), "\n   want ", repr(want))
            push!(failures, (; name, got, want))
        end
    end
    println(isempty(failures) ? "all programs did what the native ones did" : string(length(failures), " failed: ", join((f.name for f in failures), ", ")))
    return failures
end

check(outdir::AbstractString; kwargs...) = isempty(check_programs(outdir; kwargs...))

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 1 || error("usage: julia test/cross/check.jl <outdir>")
    check(ARGS[1]) || exit(1)
end
