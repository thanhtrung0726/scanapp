func checkMergeAndLocal() {
    typealias V = SIMD3<Float>
    func shaft(_ opposite: Bool, head: Bool) -> MeshData {
        var mesh = MeshData()
        for i in -25...25 {
            let angle = Float(i) * Float.pi / 45 + (opposite ? Float.pi : 0)
            let n = V(cos(angle), sin(angle), 0)
            for j in 0..<32 {
                mesh.vertices.append(n * 0.025 + V(0,0,Float(j) * 0.003))
                mesh.normals.append(n)
            }
        }
        if head {
            // Off-axis tab shared by both scans, only a small fraction of the surface.
            for i in 0..<14 {
                for j in 0..<10 {
                    mesh.vertices.append(V(0.003 + Float(i)*0.001,0.002 + Float(j)*0.001,0.101))
                    mesh.normals.append(V(0,0,1))
                }
            }
        }
        return mesh
    }
    let a = shaft(false, head: true), b = shaft(true, head: true)
    var pose = simd_float4x4(simd_quatf(angle: 2.39, axis: V(0,0,1)))
    pose.columns.3 = SIMD4<Float>(0.032, -0.040, 0.12, 1)
    func moved(_ p: V, _ matrix: simd_float4x4, _ w: Float = 1) -> V {
        let q = matrix * SIMD4<Float>(p,w)
        return V(q.x,q.y,q.z)
    }
    let source = MeshData(vertices: b.vertices.map { moved($0,pose) }, normals: b.normals.map { moved($0,pose,0) })
    let anchors = [V(0.003,0.002,0.101), V(0.016,0.011,0.101), V(0,0.025,0), V(0,-0.025,0)]
    let picks = anchors.map { moved($0,pose) }
    guard let seed = MeshAlignEngine.solveRigidFromPoints(src: picks, dst: anchors) else { fatalError("pick frame") }
    let guide = MergeGuide(seed: seed, halves: true, source: picks, target: anchors)
    let wrong = simd_float4x4(simd_quatf(angle: .pi, axis: V(0,0,1))) * seed
    precondition(!guide.accepts(wrong))
    let edge = [V.zero, V(0,0,0.05), V(0,0,0.08)]
    precondition(MeshAlignEngine.solveRigidFromPoints(src: edge, dst: edge) == nil)
    guard var result = MeshAlignEngine.alignPicked(source: source, target: a, guide: guide, exact: true),
          result.usable else { fatalError("low overlap pick") }
    for _ in 0..<3 {
        guard let fine = MeshAlignEngine.refineFineOnly(source: source, target: a,
                initTransform: result.transform, guide: result.guide) else { fatalError("fine") }
        precondition(fine.usable && (fine.anchorErrorMM ?? 100) < 0.6)
        result = fine
    }
    precondition(HalfCylinderMerge.align(source: shaft(true, head: false), target: shaft(false, head: false)) == nil)
    guard let automatic = HalfCylinderMerge.align(source: source, target: a) else { fatalError("asymmetric shaft") }
    let error = guide.errorMM(automatic.transform) ?? 100
    print("Half cylinder: anchor RMS \(error) mm, overlap \(automatic.inlierRatio)")
    precondition(error < 1 && automatic.inlierRatio < 0.50)
    let triangle = MeshData(vertices: [V(-1,-1,1),V(1,-1,1),V(0,1,1)], indices: [0,1,2])
    guard let raster = LocalRaster(triangle) else { fatalError("raster bounds") }
    for angle: Float in [0, .pi, 0.7] {
        let image = raster.render(width: 96, height: 128, rotation: simd_quatf(angle: angle, axis: V(0,1,0)),
                                  zoom: 1, pan: .zero)
        precondition(image?[(64*96+48)*4+3] == 255)
    }
    var bad = triangle
    bad.indices[2] = 12
    precondition(LocalRaster(bad) == nil)
    print("Local raster: front, back and angled projection OK")
}
checkMergeAndLocal()
