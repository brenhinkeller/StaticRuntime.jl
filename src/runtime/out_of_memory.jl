# What a program says and does when the system has no memory for it: the message on the standard error (after what the program wrote), and `exit(1)`.
# It is included in the modules that are compiled apart (`Heap` and `Loader`), each of which is its own module in the program, and so has a function of its own.

@noinline function out_of_memory()
    msg = c"Out of memory error"
    nl = c"\n"
    GC.@preserve msg nl begin
        fflush() # (what the program wrote is out before the message)
        # (`write` of the C library, not `fwrite` of a descriptor of StaticTools: that is `_write` on a Windows host, and this module is compiled once, on the host, for the programs for any system.
        # `write` is the name that all of them have, and it is what a program for WebAssembly is given by its host)
        n = UInt(strlen(msg))
        @symbolcall write(Int32(2)::Int32, pointer(msg)::Ptr{UInt8}, n::UInt)::Int # (to the standard error)
        @symbolcall write(Int32(2)::Int32, pointer(nl)::Ptr{UInt8}, UInt(1)::UInt)::Int
    end
    StaticTools.exit(1) # (`Union{}`: the code that follows a call of this is not made)
end
