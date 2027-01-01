# Makie (the latest release): a scene, and a figure with an axis and a plot, made before the program is compiled and prepared for it (`StaticRuntime.prepare!`), that the program reads and changes. The nodes of a plot are read
# and set through `StaticRuntime.typed_node` and `StaticRuntime.typed_input` (see the manual, "Makie").
using Makie
const MK_CP = Makie.ComputePipeline

const MK_SCENE = Scene(size = (200, 100))
StaticRuntime.prepare!(MK_SCENE)

function mk_scenes(s, found = Any[])
    s in found || push!(found, s)
    foreach(c -> mk_scenes(c, found), s.children)
    return found
end
const MK_FIG = Figure(size = (300, 200))
const MK_AX = Axis(MK_FIG[1, 1])
const MK_PLOT = lines!(MK_AX, 1:10, Float64.(1:10) .^ 2)
for s in mk_scenes(MK_FIG.scene)
    StaticRuntime.prepare!(s)
    foreach(p -> StaticRuntime.prepare!(p.attributes), s.plots)
end
const MK_POSITIONS = StaticRuntime.typed_node(MK_PLOT.attributes, :positions)
const MK_YS = StaticRuntime.typed_input(MK_PLOT.attributes, :arg2)
const MK_LINEWIDTH = StaticRuntime.typed_node(MK_PLOT.attributes, :linewidth)
const MK_SET_LINEWIDTH = StaticRuntime.typed_input(MK_PLOT.attributes, :linewidth)

@testset "Makie" begin
    # (the cases change the scene: each sets what it reads, so that they are independent of each other)
    @testset "a scene" begin
        check_cases([
            "its size, after a resize"   => () -> (MK_SCENE.viewport[] = Rect2i(0, 0, 250 + opaque(0), 100); println(size(MK_SCENE)); 0),
            "update! of its graph"       => () -> (MK_CP.update!(MK_SCENE.compute, viewport = Rect2i(0, 0, 400 + opaque(0), 100)); println(Int((MK_SCENE.compute[:resolution][]::Vec2d)[1])); 0),
            "a property of its graph"    => () -> (MK_SCENE.compute.viewport = Rect2i(0, 0, 350 + opaque(0), 100); println(Int((MK_SCENE.compute[:resolution][]::Vec2d)[1])); 0),
            "the camera, after a resize" => () -> (MK_SCENE.viewport[] = Rect2i(0, 0, 300 + opaque(0), 100); println(round(Int, MK_SCENE.camera.pixel_space[][1, 1] * 1e5)); 0),
        ])
    end
    # (a program of its own: each graph of the figure is connected with the others)
    @testset "a plot in a figure" begin
        check_cases([
            "its positions"             => () -> (println(round(Int, Float64(MK_POSITIONS[][3][1])) + opaque(0)); 0), # (x, which the other cases do not change)
            "new data"                  => () -> (MK_YS[] = Float64[i * 10 + opaque(0) for i in 1:10]; println(MK_POSITIONS[][3]); 0),
            "new data twice"            => () -> (MK_YS[] = Float64[i * 10 + opaque(0) for i in 1:10]; a = MK_POSITIONS[][3][2]; MK_YS[] = Float64[i * 100 + opaque(0) for i in 1:10]; println(a + MK_POSITIONS[][3][2]); 0),
            "its linewidth"             => () -> (MK_SET_LINEWIDTH[] = 3.0 + opaque(0); println(MK_LINEWIDTH[]); 0),
        ])
    end
end

