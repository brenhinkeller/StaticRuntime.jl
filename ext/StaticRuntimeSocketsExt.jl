# The client side of `Sockets` in a program: `getaddrinfo`, `connect`, and reading and writing the connection.
# Julia's sockets are libuv streams whose reads wait for the event loop; a program has neither, and one thread that
# can wait. So these are the sockets of the C library, which block. The type is Julia's `TCPSocket`, with the file
# descriptor as its `handle` and its `buffer` for what has been received and not yet read, so that code that names the
# type works. `listen` and `accept` are not here. macOS and Linux.

module StaticRuntimeSocketsExt

using StaticRuntime: @override, program_system, MacOS, Linux
using StaticTools: @symbolcall
using Sockets: Sockets, TCPSocket, IPAddr, IPv4, IPv6, InetAddr, DNSError

## What differs between the systems

af_inet6(::MacOS) = Int32(30)
af_inet6(::Linux) = Int32(10)
# (the C library of cosmopolitan has the numbers of the system that the program runs on for these, as symbols: `AF_INET6` is 30 on macOS, as it is there, and 10 on Linux)
af_inet6(::Linux{:cosmo}) = unsafe_load(cglobal(:AF_INET6, Int32))

# (`errno`s, and the names that libuv, so Julia, has for them)
error_name(::MacOS, code) = code == 61 ? "connection refused (ECONNREFUSED)" : code == 60 ? "connection timed out (ETIMEDOUT)" :
    code == 51 ? "network is unreachable (ENETUNREACH)" : code == 65 ? "host is unreachable (EHOSTUNREACH)" :
    code == 54 ? "connection reset by peer (ECONNRESET)" : code == 32 ? "broken pipe (EPIPE)" : Libc.strerror(code)
error_name(::Linux, code) = code == 111 ? "connection refused (ECONNREFUSED)" : code == 110 ? "connection timed out (ETIMEDOUT)" :
    code == 101 ? "network is unreachable (ENETUNREACH)" : code == 113 ? "host is unreachable (EHOSTUNREACH)" :
    code == 104 ? "connection reset by peer (ECONNRESET)" : code == 32 ? "broken pipe (EPIPE)" : Libc.strerror(code)

# `struct sockaddr` starts with the family: after its length on macOS, and in two bytes on Linux
function set_family!(::MacOS, address::Vector{UInt8}, family)
    address[1] = length(address) % UInt8
    address[2] = family % UInt8
end
set_family!(::Linux, address::Vector{UInt8}, family) = (address[1] = family % UInt8)

# the offset of `ai_addr` in `struct addrinfo` (it and `ai_canonname` are in the other order on Linux)
addrinfo_address(::MacOS) = 32
addrinfo_address(::Linux) = 24

# a write to a connection that the other end has closed must be an error, not the signal that ends the program
send_flags(::MacOS) = Int32(0)
send_flags(::Linux) = Int32(0x4000) # MSG_NOSIGNAL
send_flags(::Linux{:cosmo}) = unsafe_load(cglobal(:MSG_NOSIGNAL, Int32))
no_signal(::Linux, fd::Int32) = nothing
function no_signal(::MacOS, fd::Int32)
    on = Ref(Int32(1))
    GC.@preserve on begin
        @symbolcall setsockopt(fd::Int32, Int32(0xffff)::Int32, Int32(0x1022)::Int32,
                               Base.unsafe_convert(Ptr{Int32}, on)::Ptr{Int32}, UInt32(4)::UInt32)::Int32 # SO_NOSIGPIPE
    end
    return nothing
end

const AF_INET = Int32(2)
const SOCK_STREAM = Int32(1)
const EINTR = 4

io_error(what::String, code) = Base.IOError(string(what, ": ", error_name(program_system(), code)), -code)

## Addresses

# the `struct sockaddr_in` and `sockaddr_in6` of an address and port: both the port and the address are big-endian
function socket_address(family::Int32, host::Unsigned, port::UInt16, size::Int, offset::Int)
    address = zeros(UInt8, size)
    set_family!(program_system(), address, family)
    address[3] = (port >> 8) % UInt8
    address[4] = port % UInt8
    n = sizeof(host)
    for i in 1:n
        address[offset + i] = (host >> (8 * (n - i))) % UInt8
    end
    return address
