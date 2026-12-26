func checkQuality() {
    let gain = ScanQuality.scale(reference: 100, readings: [99.1,99,98.9])!
    precondition(abs(gain * 99 - 100) < 0.0001)
    precondition(ScanQuality.scale(reference: 100, readings: [95,101,100]) == nil)
    precondition(ScanQuality.scale(reference: 100, readings: [85,85,85]) == nil)
    precondition(ScanQuality.scale(reference: 100, readings: [100,.nan,100]) == nil)
    var raw: [Float] = [0.099,0,91, 0.198,.nan,92]
    let ws = DepthWorkspace()
    raw.withUnsafeMutableBytes { buf in
        let input = buf.baseAddress!
        let output = ws.corrected(input,width: 2,height: 2,row: 12,factor: gain)
            .assumingMemoryBound(to: Float.self)
        precondition(abs(output[0]-0.1) < 0.00001 && abs(output[3]-0.2) < 0.00001)
        precondition(output[1] == 0 && output[4].isNaN)
        precondition(ws.corrected(input,width: 2,height: 2,row: 12,factor: 1) == input)
    }
    precondition(raw[0] == 0.099 && raw[5] == 92)
    func span(_ input: [Float]) -> SIMD2<Int>? {
        input.withUnsafeBufferPointer { ScanQuality.span($0.baseAddress!, 2, 1, 0.25) }
    }
    precondition(span([0.25,0.25,0.25,0.25,0.25]) == SIMD2(-2,2))
    precondition(span([0.25,0.25,0.25,0.30,0.25]) == SIMD2(-2,0))
    precondition(span([0.25,0,0.25,0.25,0.25]) == SIMD2(0,2))
    precondition(span([0.25,0,0.25,0,0.25]) == nil)
    precondition(span([0,0.25,0.25,0.25,0]) == SIMD2(-1,1))

    let id = matrix_identity_float4x4
    func yaw(_ degrees: Int) -> simd_float4x4 {
        simd_float4x4(simd_quatf(angle: Float(degrees) * .pi/180,axis: SIMD3(0,1,0)))
    }
    var orbit = ScanOrbit()
    for i in 0...180 { precondition(!orbit.observe(yaw(i))) }
    for i in (0...179).reversed() { precondition(!orbit.observe(yaw(i))) }
    for i in 1...330 { precondition(!orbit.observe(yaw(-i))) }
    for i in 331...360 { _ = orbit.observe(yaw(-i)) }
    precondition(orbit.observe(id))
    var fit = id
    fit.columns.3.x = 0.003
    func accept(_ frame: Int, weak: Bool = false) -> simd_float4x4? {
        orbit.confirm(current: id, fit: fit, frame: frame, pivot: SIMD3(0,0,0.25),
                      rms: 0.0008, ratio: 0.7, count: 400, degenerate: weak)
    }
    precondition(accept(2,weak: true) == nil && accept(4) == nil)
    let adjusted = accept(6)!
    precondition(orbit.closed && adjusted.columns.3.x > 0 && adjusted.columns.3.x <= 0.00151)
    fit.columns.3.x = 0.01
    precondition(accept(8) == nil)
    print("Passed calibration, stride padding, step edges, full/reversed sweep, degeneracy, drift gates")
}

func checkFusion() {
    // Identical noise-free samples of a machined ripple. Report interior
    // residual separately from mesh density; neither predicts TrueDepth accuracy.
    let k: Float = 2 * .pi / 0.005
    var surface = MeshData()
    for j in -15...15 {
        for i in -30...30 {
            let x = Float(i)*0.0005, y = Float(j)*0.0005
            surface.vertices.append(SIMD3(x,y,0.00045*sin(x*k)))
            surface.normals.append(simd_normalize(SIMD3<Float>(-0.00045*k*cos(x*k),0,1)))
            if i > -30 && j > -15 {
                let b = Int32(surface.vertices.count-1)
                surface.indices += [b-62,b-61,b,b-62,b,b-1]
            }
        }
    }
    var counts = [Int]()
    for voxel: Float in [0.001,0.0008] {
        let model = MeshMergeEngine.fuseMeshes([(surface,matrix_identity_float4x4),
                                                (surface,matrix_identity_float4x4)], voxelSize: voxel)
        var sum: Float = 0
        var count = 0
        for p in model.vertices where abs(p.x) < 0.012 && abs(p.y) < 0.005 {
            let residual = p.z - 0.00045*sin(p.x*k)
            sum += residual * residual
            count += 1
        }
        precondition(count > 100 && !model.indices.isEmpty)
        let rms = sqrt(sum/Float(count))*1000
        precondition(rms.isFinite && rms < 0.5)
        print("Ripple fixture: \(voxel*1000) mm, \(count) interior vertices, Z RMS \(rms) mm")
        counts.append(count)
    }
    precondition(counts[1] > counts[0])
}
checkQuality()
checkFusion()