# CairoMakie: scenes drawn by the program to a PNG (`StaticRuntime.typed_drawing`, made before compiling). What the program writes is the same as what Julia writes (the case prints a checksum of the file), and that is the same as
# what CairoMakie draws itself.
using CairoMakie, CRC32c
const MK_DRAW_DIR = mktempdir()
const MK_LINES_SCENE = Scene(size = (200, 100), camera = campixel!)
lines!(MK_LINES_SCENE, Float64[10, 100, 190], Float64[90, 10, 80]; color = :red, linewidth = 3)
const MK_LINES_DRAWING = StaticRuntime.typed_drawing(MK_LINES_SCENE)
const MK_SCATTER_SCENE = Scene(size = (200, 100), camera = campixel!)
lines!(MK_SCATTER_SCENE, Float64[10, 100, 190], Float64[90, 10, 80]; color = :red, linewidth = 3)
scatter!(MK_SCATTER_SCENE, Float64[10, 100, 190], Float64[90, 10, 80]; color = :blue, markersize = 12)
const MK_SCATTER_DRAWING = StaticRuntime.typed_drawing(MK_SCATTER_SCENE)
# (a figure with an axis: its frame, ticks, grid and the text of its labels, which is drawn with the fonts of the figure)
const MK_DRAWN_FIG = Figure(size = (300, 200))
lines!(Axis(MK_DRAWN_FIG[1, 1]), 1:10, Float64.(1:10) .^ 2)
const MK_FIG_DRAWING = StaticRuntime.typed_drawing(MK_DRAWN_FIG)
# (images and heatmaps: a regular grid, an irregular one (each cell is drawn on its own), an interpolated one and an image, with a colormap)
const MK_GRID_DATA = Float64[sin(i / 2) * cos(j / 3) for i in 1:8, j in 1:5]
const MK_IMAGES_SCENE = Scene(size = (200, 100), camera = campixel!)
heatmap!(MK_IMAGES_SCENE, 5 .. 95, 55 .. 95, MK_GRID_DATA; colormap = :viridis, colorrange = (-0.5, 1.0))
heatmap!(MK_IMAGES_SCENE, Float64[105, 115, 145, 160, 170, 185, 190, 195, 199], Float64[55, 65, 75, 85, 90, 95], MK_GRID_DATA)
heatmap!(MK_IMAGES_SCENE, 5 .. 95, 5 .. 45, MK_GRID_DATA; interpolate = true)
image!(MK_IMAGES_SCENE, 105 .. 195, 5 .. 45, MK_GRID_DATA)
const MK_IMAGES_DRAWING = StaticRuntime.typed_drawing(MK_IMAGES_SCENE)
# (meshes of a 2D scene: a color, a color for each vertex, and numbers for each vertex that a colormap gives the colors of)
const MK_MESHES_SCENE = Scene(size = (200, 100), camera = campixel!)
mesh!(MK_MESHES_SCENE, Point2f[(5, 5), (60, 5), (30, 90)], [1 2 3]; color = :orange)
mesh!(MK_MESHES_SCENE, Point2f[(70, 5), (130, 5), (100, 90), (100, 5)], [1 2 3; 1 4 2]; color = [:red, :green, :blue, :yellow])
mesh!(MK_MESHES_SCENE, Point2f[(140, 5), (195, 5), (170, 90), (170, 5)], [1 2 3; 1 4 2]; color = [0.1, 0.5, 0.9, 0.3], colormap = :viridis)
const MK_MESHES_DRAWING = StaticRuntime.typed_drawing(MK_MESHES_SCENE)
# (the plots of an axis that are drawn as lines and as polygons, with text: two axes, so that each is a figure of a size that a program is made of)
const MK_PLOTS_FIG = Figure(size = (400, 200))
let ax = Axis(MK_PLOTS_FIG[1, 1]), xs = 1.0:5.0
    scatterlines!(ax, xs, xs .^ 2)
    barplot!(ax, xs, xs .+ 1; color = :orange)
    errorbars!(ax, xs, xs .^ 2, fill(0.5, 5))
    hlines!(ax, [3.0]); vlines!(ax, [2.5])
    text!(ax, 3.0, 10.0; text = "five bars")
    ax2 = Axis(MK_PLOTS_FIG[1, 2])
    poly!(ax2, [Point2f(0, 0), Point2f(1, 0), Point2f(0.5, 1)]; color = :green)
    stairs!(ax2, xs, xs .^ 2); hist!(ax2, [1.0, 2, 2, 3, 3, 3, 4, 4, 5]); contour!(ax2, 1:4, 1:4, Float64[i * j for i in 1:4, j in 1:4])
end
const MK_PLOTS_DRAWING = StaticRuntime.typed_drawing(MK_PLOTS_FIG)
mk_checksum(drawing, name) = (path = joinpath(MK_DRAW_DIR, name); drawing(path); crc32c(read(path)))
# (what CairoMakie writes for the scene, with the same settings as the drawing)
function mk_cairomakie_png(drawing, name)
    path = joinpath(MK_DRAW_DIR, name)
    screen = CairoMakie.Screen(drawing.scene, drawing.config, nothing, CairoMakie.IMAGE)
    CairoMakie.cairo_draw(screen, drawing.scene)
    CairoMakie.Cairo.write_to_png(screen.surface, path)
    return read(path)