end
socket_address(ip::IPv4, port::UInt16) = socket_address(AF_INET, ip.host, port, 16, 4)
socket_address(ip::IPv6, port::UInt16) = socket_address(af_inet6(program_system()), ip.host, port, 28, 8)
family(::IPv4) = AF_INET
family(::IPv6) = af_inet6(program_system())

function big_endian(::Type{T}, p::Ptr{UInt8}) where {T}
    x = zero(T)
    for i in 1:sizeof(T)
        x = (x << 8) | unsafe_load(p, i)
    end
    return x
end

@override function Sockets.getalladdrinfo(host::String)
    hints = zeros(UInt8, 48) # a `struct addrinfo` of which only the type of socket is set
    hints[9] = SOCK_STREAM % UInt8
    list = Ref{Ptr{UInt8}}(C_NULL)
    code = GC.@preserve host hints list begin
        @symbolcall getaddrinfo(pointer(host)::Ptr{UInt8}, Ptr{UInt8}(C_NULL)::Ptr{UInt8}, pointer(hints)::Ptr{UInt8},
                                Base.unsafe_convert(Ptr{Ptr{UInt8}}, list)::Ptr{Ptr{UInt8}})::Int32
    end
    # (the codes are the C library's, which differ from libuv's: that of a name that is not known is given as libuv's)
    code == 0 || throw(DNSError(host, code == (program_system() isa Linux ? -2 : 8) ? Int32(Base.UV_EAI_NONAME) : Int32(Base.UV_EAI_AGAIN)))
    addresses = IPAddr[]
    node = list[]
    while node != C_NULL
        kind = unsafe_load(Ptr{Int32}(node + 4))
        address = unsafe_load(Ptr{Ptr{UInt8}}(node + addrinfo_address(program_system())))
        if kind == AF_INET
            push!(addresses, IPv4(big_endian(UInt32, address + 4)))
        elseif kind == af_inet6(program_system())
            push!(addresses, IPv6(big_endian(UInt128, address + 8)))
        end
        node = unsafe_load(Ptr{Ptr{UInt8}}(node + 40))
    end
    @symbolcall freeaddrinfo(list[]::Ptr{UInt8})::Nothing
    return addresses
end

@override function Sockets.getaddrinfo(host::String, T::Type{<:IPAddr})
    for address in Sockets.getalladdrinfo(host)
        address isa T && return address
    end
    throw(DNSError(host, Int32(Base.UV_EAI_NONAME)))
end

# (the first, of either kind, as Julia has it)
@override function Sockets.getaddrinfo(host::AbstractString)
    addresses = Sockets.getalladdrinfo(String(host))
    isempty(addresses) && throw(DNSError(host, Int32(Base.UV_EAI_NONAME)))
    return addresses[1]::Union{IPv4, IPv6}
end

@override function Base.show(io::IO, err::DNSError)
    reason = err.code == Base.UV_EAI_NONAME ? "unknown node or service (EAI_NONAME)" : "temporary failure (EAI_AGAIN)"
    print(io, "DNSError: ", err.host, ", ", reason)
end

## The connection

descriptor(s::TCPSocket) = Int32(reinterpret(Int, s.handle))

# Julia's constructor tells libuv of the object: this one only makes it. (`new`, from outside of the type.)
@eval socket_object(fd::Int32) = $(Expr(:new, :TCPSocket, :(Ptr{Cvoid}(Int(fd))), :(Base.StatusOpen), :(PipeBuffer()),
                                        :(Base.ThreadSynchronizer()), nothing, nothing, :(ReentrantLock()),
                                        :(Base.DEFAULT_READ_BUFFER_SZ)))

function connect_to(ip::IPAddr, port::UInt16)
    fd = @symbolcall socket(family(ip)::Int32, SOCK_STREAM::Int32, Int32(0)::Int32)::Int32
    fd < 0 && throw(io_error("socket", Libc.errno()))
    no_signal(program_system(), fd)
    address = socket_address(ip, port)
    status = GC.@preserve address begin
        @symbolcall connect(fd::Int32, pointer(address)::Ptr{UInt8}, (length(address) % UInt32)::UInt32)::Int32
    end
    if status != 0
        code = Libc.errno()
        @symbolcall close(fd::Int32)::Int32
        throw(io_error("connect", code))
    end
    return finalizer(close, socket_object(fd))
