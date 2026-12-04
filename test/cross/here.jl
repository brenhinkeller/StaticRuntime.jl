# Programs made for another system or architecture than the host's, and run here: they do what they do when made for the host. Every target that this machine can make and run is tried, and the targets that
# cannot are skipped one by one, with the reason in the log (`support.jl` says what a target needs, and fetches what it can: see `host.jl`). The programs are those of `programs.jl`, which the matrix of CI makes for
# every target of every kind of host (`matrix.jl`).

# (what a target of a system is, in the output of `file`)
file_arch(arch) = arch == "x86_64" ? r"x86[-_]64" : r"arm64|aarch64"

# the programs that are made for each target that can be made and run here: they print and exit as the ones made for the host do
@testset verbose=true "Programs for another target, run here" begin
    entry = (Int, Ptr{Ptr{UInt8}})
    tried = String[]
    for triple in CROSS_TARGETS
        runs_here(triple) || @info "Programs for $triple cannot be run here; testing compilation only"
        target, why = target_for(triple)
        if target === nothing
            @info "Cross-compilation to $triple is not run: $why"
            continue
        end
        push!(tried, triple)
        status = runs_here(triple) ? "" : "(not run)"
        @testset "$triple $status" begin
            worthwhile_names = setdiff(CrossPrograms.QUICK, runs_here(triple) ? () : ("decompositions",))
            worthwhile = [p for p in CrossPrograms.PROGRAMS if first(p) in worthwhile_names]
            for (name, f) in worthwhile
                @testset "$name" begin
                    main = StaticRuntime.make_main(f)
                    native = compile_executable(main, entry, mktempdir(), "native")
                    dir = mktempdir()
                    crossed = compile_executable(main, entry, dir, "exe"; target)
                    command = triple_system(triple) == "wasm" ? `$(node_command()) $(joinpath(dir, "exe.mjs"))` : `$crossed`
                    if runs_here(triple)
                        @test run_program(command) == run_program(`$native`)
                    else
                        @test isfile(crossed)
                    end
                    if triple_system(triple) != "wasm" && Sys.which("file") !== nothing
                        @test occursin(file_arch(triple_arch(triple)), read(`file $crossed`, String))
                    end
                end
            end
        end
    end
    @info "Cross-compilation attempted for: $(isempty(tried) ? "no target" : join(tried, ", "))"
end