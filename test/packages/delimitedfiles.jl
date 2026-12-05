# DelimitedFiles: `writedlm`, and `readdlm` with the type of the elements (`ext/StaticRuntimeDelimitedFilesExt.jl`)

using DelimitedFiles

function dlm_write()
    io = IOBuffer()
    writedlm(io, [opaque(1) 2; 3 4])
    writedlm(io, [1.5 2.5], ',')
    writedlm(io, ["a", "b"])
    print(String(take!(io)))
    return 0
end

function dlm_read_numbers()
    path = joinpath(mktempdir(), "a.txt")
    write(path, "x y z\n1 2 3\r\n\n 4   5 6\n")
    a = readdlm(path, Int; skipstart = opaque(1))
    b = readdlm(IOBuffer("1.5, 2\n3,4.5\n"), ',', Float64)
    println(a, " ", b)
    return sum(a) + size(a, 1)
end

function dlm_read_strings_and_errors()
    println(readdlm(IOBuffer(opaque("alpha 1\nbeta\n")), String))
    n = 0
    for bad in (opaque("1 2\n3\n"), opaque("1 x\n"), opaque(""))
        try
            readdlm(IOBuffer(bad), Int)
        catch
            n += 1
        end
    end
    return n
end

@testset "DelimitedFiles" begin
    check_cases([dlm_write, dlm_read_numbers, dlm_read_strings_and_errors])
end
