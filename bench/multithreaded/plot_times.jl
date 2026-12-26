# The times of C, of the static executable (without and with `optimize`), of Julia and of JuliaC, for each of the kernels of simulations
# (the group `science` of `kernels.jl`), by the number of threads, from the table of reference results in `bench/README.md` (so the
# figure is made again from the table when it is). The time is that of all the threads (the time of the run multiplied by their number: the
# seconds of work), so that a kernel that scales perfectly is a horizontal line, and one that scales less is a line that goes up:
#
#     julia +1.14 --project=bench/multithreaded bench/multithreaded/plot_times.jl    # writes bench/multithreaded/times.png and times.svg
#
# The axis is logarithmic, and each kernel has its own (so that the same ratio is the same distance everywhere, and a kernel is not
# squeezed by one that takes longer). The environment of this folder has CairoMakie.
using CairoMakie

const README = joinpath(@__DIR__, "..", "README.md")
# The README shows the PNG: GitHub does not render the SVG of Cairo (the text of it is a few hundred shapes of glyphs that the text refers to: the file page says "Unable to render code block", and the image of
# the README is a question mark), though a browser does when it is opened by itself. The SVG is for those who want a vector figure.
const OUT_PNG = joinpath(@__DIR__, "times.png")
const OUT_SVG = joinpath(@__DIR__, "times.svg")

# the kernels that are plotted: those that are shaped like the codes of simulations (`SCIENCE_KERNELS` of `kernels.jl`); the others stress parts of the runtime, and have times that are too far apart to plot with them
const KERNELS = ["nbody", "heat", "ising", "cg", "mandelbrot", "lorenz", "md", "psort", "monte_carlo"]

const SURFACE, TEXT, MUTED, GRID = "#ffffff", "#191919", "#666666", "#e6e6e6"
# Blue, and the three colors of the dots of the Julia logo: the green is lighter and the red darker than the logo's (#389826 and
const BLUE, GREEN, PURPLE, RED = "#257de0", "#4aa832", "#9558b2", "#A2142F"

# the columns of the table of reference results, after `Threads` and `Kernel`
const COLUMNS = (:c, :static, :opt, :julia, :juliac)

# The kernels of the table of reference results, in its order, and for each the times by number of threads
function read_table(path)
    lines = readlines(path)
    start = findfirst(l -> startswith(l, "| Threads | Kernel | C (s) | static (s) | static+opt (s)"), lines)
    start === nothing && error("the table of reference results is not in $path")
    times = Dict{String, Dict{Int, NamedTuple}}()
    for line in lines[start + 2:end]
        startswith(line, "|") || break
        cells = strip.(split(strip(line, ['|', ' ']), '|'))
        cells = replace.(cells, '*' => "", '`' => "")
        threads, kernel = parse(Int, cells[1]), cells[2]
        get!(Dict{Int, NamedTuple}, times, kernel)[threads] = NamedTuple{COLUMNS}(Tuple(parse.(Float64, cells[3:7])))
    end
    return times
end

# The round numbers (1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6 and 8, times a power of ten) in the range of an axis, for its ticks
function round_ticks(lo, hi)
    candidates = [m * 10.0^k for k in floor(Int, log10(lo)) - 1:ceil(Int, log10(hi)), m in (1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8)]
    return sort!([y for y in vec(candidates) if lo <= y <= hi])
end

function plot_times(kernels, times)
    # The static executable is under the others (a thin line: the line of `static+opt`, which is thicker and dashed, is over it, so that both are seen where they are the
    # same), and Julia is under JuliaC (which are often the same time). The bold lines have circles and the light ones diamonds: C, static and static+opt are compiled,
    # and Julia and JuliaC are made by Julia itself. The marks of `static+opt` are hollow.
    series = [
        (label = "C", column = :c, color = BLUE, marker = :circle, linewidth = 2, markersize = 10, linestyle = :dash, hollow = false),
        (label = "static", column = :static, color = RED, marker = :hexagon, linewidth = 2, markersize = 10, linestyle = :dash, hollow = false),
        (label = "static+opt", column = :opt, color = RED, marker = :hexagon, linewidth = 2, markersize = 10, linestyle = :dot, hollow = false),
        (label = "Julia", column = :julia, color = GREEN, marker = :diamond, linewidth = 2, markersize = 10, linestyle = :solid, hollow = true),
        (label = "JuliaC", column = :juliac, color = GREEN, marker = :diamond, linewidth = 2, markersize = 10, linestyle = :dot, hollow = false),
    ]
    # (the legend is in the order of the table)
    legend_order = [1, 2, 3, 4, 5]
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
    times = read_table(README)
    fig = plot_times(KERNELS, times)
    save(OUT_PNG, fig; px_per_unit = 2)
    save(OUT_SVG, fig)
    println("wrote ", normpath(OUT_PNG), " and ", normpath(OUT_SVG), " (", length(KERNELS), " kernels)")
end

main()