end

@override Sockets.connect(ip::IPv4, port::Integer) = connect_to(ip, UInt16(port))
@override Sockets.connect(ip::IPv6, port::Integer) = connect_to(ip, UInt16(port))
@override Sockets.connect(host::AbstractString, port::Integer) = Sockets.connect(Sockets.getaddrinfo(String(host)), port)
@override Sockets.connect(port::Integer) = connect_to(Sockets.localhost, UInt16(port))
@override Sockets.connect(address::InetAddr) = Sockets.connect(address.host, address.port)

@override function Base.close(s::TCPSocket)
    s.status == Base.StatusClosed && return nothing
    @symbolcall close(descriptor(s)::Int32)::Int32
    s.status = Base.StatusClosed
    return nothing
end

## Reading

# wait for more of the connection and put it in the buffer; `false` if there will be no more
function receive!(s::TCPSocket)
    (s.status == Base.StatusClosed || s.status == Base.StatusEOF) && return false
    chunk = Vector{UInt8}(undef, 4096)
    while true
        n = GC.@preserve chunk begin
            @symbolcall recv(descriptor(s)::Int32, pointer(chunk)::Ptr{UInt8}, length(chunk)::Int, Int32(0)::Int32)::Int
        end
        if n > 0
            GC.@preserve chunk unsafe_write(s.buffer, pointer(chunk), UInt(n))
            return true
        elseif n == 0
            s.status = Base.StatusEOF
            return false
        end
        code = Libc.errno()
        code == EINTR || throw(io_error("read", code))
    end
end

@override Base.eof(s::TCPSocket) = bytesavailable(s.buffer) == 0 && !receive!(s)

@override function Base.read(s::TCPSocket, ::Type{UInt8})
    eof(s) && throw(EOFError())
    return read(s.buffer, UInt8)
end

@override function Base.unsafe_read(s::TCPSocket, p::Ptr{UInt8}, n::UInt)
    while n > 0
        eof(s) && throw(EOFError())
        k = min(n, UInt(bytesavailable(s.buffer)))
        unsafe_read(s.buffer, p, k)
        p += k
        n -= k
    end
    return nothing
end

@override Base.readavailable(s::TCPSocket) = (eof(s); take!(s.buffer))

@override function Base.read(s::TCPSocket)
    result = UInt8[]
    while !eof(s)
        append!(result, take!(s.buffer))
    end
    return result
end

@override function Base.readbytes!(s::TCPSocket, a::Vector{UInt8}, nb::Int)
    count = 0
    while count < nb && !eof(s)
        byte = read(s.buffer, UInt8)
        count += 1
        count > length(a) ? push!(a, byte) : (a[count] = byte)
    end
    return count
end

# (what `readline` and `readuntil` of a byte are made of)
@override function Base.copyuntil(out::IO, s::TCPSocket, c::UInt8; keep::Bool = false)
    while !eof(s)
        byte = read(s.buffer, UInt8)
        byte == c && (keep && write(out, byte); break)
        write(out, byte)
    end
    return out
end

## Writing

@override function Base.unsafe_write(s::TCPSocket, p::Ptr{UInt8}, n::UInt)
    s.status == Base.StatusClosed && throw(Base.IOError("stream is closed or unusable", 0))
    sent = 0
    while sent < n
        m = @symbolcall send(descriptor(s)::Int32, (p + sent)::Ptr{UInt8}, (n - sent)::UInt, send_flags(program_system())::Int32)::Int
        if m < 0
            code = Libc.errno()
            code == EINTR || throw(io_error("write", code))
        else
            sent += m
        end
    end
    return Int(n)
end

@override function Base.write(s::TCPSocket, byte::UInt8)
    one = Ref(byte)
    GC.@preserve one unsafe_write(s, Base.unsafe_convert(Ptr{UInt8}, one), UInt(1))
    return 1
end

@override Base.flush(s::TCPSocket) = nothing # (nothing is held back)

end
