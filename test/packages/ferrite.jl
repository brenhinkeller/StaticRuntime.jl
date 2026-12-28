# Ferrite.jl: finite elements (grids, interpolations and quadrature, the degrees of freedom of a grid, assembly into sparse matrices, boundary conditions and a solve).
using Ferrite

# (the grid, the interpolation and the values at the quadrature points of a mesh of `n` by `n` quadrilaterals)
function poisson_setup(n)
    grid = generate_grid(Quadrilateral, (n, n))
    ip = Lagrange{RefQuadrilateral, 1}()
    qr = QuadratureRule{RefQuadrilateral}(2)
    cellvalues = CellValues(qr, ip)
    dh = DofHandler(grid)
    add!(dh, :u, ip)
    close!(dh)
    return grid, cellvalues, dh
end

function assemble_element!(Ke, fe, cellvalues)
    fill!(Ke, 0.0)
    fill!(fe, 0.0)
    for q in 1:getnquadpoints(cellvalues)
        dΩ = getdetJdV(cellvalues, q)
        for i in 1:getnbasefunctions(cellvalues)
            δu = shape_value(cellvalues, q, i)
            ∇δu = shape_gradient(cellvalues, q, i)
            fe[i] += δu * dΩ
            for j in 1:getnbasefunctions(cellvalues)
                ∇u = shape_gradient(cellvalues, q, j)
                Ke[i, j] += (∇δu ⋅ ∇u) * dΩ
            end
        end
    end
    return Ke, fe
end

function assemble_global!(K, f, cellvalues, dh)
    nb = getnbasefunctions(cellvalues)
    Ke = zeros(nb, nb)
    fe = zeros(nb)
    assembler = start_assemble(K, f)
    for cell in CellIterator(dh)
        reinit!(cellvalues, cell)
        assemble_element!(Ke, fe, cellvalues)
        assemble!(assembler, celldofs(cell), Ke, fe)
    end
    return K, f
end

function poisson_solution(n)
    grid, cellvalues, dh = poisson_setup(n)
    K = allocate_matrix(dh)
    f = zeros(ndofs(dh))
    assemble_global!(K, f, cellvalues, dh)
    ch = ConstraintHandler(dh)
    add!(ch, Dirichlet(:u, union(getfacetset(grid, "left"), getfacetset(grid, "right"), getfacetset(grid, "top"), getfacetset(grid, "bottom")), x -> 0.0))
    close!(ch)
    apply!(K, f, ch)
    return K \ f, dh
end

# (a mesh of triangles, with the same problem)
function poisson_triangles(n)
    grid = generate_grid(Triangle, (n, n))
    ip = Lagrange{RefTriangle, 1}()
    cellvalues = CellValues(QuadratureRule{RefTriangle}(2), ip)
    dh = DofHandler(grid)
    add!(dh, :u, ip)
    close!(dh)
    K = allocate_matrix(dh)
    f = zeros(ndofs(dh))
    assemble_global!(K, f, cellvalues, dh)
    ch = ConstraintHandler(dh)
    add!(ch, Dirichlet(:u, union(getfacetset(grid, "left"), getfacetset(grid, "right")), x -> x[2]))
    close!(ch)
    apply!(K, f, ch)
    return K \ f
end

# (linear elasticity: a vector field, strains and stresses of tensors, and a traction on a boundary)
function elasticity_solution(n)
    grid = generate_grid(Quadrilateral, (n, n))
    ip = Lagrange{RefQuadrilateral, 1}()^2
    cellvalues = CellValues(QuadratureRule{RefQuadrilateral}(2), ip)
    facetvalues = FacetValues(FacetQuadratureRule{RefQuadrilateral}(2), ip)
    dh = DofHandler(grid)
    add!(dh, :u, ip)
    close!(dh)
    C = gradient(ε -> 2.0 * 0.5 * ε + 1.0 * tr(ε) * one(ε), zero(SymmetricTensor{2, 2}))
    K = allocate_matrix(dh)
    f = zeros(ndofs(dh))
    ke = zeros(8, 8)
    fe = zeros(8)
    assembler = start_assemble(K, f)
    for cell in CellIterator(dh)
        reinit!(cellvalues, cell)
        fill!(ke, 0.0)
        for q in 1:getnquadpoints(cellvalues)
            dΩ = getdetJdV(cellvalues, q)
            for i in 1:8
                ∇Nᵢ = shape_gradient(cellvalues, q, i)
                for j in 1:8
                    ∇ˢʸᵐNⱼ = shape_symmetric_gradient(cellvalues, q, j)
                    ke[i, j] += (∇Nᵢ ⊡ C ⊡ ∇ˢʸᵐNⱼ) * dΩ
                end
            end
        end
        assemble!(assembler, celldofs(cell), ke)
    end
    for facet in FacetIterator(dh, getfacetset(grid, "top"))
        reinit!(facetvalues, facet)
        fill!(fe, 0.0)
        for q in 1:getnquadpoints(facetvalues)
            dΓ = getdetJdV(facetvalues, q)
            for i in 1:8
                fe[i] += (shape_value(facetvalues, q, i) ⋅ Vec(0.0, 1.0)) * dΓ
            end
        end
        f[celldofs(facet)] .+= fe
    end
    ch = ConstraintHandler(dh)
    add!(ch, Dirichlet(:u, getfacetset(grid, "bottom"), x -> zero(Vec{2}), [1, 2]))
    close!(ch)
    apply!(K, f, ch)
    return K \ f
