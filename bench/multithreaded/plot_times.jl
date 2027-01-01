# The times of C (`-O2`, and with `-O2 -march=native -ffast-math`), of the static executable (without and with `optimize`), of Julia and of JuliaC, by the number of threads, as two figures:
# one for the kernels of the group `runtime` and one for those of the group `science` (see `kernels.jl`), from the tables of reference results in `RESULTS.md` (so the
# figures are made again from the tables when they are). The time is that of all the threads (the time of the run multiplied by their number: the
# seconds of work), so that a kernel that scales perfectly is a horizontal line, and one that scales less is a line that goes up:
#
#     julia +1.14 --project=bench/multithreaded bench/multithreaded/plot_times.jl    # writes runtime_times and science_times, as .png and .svg, in bench/multithreaded
#
# The axis is logarithmic, and each kernel has its own (so that the same ratio is the same distance everywhere, and a kernel is not
# squeezed by one that takes longer). The environment of this folder has CairoMakie.
using CairoMakie
include(joinpath(@__DIR__, "..", "tables.jl"))

const RESULTS = joinpath(@__DIR__, "RESULTS.md")
# The page of results shows the PNG: GitHub does not render the SVG of Cairo (the text of it is a few hundred shapes of glyphs that the text refers to: the file page says "Unable to render code block", and the image of
# the README is a question mark), though a browser does when it is opened by itself. The SVG is for those who want a vector figure.

# the two groups of kernels (`RUNTIME_KERNELS` and `SCIENCE_KERNELS` of `kernels.jl`), each a figure of its own
const GROUPS = (
    runtime = ["compute", "allocating", "many_tasks", "stream", "matmul", "pfib", "atomic", "locked", "channel"],
    science = ["nbody", "heat", "ising", "cg", "mandelbrot", "lorenz", "md", "psort", "monte_carlo"],
)

const SURFACE, TEXT, MUTED, GRID = "#ffffff", "#191919", "#666666", "#e6e6e6"
# Blue, and the three colors of the dots of the Julia logo: the green is lighter and the red darker than the logo's (#389826 and
const BLUE, GREEN, PURPLE, RED = "#257de0", "#4aa832", "#9558b2", "#A2142F"

# the columns of the table of reference results, after `Kernel` and `Threads`
const COLUMNS = keys(TIME_COLUMNS) # (the same names, in the same order, as the header of every table: `read_tables` checks it)

# The kernels of the tables of reference results (a row of a table is the kernel in backticks, the threads, and the six times), and for each the times by number of threads
function read_tables(path)
    times = Dict{String, Dict{Int, NamedTuple}}()
    headers = 0
    for line in readlines(path)
        # (the columns of a table are those that the tools write, in that order: the header says so, and a table that is not is not plotted)
        startswith(line, "| Kernel") && (header_columns(line); headers += 1)
        startswith(line, "| `") || continue
        cells = strip.(split(strip(line, ['|', ' ']), '|'))
        kernel, threads = strip(cells[1], '`'), parse(Int, cells[2])
        # (the best time of a row is in `**`)
        value(c) = parse(Float64, match(r"\d+\.?\d*(?:[eE][-+]?\d+)?", c).match)
        get!(Dict{Int, NamedTuple}, times, kernel)[threads] = NamedTuple{COLUMNS}(Tuple(value.(cells[3:8])))
    end
    isempty(times) && error("there are no tables of reference results in $path")
    headers == 0 && error("the tables of $path have no header")
    return times
end

# The round numbers (1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6 and 8, times a power of ten, fewer of them for a wide range) in the range of an axis, for its ticks
function round_ticks(lo, hi)
    # (fewer of them the wider the range is, so that the labels of a range of several decades do not overlap)
    span = hi / lo
    multiples = span > 30 ? (1,) : span > 6 ? (1, 3) : span > 2.5 ? (1, 2, 5) : (1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8)
    candidates = [m * 10.0^k for k in floor(Int, log10(lo)) - 1:ceil(Int, log10(hi)), m in multiples]
    return sort!([y for y in vec(candidates) if lo <= y <= hi])
end

