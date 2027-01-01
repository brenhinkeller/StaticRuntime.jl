# What the benchmarks share to write their results into the tables of the pages (`singlethreaded/run.jl` and `multithreaded/run.jl`, with the word `update`; `multithreaded/plot_times.jl` reads the
# same table): the columns, in the order of the tables, and the rows. The numbers are written by the tools that made them and never by hand, so that a column can not be put in another one's place.

using Printf

# The columns of times of the tables, in their order, with how each is named in the header of a table and the color that it has there
const TIME_COLUMNS = (
    c = (name = "C", color = "#257de0"),
    copt = (name = "C+opt", color = "#257de0"),
    static = (name = "static", color = "#A2142F"),
    opt = (name = "static+opt", color = "#A2142F"),
    julia = (name = "Julia", color = "#4aa832"),
    juliac = (name = "JuliaC", color = "#4aa832"),
)

time_text(x::Real) = @sprintf("%.4g", x)

# the times of a row, in the order of `TIME_COLUMNS` (a `NamedTuple` with these names, whatever the order that it was made in), and the index of the least of them
function ordered_times(times::NamedTuple)
    keys(times) ⊆ keys(TIME_COLUMNS) && length(times) == length(TIME_COLUMNS) || error("the times of a row are of ", join(keys(TIME_COLUMNS), ", "), ", not ", join(keys(times), ", "))
    values = Float64[getfield(times, k) for k in keys(TIME_COLUMNS)]
    any(isnan, values) && error("a time of the row is missing (", join([k for (k, v) in zip(keys(TIME_COLUMNS), values) if isnan(v)], ", "), "), so it is not written to a table")
    return values
end

# A row of the table of `multithreaded/RESULTS.md`: the kernel and the threads, then the times, with the least in bold. Its beginning (what finds the row to replace) is `results_prefix`.
results_prefix(kernel, threads) = "| `$kernel` | $threads |"
function results_row(kernel, threads, times::NamedTuple)
    values = ordered_times(times)
    least = argmin(values)
    cells = [i == least ? "**$(time_text(v))**" : time_text(v) for (i, v) in enumerate(values)]
    return results_prefix(kernel, threads) * " " * join(cells, " | ") * " |"
end

# A row of the table of `README.md` for the single-threaded programs: the times (each in the color of its way), then the sizes of the files (kB of the C, of the static and of the executable of JuliaC, and MB of the
# bundle that JuliaC makes: the executable and the libraries of Julia that it needs)
readme_prefix(program) = "| `$program` | \$\\color"
function readme_row(program, times::NamedTuple, sizes::NamedTuple{(:c, :static, :juliac_exe, :juliac)})
    values = ordered_times(times)
    least = argmin(values)
    colored(color, text) = "\$\\color{$color}{$text}\$"
    cells = [colored(c.color, i == least ? "\\mathbf{$(time_text(v))}" : time_text(v)) for (i, (c, v)) in enumerate(zip(TIME_COLUMNS, values))]
    append!(cells, colored(TIME_COLUMNS[k === :juliac_exe ? :juliac : k].color, @sprintf("%.1f", getfield(sizes, k))) for k in (:c, :static, :juliac_exe, :juliac))
    return "| `$program` | " * join(cells, " | ") * " |"
end

# The names of the columns of times in the header of a table (`\text{C (s)}` in a color), in the order that they are in: they have to be those of `TIME_COLUMNS`, in that order
function header_columns(line::AbstractString)
    names = [m.captures[1] for m in eachmatch(r"\\text\{(.*?) \(s\)\}", line)]
    expected = [c.name for c in TIME_COLUMNS]
    names[1:min(end, length(expected))] == expected || error("the columns of the table are ", join(names, ", "), ", and not ", join(expected, ", "), " as the tools write them: the table or `TIME_COLUMNS` is not as the other is")
    return keys(TIME_COLUMNS)
end

# The rows that are to be replaced are in the page (each once): this is looked at before a measurement that takes long, and not after it
function check_rows(path::AbstractString, prefixes)
    lines = readlines(path)
    for prefix in prefixes
        found = count(l -> startswith(l, prefix), lines)
        found == 1 || error("the row that begins with `$prefix` is in $found places of $path, not one")
    end
    return nothing
end

# Replace the rows of a page that begin with each prefix by the row (each is found once)
function replace_rows!(path::AbstractString, rows::AbstractVector{<:Pair{<:AbstractString, <:AbstractString}})
    text = read(path, String)
    lines = split(text, '\n')
    for (prefix, row) in rows
        found = findall(l -> startswith(l, prefix), lines)
        length(found) == 1 || error("the row that begins with `$prefix` is in $(length(found)) places of $path, not one")
        lines[only(found)] = row
    end
    write(path, join(lines, "\n")) # (the page ends as it did: with a newline or without)
    return nothing
end
