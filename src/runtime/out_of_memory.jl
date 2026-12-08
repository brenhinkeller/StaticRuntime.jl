# What a program says and does when the system has no memory for it: the message on the standard error (after what the program wrote), and `exit(1)`.
# It is included in the modules that are compiled apart (`Heap` and `Loader`), each of which is its own module in the program, and so has a function of its own.

@noinline function out_of_memory()
    msg = c"Out of memory error"
    nl = c"\n"
    GC.@preserve msg nl begin
        fflush() # (what the program wrote is out before the message)
        fwrite(Int32(2), msg, strlen(msg)) # (to the standard error)
        fwrite(Int32(2), nl, 1)
    end
    StaticTools.exit(1) # (`Union{}`: the code that follows a call of this is not made)
end
