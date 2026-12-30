# Logging: `@info`, `@warn`, `@error` to the standard error, `NullLogger`, and what Julia writes for each (the line of the message, its keywords, the place that it is at).

const LOG_LINE = (@__LINE__) + 1
log_message(n::Int) = (n > 1 && @warn "big n" n; @info "info message" n x = 2.5 name = "abc"; @debug "hidden" n; n + 1)
log_interpolated(n::Int) = (@warn "number $n"; @error "bad" maxlog = 1; n + 1)

@testset "Logging" begin
    err = stderr_of(() -> log_message(Base.inferencebarrier(3)))
    lines = split(err, '\n')
    @test lines[1] == "┌ Warning: big n"
    @test lines[2] == "│   n = 3"
    @test startswith(lines[3], "└ @ ") && endswith(lines[3], "logging.jl:" * string(LOG_LINE))
    @test lines[4] == "┌ Info: info message"
    @test lines[5:7] == ["│   n = 3", "│   x = 2.5", "│   name = abc"]
    @test !occursin("hidden", err) # (`@debug` is off, as it is in Julia)
    # (not shown when the condition is not met)
    @test !occursin("big n", stderr_of(() -> log_message(Base.inferencebarrier(1))))
    # a message that is made when it is written, and `maxlog` (which is not kept: the message is written each time)
    err = stderr_of(() -> log_interpolated(Base.inferencebarrier(7)))
    @test occursin("┌ Warning: number 7\n", err) && occursin("┌ Error: bad\n", err) && !occursin("maxlog", err)
    # the program goes on, and gives the same result
    # (its messages are in the standard error, which was checked above and is not for the log of the tests)
    exe = compile_main(() -> log_message(Base.inferencebarrier(3)))
    @test parse(Int, readchomp(pipeline(`$exe`; stderr = devnull))) == 4
end

@testset "NullLogger" begin
    check_cases([
        "NullLogger"               => () -> (with_logger(NullLogger()) do; @warn "hidden"; end; 0),
    ])
end


# (any other logger would have no effect, so the program stops when it comes to one)
function log_other_logger()
    println("before")
    Base.CoreLogging.with_logger(Base.CoreLogging.SimpleLogger(STDERR, Base.CoreLogging.Warn)) do
        @info "hidden in Julia"
    end
    return 0
end
log_other_logger_main(argc::Int, argv::Ptr{Ptr{UInt8}}) = log_other_logger()

@testset "Other loggers" begin
    code, err = @test_logs (:warn, r"SimpleLogger.*not supported") match_mode = :any run_main_failing(log_other_logger_main)
    @test code != 0
    @test occursin("a logger of the type", err) && !occursin("hidden in Julia", err)
end
