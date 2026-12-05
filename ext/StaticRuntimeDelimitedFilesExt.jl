# `readdlm` with the type of the elements given, in a program. Julia's parser decides the type of the array when it runs,
# and works with the keywords as a `Dict` of values of any type; this reads the same format, for a type that is known.
# (`writedlm` compiles as it is.)

module StaticRuntimeDelimitedFilesExt

using StaticRuntime: @device_override
using DelimitedFiles: DelimitedFiles

# the lines that have something in them, from the line after the first `skipstart`
function rows(text::String, skipstart::Int)
    lines = SubString{String}[]
    for (number, line) in enumerate(eachsplit(text, '\n'))
        line = chomp_return(line)
        number > skipstart && !isempty(line) && push!(lines, line)
    end
    return lines
end
chomp_return(line::SubString{String}) = endswith(line, '\r') ? chop(line) : line

# the fields of a line: separated by `delim`, or by any amount of space where there is none
fields(line, delim::Char) = split(line, delim)
fields(line, ::Nothing) = split(line)

parse_field(::Type{T}, field) where {T<:Number} = parse(T, field)
parse_field(::Type{String}, field) = String(field)
parse_field(::Type{T}, field) where {T<:SubString} = SubString(String(field))

function read_matrix(::Type{T}, text::String, delim, skipstart::Int) where {T}
    isconcretetype(T) || error("`readdlm` needs a concrete element type in a program")
    occursin('"', text) && error("`readdlm` does not read quoted fields in a program")
    table = [fields(line, delim) for line in rows(text, skipstart)]
    isempty(table) && throw(ArgumentError("number of rows in dims must be > 0, got 0"))
    columns = maximum(length, table)
    result = Matrix{T}(undef, length(table), columns)
    for (i, row) in enumerate(table), j in 1:columns
        field = j <= length(row) ? row[j] : SubString("")
        isempty(field) && T <: Number && error(string("file entry \"\" at row ", i, " column ", j, " cannot be converted to ", T))
        result[i, j] = parse_field(T, field)
    end
    return result
end

contents(input::AbstractString) = read(input, String)
contents(input::IO) = read(input, String)

@device_override DelimitedFiles.readdlm(input, T::Type; skipstart::Int = 0) =
    read_matrix(T, contents(input), nothing, skipstart)
@device_override DelimitedFiles.readdlm(input, dlm::AbstractChar, T::Type; skipstart::Int = 0) =
    read_matrix(T, contents(input), Char(dlm), skipstart)

end
