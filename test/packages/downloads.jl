# Downloads, of files of this machine (`file://`: the tests do not need a network)

using Downloads

function dl_file()
    dir = mktempdir()
    source = joinpath(dir, "source.txt")
    write(source, "hello\nworld\n")
    path = Downloads.download("file://" * source, joinpath(dir, "copy.txt"))
    print(read(path, String))
    return filesize(Downloads.download("file://" * source))
end

function dl_missing()
    target = joinpath(mktempdir(), "none.txt")
    try
        Downloads.download("file:///no/such/file", target)
    catch e
        println(e isa Downloads.RequestError, " ", isfile(target))
        return 1
    end
    return 0
end

@testset "Downloads" begin
    Sys.iswindows() || check_cases([dl_file, dl_missing]) # (a `file://` URL of a path of Windows is another thing)
end
