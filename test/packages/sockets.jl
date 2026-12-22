# Sockets: the address types (`IPv4`, `IPv6`): made from numbers and from text, written, compared; and the client side, `getaddrinfo` and `connect`, with a server in the process of the tests. (`listen` and
# `accept` are not supported.)

@testset "Sockets" begin
    check_cases([
        "IPv4 from numbers"        => () -> (a = IPv4(opaque(127), 0, 0, 1); println(a); Int(a.host % 1000)),
        "IPv4 from text"           => () -> (a = parse(IPv4, opaque("10.20.30.40")); Int(a.host % 1000)),
        "IPv4 comparison"          => () -> (a = IPv4(opaque(1), 2, 3, 4); b = IPv4(opaque(1), 2, 3, 5); Int(a < b) + 2 * Int(a == b)),
        "IPv6 from text"           => () -> (a = parse(IPv6, opaque("::1")); Int(a.host % 1000)),
        "IPv6 written"             => () -> (a = IPv6(UInt128(opaque(0x20010db8) << 96)); println(a); 0),
        "address as an integer"    => () -> Int(UInt32(IPv4(opaque(192), 168, 0, 1)) % 1000),
    ])
end

# the server is this process (the program is the client), on the port that is the program's argument
function sock_client(args::Vector{String})
    port = parse(Int, args[1])
    c = connect("127.0.0.1", port)
    println(c isa TCPSocket, " ", isopen(c))
    println(c, "hello ", 42)
    println(readline(c))
    write(c, "bytes\n")
    print(c, 3.5, "\n")
    println(readline(c; keep = true) == "bytes\n", " ", readline(c))
    write(c, "bye\n")
    println(read(c, UInt8), " ", String(read(c, 3)))
    println(String(read(c)), " ", eof(c))
    close(c); close(c)
    println(isopen(c))
    try
        write(c, "x")
    catch e
        println(e isa Base.IOError)
    end
    println(getaddrinfo("localhost"), " ", getaddrinfo("localhost", IPv4), " ", getalladdrinfo("localhost"))
    try
        connect(1) # (nothing listens there)
    catch e
        e isa Base.IOError && println(e.msg)
    end
    try
        getaddrinfo("no-such-host.invalid")
    catch e
        e isa Sockets.DNSError && println(e.host, " ", e.code)
    end
    return 0
end

# what the client prints, run by `command` with the port of the server appended
function sock_serve(command::Cmd)
    port, server = listenany(ip"127.0.0.1", 20000)
    task = @async begin
        c = accept(server)
        println(c, readline(c))
        a = readline(c)
        b = readline(c)
        print(c, a, "\n", b, "\n")
        readline(c)
        write(c, "Abcd and the rest")
        close(c)
    end
    output = read(`$command $(Int(port))`, String)
    wait(task)
    close(server)
    return output
end

@testset "Sockets: client" begin
    Sys.iswindows() && return
    exe = compile_executable(sock_client, (Vector{String},), mktempdir(), "sock_client")
    expected = """
    true true
    hello 42
    true 3.5
    65 bcd
     and the rest true
    false
    true
    $(getaddrinfo("localhost")) $(getaddrinfo("localhost", IPv4)) $(getalladdrinfo("localhost"))
    connect: connection refused (ECONNREFUSED)
    no-such-host.invalid -3008
    """
    @test sock_serve(`$exe`) == expected
end
