# What a program says and does when the system has no memory for it: the message on the standard error (after what the program wrote), and `exit(1)`.
# It is included in the modules that are compiled apart (`Heap` and `Loader`), each of which is its own module in the program, and so has a function of its own.

@noinline function out_of_memory()
    msg = c"Out of memory error"
    nl = c"\n"
    GC.@preserve msg nl begin
        @symbolcall fflush(Ptr{UInt8}(0)::Ptr{UInt8})::Int32 # (what the program wrote is out before the message)
        n = @symbolcall strlen(pointer(msg)::Ptr{UInt8})::UInt
        @symbolcall write(Int32(2)::Int32, pointer(msg)::Ptr{UInt8}, n::UInt)::Int # (to the standard error)
        @symbolcall write(Int32(2)::Int32, pointer(nl)::Ptr{UInt8}, UInt(1)::UInt)::Int
    end
    @symbolcall exit(Int32(1)::Int32)::Int32
    return
end
