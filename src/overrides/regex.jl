# Regex: PCRE2 (a library that the program calls, see `runtime/libraries.jl`) matches, and the pieces of Base that are
# for threads are one thing here.
#
# * The context of a match (and the stack of the JIT) is one for the program, made when it is first needed: Base keeps
#   one for each thread, in a global that is a `Vector`, with a lock for the one that adds to it
#   (`get_local_match_context`).
# * A `Regex` is compiled when it is first used (its `regex` field is null until then): the lock that Base takes for
#   that is not needed. (A `Regex` that was compiled in the process that compiles the program has the address of the
#   code of PCRE in it, which is not an address in the program: it is not copied, see `field_cut` in
#   `runtime/objects.jl`.)

# (with threads each has its own, as Base's: a match context holds the stack of the JIT, which a match uses while it runs; a thread only touches its own, so no lock)
struct MatchContext
    contexts::Memory{Ptr{Cvoid}} # (of each thread, made when it is first asked for)
    compiling::Memory{UInt} # (the lock word of the `Regex`es that are compiled: one at a time)
end
new_program_object(::Type{MatchContext}, c) = MatchContext(fill!(Memory{Ptr{Cvoid}}(undef, max(c.settings.nthreads, 1)), C_NULL), lock_words())
match_context() = per_program(MatchContext)

@override function Base.PCRE.get_local_match_context()
    contexts = match_context().contexts
    i = Threads.threadid()
    ctx = contexts[i]
    if ctx == C_NULL
        ctx = Base.PCRE.create_match_context()
        contexts[i] = ctx
    end
    return ctx
end

@override function Base.compile(regex::Regex)
    if regex.regex == C_NULL
        # (with threads, one at a time, and the code is given to the `Regex` when it is ready: another thread that matches with it must not find it while the JIT is still making it, which PCRE2 does not allow)
        with_lock_word(match_context().compiling) do
            if regex.regex == C_NULL
                code = Base.PCRE.compile(regex.pattern, regex.compile_options)
                Base.PCRE.jit_compile(code)
                regex.regex = code
            end
        end
    end
    return regex
end