end

# (what CairoMakie writes for the scene as an SVG: the counters that Cairo keeps of the images in a file, which are those of the
# process, and the checksum that the ids have as a suffix, which is of the text with them, are not compared)
mk_forget_screens!(scene) = (empty!(scene.current_screens); foreach(mk_forget_screens!, scene.children))
function mk_cairomakie_svg(drawing)
    io = IOBuffer()
    screen = CairoMakie.Screen(drawing.scene, drawing.config, io, CairoMakie.SVG)
    Makie.backend_show(screen, io, MIME("image/svg+xml"), drawing.scene)
    mk_forget_screens!(drawing.scene) # (`backend_show` keeps the screen in the scene and its children, which programs would then have as a constant)
    return String(take!(io))
end
mk_svg_normal(svg) = replace(svg, r"source-\d+" => "source", r"-[0-9a-f]{8}(?=[\"\)])" => "")

@testset "CairoMakie" begin
    @testset "the drawing is CairoMakie's" begin
        for (drawing, name) in ((MK_LINES_DRAWING, "lines"), (MK_SCATTER_DRAWING, "scatter"), (MK_IMAGES_DRAWING, "images"), (MK_MESHES_DRAWING, "meshes"), (MK_FIG_DRAWING, "figure"), (MK_PLOTS_DRAWING, "plots"))
            drawing(joinpath(MK_DRAW_DIR, name * "_typed.png"))
            @test read(joinpath(MK_DRAW_DIR, name * "_typed.png")) == mk_cairomakie_png(drawing, name * "_cairomakie.png")
        end
    end
    @testset "the drawing as an SVG is CairoMakie's" begin
        for (drawing, name) in ((MK_LINES_DRAWING, "lines"), (MK_SCATTER_DRAWING, "scatter"), (MK_IMAGES_DRAWING, "images"), (MK_MESHES_DRAWING, "meshes"), (MK_FIG_DRAWING, "figure"), (MK_PLOTS_DRAWING, "plots"))
            path = joinpath(MK_DRAW_DIR, name * "_typed.svg")
            drawing(path)
            @test mk_svg_normal(read(path, String)) == mk_svg_normal(mk_cairomakie_svg(drawing))
        end
    end
    check_cases([
        "lines in a scene"  => () -> (println(mk_checksum(MK_LINES_DRAWING, "lines.png")); 0),
        "lines and scatter" => () -> (println(mk_checksum(MK_SCATTER_DRAWING, "scatter.png")); 0),
        "heatmaps and an image" => () -> (println(mk_checksum(MK_IMAGES_DRAWING, "images.png")); 0),
        "meshes" => () -> (println(mk_checksum(MK_MESHES_DRAWING, "meshes.png")); 0),
    ])
    @testset "the glyph atlas is not in the program" begin
        exe = compile_main(() -> (MK_LINES_DRAWING(joinpath(tempdir(), "atlas_size.png")); 0))
        @test filesize(exe) < 10_000_000 # (the atlas alone is 8 MiB, and a figure was 15 MB with it)
    end
    @testset "a mesh in a 3D scene is refused when the drawing is made" begin
        scene3d = Scene(size = (200, 100), camera = cam3d!)
        mesh!(scene3d, Point3f[(0, 0, 0), (1, 0, 0), (0, 1, 1)], [1 2 3]; color = :orange)
        @test_throws "3D camera" StaticRuntime.typed_drawing(scene3d)
    end
    check_cases(["a figure with an axis" => () -> (println(mk_checksum(MK_FIG_DRAWING, "figure.png")); 0)]) # (a program of its own: it is large)
    check_cases(["a figure with plots of lines, bars, polygons and text" => () -> (println(mk_checksum(MK_PLOTS_DRAWING, "plots.png")); 0)])
    check_cases(["the same figure as an SVG" => () -> (println(mk_checksum(MK_PLOTS_DRAWING, "plots.svg")); 0)])
end
