# Cosmopolitan: a program that is one file for every system of an architecture (Linux, macOS, Windows, the BSDs), linked with the C library of cosmopolitan by the tools of `cosmocc` (`StaticCompiler.cosmocc_dir`: `COSMOCC`, or `cosmocc`
# on the PATH, or a lazy artifact that is downloaded here the first time). It is made for the host's architecture, and for x86-64 as well where an `llc` for it is (on an Apple Silicon Mac, the one that Rosetta runs: see `other_llc`);
# run here, it does what the program made for the host does. The file is run by the shell, which is how it starts where the system does not know the format. A system that cannot run the file is not tried.

# whether this machine can make and run it: Windows' tools of `cosmocc` are not known to work yet
const COSMOPOLITAN_HERE = !Sys.iswindows() && isdefined(StaticRuntime.StaticCompiler, :CosmopolitanToolchain)

@testset verbose=true "Programs for cosmopolitan, run here" begin
    if !COSMOPOLITAN_HERE
        @info "Cosmopolitan executables are not tried here: " * (Sys.iswindows() ? "the tools of `cosmocc` are not known to work on Windows" : "StaticCompiler has no `CosmopolitanToolchain` (it is older than the version that has)")
        @test true
    else
        entry = (Int, Ptr{Ptr{UInt8}})
        llc = Dict{String,Cmd}()
        arch = host_arch()
        archs = String[arch]
        if arch == "aarch64"
            x86 = other_llc("x86_64")
            x86 === nothing || (llc["x86_64"] = x86; push!(archs, "x86_64"))
        end
        spec = StaticRuntime.cosmopolitan_targets(; archs, llc)
        @info "Cosmopolitan: programs for $(join(archs, " and "))"
        # (the runners: as StaticCompiler says an executable is run, and the x86-64 code of a fat executable by Rosetta on a Mac, which is `arch -x86_64`)
        prefixes = Cmd[``]
        "x86_64" in archs && Sys.isapple() && rosetta() && push!(prefixes, `arch -x86_64`)
        runners = [exe -> Cmd([prefix.exec; StaticRuntime.StaticCompiler.ape_command(exe).exec]) for prefix in prefixes]
        # (the flags of `cosmocc`: the tiny libraries make a smaller program that does the same, and `-s` leaves out the symbols)
        @testset "-mtiny -s" begin
            main = StaticRuntime.make_main(CrossPrograms.PROGRAMS[1].second)
            tiny = compile_executable(main, entry, mktempdir(), "tiny"; target = StaticRuntime.cosmopolitan_targets(; archs, llc, flags = `-mtiny -s`))
            full = compile_executable(main, entry, mktempdir(), "full"; target = spec)
            @test filesize(tiny) < filesize(full)
            for runner in runners
                @test run_program(runner(tiny)) == run_program(runner(full))
            end
        end
        # (`small = true` is `-mtiny -s` of `cosmocc`: the tiny libraries, and no symbol table in the file. It is not the linker's own `-s`, which leaves `fixupobj` with nothing to read; and a mode that was chosen is kept)
        @testset "small = true" begin
            main = StaticRuntime.make_main(CrossPrograms.PROGRAMS[1].second)
            small = compile_executable(main, entry, mktempdir(), "small"; target = spec, small = true)
            full = compile_executable(main, entry, mktempdir(), "full"; target = spec)
            dashs = compile_executable(main, entry, mktempdir(), "dashs"; target = StaticRuntime.cosmopolitan_targets(; archs, llc, flags = `-mtiny -s`))
            @test filesize(small) < filesize(full)
            @test filesize(small) == filesize(dashs)
            for runner in runners
                @test run_program(runner(small)) == run_program(runner(full))
            end
        end
        # (what depends on the system that the program runs on, and has no file for it on the others: `/proc/meminfo` is Linux's)
        extra = ["system memory" => () -> (println(Sys.total_memory() > 0, " ", Sys.free_memory() > 0, " ", Sys.free_memory() <= Sys.total_memory()); 0)]
        for (name, f) in extra
            @testset "$name" begin
                main = StaticRuntime.make_main(f)
                native = compile_executable(main, entry, mktempdir(), "native")
                exe = compile_executable(main, entry, mktempdir(), "exe"; target = spec)
                for runner in runners
                    @test run_program(runner(exe)) == run_program(`$native`)
                end
            end
        end
        for (name, f) in CrossPrograms.PROGRAMS
            name in CrossPrograms.QUICK || continue
            @testset "$name" begin
                main = StaticRuntime.make_main(f)
                native = compile_executable(main, entry, mktempdir(), "native")
                dir = mktempdir()
                exe = compile_executable(main, entry, dir, "exe"; target = spec)
                @test exe == joinpath(dir, "exe.com")
                @test readdir(dir) == ["exe.com"]
                for runner in runners
                    @test run_program(runner(exe)) == run_program(`$native`)
                end
            end
        end
    end
end
