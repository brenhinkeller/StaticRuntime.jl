# Logging (`@warn`, `@info`, `@error`) without the logging machinery of Base.
#
# The macros of Julia look up the current logger (a scoped value, or the global logger, which has the sink that the user
# chose), ask it whether the message is to be shown (through `invokelatest`, as the logger can be defined later than the
# code), and give the message to it. None of that is a thing for a program that is compiled: the logger is not known,
# and it has to be the same for the whole program. So the logger here is one: messages of the level `Info` and above are
# written to the standard error as the default logger of Julia writes them to something that is not a terminal (`┌
# Warning: message`, the keywords as `│   key = value`, and the file and line); `@debug` messages are not written (as in
# Julia, without `JULIA_DEBUG`). The macros decide this when the program is compiled, so the code of the messages of a
# lower level is not in the binary. The prefixes are bold and colored where the standard error takes colors (`stream_has_color`), as the logger of a terminal has them. Not kept: `maxlog`, the `_module` and `group` of messages.

using Base.CoreLogging: AbstractLogger, LogLevel, Info, Warn, Error

"The logger of compiled programs: writes to the standard error."
struct StaticLogger <: AbstractLogger end

# whether `with_logger(NullLogger())`, or `global_logger(NullLogger())`, is in effect: no message is written (the one
# other logger that a program can have: it is the `Logging` of Base without the machinery that makes a logger of another
# kind work)
mutable struct LogState
    silent::Bool # (a `NullLogger` is the global logger)
end
LogState() = LogState(false)
log_state() = per_program(LogState)

# whether in `with_logger(NullLogger())`: a value of the scope, as the logger of Julia is, so a task has that of where it was made. (The `ScopedValue` that it is set in is an object of the program, with no default.)
struct Silenced end
silenced_value() = per_program(Base.ScopedValues.ScopedValue{Bool}, Silenced)
silenced() = something(Base.ScopedValues.get(silenced_value()), Some(false))

@device_override Base.CoreLogging.current_logger_for_env(level::LogLevel, group, _module) =
    level.level >= Info.level && !(silenced() || log_state().silent) ? StaticLogger() : nothing

@device_override function Base.CoreLogging.with_logger(f::Function, logger::Base.CoreLogging.NullLogger)
    value = silenced_value()
    return Base.ScopedValues.@with value => true f()
end
@device_override Base.CoreLogging.global_logger(logger::Base.CoreLogging.NullLogger) = (log_state().silent = true; logger)

# Any other logger would have no effect (the macros do not ask which logger there is), so that messages that it hides, or
# sends elsewhere, would be written: compiling warns, and the program stops if it comes to it.
@generated function unsupported_logger(::Type{L}) where {L}
    message = string("a logger of the type `", L, "` is not supported in standalone binaries, which have the default logger and `NullLogger`")
    compile_warning!((:logger, L), message * ": the program stops if it uses it")
    # (the compiler is not to know that this always throws: a program that uses such a logger on every path would not
    # have a type, and would be refused with an error that does not say why)
    return :(Base.compilerbarrier(:const, true) && error($message); nothing)
end
@device_override Base.CoreLogging.with_logger(f::Function, logger::AbstractLogger) = (unsupported_logger(typeof(logger)); f())
@device_override Base.CoreLogging.global_logger(logger::AbstractLogger) = (unsupported_logger(typeof(logger)); logger)

Base.CoreLogging.shouldlog(::StaticLogger, level, _module, group, id) = true
Base.CoreLogging.min_enabled_level(::StaticLogger) = Info

# the file of a message in the library of Julia is shown with the directory of the library of the machine that runs it
@device_override Base.fixup_stdlib_path(path::String) = path

level_label(level::LogLevel) = level >= Error ? "Error" : level >= Warn ? "Warning" : "Info"

function Base.CoreLogging.handle_message(::StaticLogger, level::LogLevel, msg, _module, group, id, file, line; kwargs...)
    return write_log(level, msg, file, line, kwargs)
end

# the color of the prefixes of a message, as the logger of Julia has them: `Info` cyan, `Warn` yellow, `Error` light red
log_color(level::LogLevel) = level >= Error ? "\e[91m" : level >= Warn ? "\e[33m" : "\e[36m"

# the prefix of a line: bold and in the color, where there is color
function print_prefix(io, color::Bool, level::LogLevel, text::String, label::String = "", after::String = "")
    color && print(io, "\e[1m", log_color(level))
    print(io, text, label, after)
    color && print(io, "\e[39m\e[22m")
    return nothing
end

function write_log(level::LogLevel, msg, file, line, kwargs)
    color = stream_has_color(Int32(2))
    print_prefix(STDERR, color, level, "┌ ", level_label(level), ": ")
    print(STDERR, msg, "\n")
    log_keywords(STDERR, values(kwargs), color, level)
    print_prefix(STDERR, color, level, "└ @ ")
    print(STDERR, file, ":", line, "\n")
    return nothing
end

# (Base's version has a `try` that reports an error of the logger with another message, which is a lot of code for
# nothing)
@device_override Base.CoreLogging.handle_message_nothrow(::StaticLogger, level::LogLevel, msg, _module, group, id, file, line; kwargs...) =
    write_log(level, msg, file, line, kwargs)

# `│   key = value` for each of the keywords, as code that is made for their names (the types of the values differ)
@generated function log_keywords(io, kw::NamedTuple{names}, color::Bool, level::LogLevel) where {names}
    body = Expr(:block)
    for (i, name) in enumerate(names)
        name === :maxlog && continue
        push!(body.args, :(print_prefix(io, color, level, "│")), :(print(io, "   ", $(QuoteNode(name)), " = ", getfield(kw, $i), "\n")))
    end
    push!(body.args, nothing)
    return body
end

# an error while making the message (the `catch` of the code of the macro): said, but not what it was
@device_override Base.CoreLogging.logging_error(::StaticLogger, level, _module, group, id, file, line, err, real::Bool = true) =
    print(STDERR, "┌ Error: Exception while generating log record\n└ @ ", file, ":", line, "\n")