end

@testset "Ferrite.jl" begin
    @testset "Grids" begin
        check_cases([
            "generate_grid"         => () -> (g = generate_grid(Quadrilateral, (opaque(4), 4)); getncells(g) * 100 + getnnodes(g)),
            "triangles"             => () -> (g = generate_grid(Triangle, (opaque(3), 3)); getncells(g) * 100 + getnnodes(g)),
            "hexahedra"             => () -> (g = generate_grid(Hexahedron, (opaque(2), 2, 2)); getncells(g) * 100 + getnnodes(g)),
            "node coordinates"      => () -> (g = generate_grid(Quadrilateral, (opaque(2), 2)); sum(n -> sum(n.x), getnodes(g))),
            "facet sets"            => () -> (g = generate_grid(Quadrilateral, (opaque(4), 4)); length(getfacetset(g, "left")) * 10 + length(getfacetset(g, "right"))),
        ])
    end


    @testset "Tensors" begin
        check_cases([
            "Vec, dot, norm"        => () -> (a = Vec(1.0, opaque(2.0), 3.0); b = Vec(0.5, 1.5, 2.5); (a ⋅ b) + norm(a)),
            "Tensor, det, inv"      => () -> (A = Tensor{2, 2}((opaque(2.0), 1.0, 0.5, 3.0)); det(A) + sum(inv(A))),
            "symmetric tensor"      => () -> (S = SymmetricTensor{2, 3}((opaque(2.0), 1.0, 0.5, 3.0, 0.1, 1.0)); tr(S) + norm(dev(S))),
            "outer product"         => () -> (a = Vec(1.0, opaque(2.0)); sum(a ⊗ a)),
            "gradient (AD)"         => () -> (A = Tensor{2, 2}((opaque(2.0), 1.0, 0.5, 3.0)); sum(gradient(x -> x ⊡ x, A))),
            "fourth order tensor"   => () -> (C = gradient(ε -> 2.0 * ε + tr(ε) * one(ε), zero(SymmetricTensor{2, 2})); sum(C ⊡ SymmetricTensor{2, 2}((opaque(1.0), 0.5, 2.0)))),
        ])
    end

    @testset "Interpolations and quadrature" begin
        check_cases([
            "quadrature rule"       => () -> (qr = QuadratureRule{RefQuadrilateral}(opaque(2)); getnquadpoints(qr)),
            "weights"               => () -> sum(QuadratureRule{RefTriangle}(opaque(2)).weights),
            "interpolation values"  => () -> (ip = Lagrange{RefQuadrilateral, 1}(); sum(Ferrite.reference_shape_value(ip, Vec(0.3, opaque(0.2)), i) for i in 1:getnbasefunctions(ip))),
            "CellValues"            => () -> (cv = CellValues(QuadratureRule{RefQuadrilateral}(2), Lagrange{RefQuadrilateral, 1}()); getnbasefunctions(cv) * 10 + getnquadpoints(cv)),
        ])
    end

    @testset "Degrees of freedom" begin
        check_cases([
            "ndofs"                 => () -> ndofs(poisson_setup(opaque(4))[3]),
            "celldofs"              => () -> sum(celldofs(poisson_setup(opaque(3))[3], 4)),
        ])
    end

    @testset "Assembly and solve" begin
        check_cases([
            "element matrices"      => () -> (cv = poisson_setup(opaque(2))[2]; dh = poisson_setup(2)[3]; Ke = zeros(4, 4); fe = zeros(4); cell = first(CellIterator(dh)); reinit!(cv, cell); assemble_element!(Ke, fe, cv); sum(Ke) + sum(fe)),
            "global assembly"       => () -> ((_, cv, dh) = poisson_setup(opaque(4)); K = allocate_matrix(dh); f = zeros(ndofs(dh)); assemble_global!(K, f, cv, dh); sum(K) + sum(f)),
            "Poisson problem"       => () -> sum(poisson_solution(opaque(8))[1]),
            "Poisson, max and norm" => () -> (u = poisson_solution(opaque(8))[1]; maximum(u) * 1000 + norm(u)),
            "Poisson on triangles"  => () -> sum(poisson_triangles(opaque(6))),
        ]; exact = ("element matrices", "global assembly", "Poisson problem", "Poisson, max and norm", "Poisson on triangles")) # (checksums of the bits of the results)
        # (a program of three different Dirichlet conditions is not compiled yet, and each of these is compiled alone: a group of all of them
        # is tried first, and falls back to one program for each, which costs a minute more. See "A zip of an abstract type of more than three types" in `test/core/tuples.jl`.)
        check_cases([
            # (rounded: a solve differs in the last bits between platforms, which Windows shows)
            "elasticity"            => () -> (u = elasticity_solution(opaque(4)); round(sum(u) * 1.0e3 + maximum(u); digits = 8)),
        ])
    end
end