function plot_times(kernels, times)
    # The static executable is under the others (a thin line: the line of `static+opt`, which is thicker and dashed, is over it, so that both are seen where they are the
    # same), and Julia is under JuliaC (which are often the same time). The bold lines have circles and the light ones diamonds: C, C+opt, static and static+opt are compiled,
    # and Julia and JuliaC are made by Julia itself. The marks of `static+opt` are hollow.
    series = [
        (label = "C", column = :c, color = BLUE, marker = :circle, linewidth = 2, markersize = 10, linestyle = :dash, hollow = false),
        (label = "C+opt", column = :copt, color = BLUE, marker = :circle, linewidth = 2, markersize = 10, linestyle = :dot, hollow = false),
        (label = "static", column = :static, color = RED, marker = :hexagon, linewidth = 2, markersize = 10, linestyle = :dash, hollow = false),
        (label = "static+opt", column = :opt, color = RED, marker = :hexagon, linewidth = 2, markersize = 10, linestyle = :dot, hollow = false),
        (label = "Julia", column = :julia, color = GREEN, marker = :diamond, linewidth = 2, markersize = 10, linestyle = :solid, hollow = true),
        (label = "JuliaC", column = :juliac, color = GREEN, marker = :diamond, linewidth = 2, markersize = 10, linestyle = :dot, hollow = false),
    ]
    # (the legend is in the order of the table)
    legend_order = collect(eachindex(series))
    # (the time of all the threads: the time of the run, and the number of threads that made it)
    work(t, n, s) = getproperty(t[n], s.column) * n

    ncols = 5
    nrows = cld(length(kernels) + 1, ncols) # (one more for the legend)
    fig = Figure(; size = (1400, 250 * nrows + 90), backgroundcolor = SURFACE, fonts = (; regular = "DejaVu Sans"))
    axes = Axis[]
    for (i, kernel) in enumerate(kernels)
        row, col = fldmod1(i, ncols)
        t = times[kernel]
        threads = sort!(collect(keys(t)))
        values = [work(t, n, s) for n in threads, s in series]
        lo, hi = minimum(values) / 1.15, maximum(values) * 1.15
        ticks = round_ticks(lo, hi)
        ax = Axis(fig[row, col]; title = kernel, titlealign = :left, titlesize = 13, titlecolor = TEXT, titlegap = 4,
                  yscale = log10, limits = (0.4, 8.6, lo, hi), xticks = [1, 2, 4, 6, 8], yticks = (ticks, [string(round(y; sigdigits = 2)) for y in ticks]),
                  backgroundcolor = SURFACE, xticklabelcolor = MUTED, yticklabelcolor = MUTED, xticklabelsize = 11, yticklabelsize = 11,
                  xgridvisible = false, ygridcolor = GRID, ygridwidth = 1, yminorgridvisible = false, xticksvisible = false, yticksvisible = false,
                  topspinevisible = false, rightspinevisible = false, leftspinevisible = false, bottomspinecolor = GRID)
        for s in series
            ys = [work(t, n, s) for n in threads]
            lines!(ax, threads, ys; color = s.color, linewidth = s.linewidth, linestyle = s.linestyle)
            scatter!(ax, threads, ys; color = s.hollow ? SURFACE : s.color, marker = s.marker, markersize = s.markersize,
                     strokecolor = s.hollow ? s.color : SURFACE, strokewidth = s.hollow ? 2 : 1.5)
        end
        push!(axes, ax)
    end
    # (the rows above the last one have no labels of the threads)
    for (i, ax) in enumerate(axes)
        i + ncols <= length(axes) && hidexdecorations!(ax; grid = false)
    end

    legend_row, legend_col = fldmod1(length(kernels) + 1, ncols)
    ordered = series[legend_order]
    Legend(fig[legend_row, legend_col],
           [[LineElement(; color = s.color, linewidth = s.linewidth, linestyle = s.linestyle),
            MarkerElement(; color = s.hollow ? SURFACE : s.color, marker = s.marker, markersize = s.markersize,
                          strokecolor = s.hollow ? s.color : SURFACE, strokewidth = s.hollow ? 2 : 0)] for s in ordered],
           [s.label for s in ordered]; framevisible = false, labelcolor = TEXT, labelsize = 12, halign = :left, valign = :center, patchsize = (28, 14),
           tellwidth = false, tellheight = false, backgroundcolor = SURFACE)
    Label(fig[nrows + 1, 1:ncols], "threads"; color = MUTED, fontsize = 12, tellwidth = false)
    Label(fig[1:nrows, 0], "Total core time [seconds × threads] (flat = perfect scaling)"; color = MUTED, fontsize = 12, rotation = pi / 2, tellheight = false)
    return fig
end

function main()
    times = read_tables(RESULTS)
    for (group, kernels) in pairs(GROUPS)
        fig = plot_times(kernels, times)
        png, svg = (joinpath(@__DIR__, "$(group)_times.$ext") for ext in ("png", "svg"))
        save(png, fig; px_per_unit = 2)
        save(svg, fig)
        println("wrote ", normpath(png), " and ", normpath(svg), " (", length(kernels), " kernels)")
    end
end

main()
