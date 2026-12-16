import Foundation
import SceneKit
import UIKit
import simd

struct MeshData {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [Int32] = []
}

struct TSDFSnapshot {
    let voxelSize: Float
    let origin: SIMD3<Float>
    let x0: Int, x1: Int
    let y0: Int, y1: Int
    let z0: Int, z1: Int
    let sdf: [Float]
    let weight: [UInt8]
}

final class TSDFMesher {
    let n = 256
    let voxelSize: Float = 0.0010 // 1.0 mm -> 25.6 cm cube
    let truncFront: Float = 0.0045 // 4.5 mm free-space carving in front
    let truncBack: Float = 0.0015  // 1.5 mm behind surface (< 2.0 mm open-gap rule)

    private var sdf: [Float]
    private var weight: [UInt8]
    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 256)
    private var maxB = SIMD3<Int>(repeating: 0)

    private static let cubeEdges: [(Int, Int)] = [
        (0, 1), (1, 3), (3, 2), (2, 0),
        (4, 5), (5, 7), (7, 6), (6, 4),
        (0, 4), (1, 5), (2, 6), (3, 7)
    ]

    private static let cornerOffsets: [SIMD3<Int>] = [
        SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0),
        SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(0, 1, 1), SIMD3(1, 1, 1)
    ]

    init() {
        let total = n * n * n
        sdf = [Float](repeating: 1.0, count: total)
        weight = [UInt8](repeating: 0, count: total)
    }

    func reset() {
        if initialized && minB.x <= maxB.x && minB.y <= maxB.y && minB.z <= maxB.z {
            let x0 = max(0, minB.x), x1 = min(n - 1, maxB.x)
            let y0 = max(0, minB.y), y1 = min(n - 1, maxB.y)
            let z0 = max(0, minB.z), z1 = min(n - 1, maxB.z)
            for z in z0...z1 {
                let zBase = z * n
                for y in y0...y1 {
                    let base = (zBase + y) * n
                    for x in x0...x1 {
                        sdf[base + x] = 1.0
                        weight[base + x] = 0
                    }
                }
            }
        }
        origin = SIMD3<Float>()
        initialized = false
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
    }

    func integrate(samples: [Sample], pose: simd_float4x4) {
        guard !samples.isEmpty else { return }

        if !initialized {
            var sum = SIMD3<Float>()
            for s in samples {
                let p4 = pose * SIMD4(s.p, 1)
                sum += SIMD3(p4.x, p4.y, p4.z)
            }
            let center = sum / Float(samples.count)
            origin = center - SIMD3<Float>(repeating: Float(n) * voxelSize * 0.5)
            initialized = true
        }

        let camPos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let invVoxel = 1.0 / voxelSize
        let n1 = n - 1
        let step: Float = 0.0008

        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let pWorld = SIMD3(p4.x, p4.y, p4.z)
            let delta = pWorld - camPos
            let len = simd_length(delta)
            guard len > 0.05 else { continue }
            let dir = delta / len

            let cosTheta = max(0.0, -simd_dot(s.n, simd_normalize(s.p)))
            let wAdd = max(Float(1.5), 10.0 * cosTheta * cosTheta)

            var d = -truncFront
            while d <= truncBack {
                let pt = pWorld + dir * d
                let gx = Int(floor((pt.x - origin.x) * invVoxel))
                let gy = Int(floor((pt.y - origin.y) * invVoxel))
                let gz = Int(floor((pt.z - origin.z) * invVoxel))

                if gx >= 1 && gx < n1 && gy >= 1 && gy < n1 && gz >= 1 && gz < n1 {
                    let tsdf = max(-1.0, min(1.0, -d / truncFront))
                    let idx = (gz << 16) | (gy << 8) | gx
                    let oldW = Float(weight[idx])
                    // Bảo vệ bề mặt đã hội tụ mịn khỏi tia quét xiên yếu ở lượt quét muộn
                    if oldW >= 120.0 && abs(sdf[idx]) < 0.40 && wAdd < 5.0 {
                        d += step
                        continue
                    }
                    let newW = min(240.0, oldW + wAdd)
                    sdf[idx] = (sdf[idx] * oldW + tsdf * wAdd) / newW
                    weight[idx] = UInt8(newW)

                    if gx < minB.x { minB.x = gx }
                    if gy < minB.y { minB.y = gy }
                    if gz < minB.z { minB.z = gz }
                    if gx > maxB.x { maxB.x = gx }
                    if gy > maxB.y { maxB.y = gy }
                    if gz > maxB.z { maxB.z = gz }
                }
                d += step
            }
        }
    }

    func makeSnapshot(downsample: Int = 1) -> TSDFSnapshot? {
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else {
            return nil
        }
        let ds = max(1, downsample)
        let x0 = max(0, minB.x - ds), x1 = min(n, maxB.x + 1 + ds)
        let y0 = max(0, minB.y - ds), y1 = min(n, maxB.y + 1 + ds)
        let z0 = max(0, minB.z - ds), z1 = min(n, maxB.z + 1 + ds)

        if ds == 1 {
            let sx = x1 - x0, sy = y1 - y0, sz = z1 - z0
            guard sx >= 4, sy >= 4, sz >= 4 else { return nil }

            let count = sx * sy * sz
            var subSdf = [Float](repeating: 1.0, count: count)
            var subWeight = [UInt8](repeating: 0, count: count)

            for z in z0..<z1 {
                let dzBase = (z - z0) * sy
                let szBase = z * n
                for y in y0..<y1 {
                    let dBase = (dzBase + (y - y0)) * sx
                    let sBase = (szBase + y) * n + x0
                    for dx in 0..<sx {
                        subSdf[dBase + dx] = sdf[sBase + dx]
                        subWeight[dBase + dx] = weight[sBase + dx]
                    }
                }
            }

            return TSDFSnapshot(
                voxelSize: voxelSize,
                origin: origin,
                x0: x0, x1: x1,
                y0: y0, y1: y1,
                z0: z0, z1: z1,
                sdf: subSdf,
                weight: subWeight
            )
        }

        let sx = (x1 - x0 + ds - 1) / ds
        let sy = (y1 - y0 + ds - 1) / ds
        let sz = (z1 - z0 + ds - 1) / ds
        guard sx >= 4, sy >= 4, sz >= 4 else { return nil }

        let count = sx * sy * sz
        var subSdf = [Float](repeating: 1.0, count: count)
        var subWeight = [UInt8](repeating: 0, count: count)

        for dz in 0..<sz {
            let gz0 = z0 + dz * ds
            let gz1 = min(n, gz0 + ds)
            for dy in 0..<sy {
                let gy0 = y0 + dy * ds
                let gy1 = min(n, gy0 + ds)
                let dRow = (dz * sy + dy) * sx
                for dx in 0..<sx {
                    let gx0 = x0 + dx * ds
                    let gx1 = min(n, gx0 + ds)
                    var wSum: Float = 0
                    var sSum: Float = 0
                    var hits: Float = 0
                    for gz in gz0..<gz1 {
                        let zOff = gz * n
                        for gy in gy0..<gy1 {
                            let yOff = (zOff + gy) * n
                            for gx in gx0..<gx1 {
                                let w = Float(weight[yOff + gx])
                                if w > 0 {
                                    wSum += w
                                    sSum += sdf[yOff + gx] * w
                                    hits += 1
                                }
                            }
                        }
                    }
                    if hits > 0 {
                        subSdf[dRow + dx] = sSum / wSum
                        subWeight[dRow + dx] = UInt8(min(255.0, wSum / hits))
                    }
                }
            }
        }

        let subOrigin = origin + SIMD3<Float>(Float(x0), Float(y0), Float(z0)) * voxelSize
        return TSDFSnapshot(
            voxelSize: voxelSize * Float(ds),
            origin: subOrigin,
            x0: 0, x1: sx,
            y0: 0, y1: sy,
            z0: 0, z1: sz,
            sdf: subSdf,
            weight: subWeight
        )
    }

    func extractMesh(minWeight: UInt8 = 12, smoothPasses: Int = 1, filterDust: Bool = false) -> MeshData {
        guard let snap = makeSnapshot() else { return MeshData() }
        return Self.extractMesh(from: snap, minWeight: minWeight, smoothPasses: smoothPasses, filterDust: filterDust)
    }

    static func extractMesh(from snap: TSDFSnapshot, minWeight: UInt8 = 12,
                            smoothPasses: Int = 1, filterDust: Bool = false) -> MeshData {
        let sx = snap.x1 - snap.x0
        let sy = snap.y1 - snap.y0
        let sz = snap.z1 - snap.z0
        let strideZ = sx * sy

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var cellMap: [Int: Int32] = [:]

        var cornerSdf = [Float](repeating: 0, count: 8)
        for z in 1..<(sz - 1) {
            for y in 1..<(sy - 1) {
                let rowBase = (z * sy + y) * sx
                for x in 1..<(sx - 1) {
                    var valid = true
                    var negCount = 0
                    for c in 0..<8 {
                        let o = cornerOffsets[c]
                        let ci = ((z + o.z) * sy + (y + o.y)) * sx + (x + o.x)
                        if snap.weight[ci] < minWeight { valid = false; break }
                        let val = snap.sdf[ci]
                        cornerSdf[c] = val
                        if val < 0 { negCount += 1 }
                    }
                    if !valid || negCount == 0 || negCount == 8 { continue }

                    var avg = SIMD3<Float>()
                    var hits: Float = 0
                    for (a, b) in cubeEdges {
                        let sa = cornerSdf[a], sb = cornerSdf[b]
                        if (sa < 0) != (sb < 0) {
                            let t = sa / (sa - sb)
                            let oa = cornerOffsets[a], ob = cornerOffsets[b]
                            let pa = SIMD3<Float>(Float(oa.x), Float(oa.y), Float(oa.z))
                            let pb = SIMD3<Float>(Float(ob.x), Float(ob.y), Float(ob.z))
                            avg += pa + (pb - pa) * t
                            hits += 1
                        }
                    }
                    guard hits > 0 else { continue }
                    let localPos = avg / hits
                    let gxGlobal = Float(snap.x0 + x)
                    let gyGlobal = Float(snap.y0 + y)
                    let gzGlobal = Float(snap.z0 + z)
                    let worldPos = snap.origin + (SIMD3<Float>(gxGlobal, gyGlobal, gzGlobal) + localPos) * snap.voxelSize

                    let idx = rowBase + x
                    let gx = snap.sdf[idx + 1] - snap.sdf[idx - 1]
                    let gy = snap.sdf[idx + sx] - snap.sdf[idx - sx]
                    let gz = snap.sdf[idx + strideZ] - snap.sdf[idx - strideZ]
                    let g = SIMD3<Float>(gx, gy, gz)
                    let nrm = simd_length(g) > 1e-6 ? simd_normalize(g) : SIMD3<Float>(0, 0, -1)

                    cellMap[idx] = Int32(vertices.count)
                    vertices.append(worldPos)
                    normals.append(nrm)
                }
            }
        }

        if vertices.isEmpty { return MeshData() }

        var indices: [Int32] = []
        let maxEdge = 2.15 * snap.voxelSize
        let maxEdge2 = maxEdge * maxEdge
        @inline(__always)
        func emitTri(_ i0: Int32, _ i1: Int32, _ i2: Int32) {
            let p0 = vertices[Int(i0)], p1 = vertices[Int(i1)], p2 = vertices[Int(i2)]
            if simd_length_squared(p1 - p0) <= maxEdge2 &&
               simd_length_squared(p2 - p1) <= maxEdge2 &&
               simd_length_squared(p0 - p2) <= maxEdge2 {
                indices.append(contentsOf: [i0, i1, i2])
            }
        }
        @inline(__always)
        func emitQuad(_ v0: Int32?, _ v1: Int32?, _ v2: Int32?, _ v3: Int32?, flipOrder: Bool) {
            guard let a = v0, let b = v1, let c = v2, let d = v3 else { return }
            if flipOrder {
                emitTri(a, c, b)
                emitTri(a, d, c)
            } else {
                emitTri(a, b, c)
                emitTri(a, c, d)
            }
        }

        for z in 1..<(sz - 1) {
            for y in 1..<(sy - 1) {
                let rowBase = (z * sy + y) * sx
                for x in 1..<(sx - 1) {
                    let idx = rowBase + x
                    let s0 = snap.sdf[idx]

                    // +X edge
                    let sx1 = snap.sdf[idx + 1]
                    if (s0 < 0) != (sx1 < 0) {
                        emitQuad(
                            cellMap[((z - 1) * sy + (y - 1)) * sx + x],
                            cellMap[((z - 1) * sy + y) * sx + x],
                            cellMap[(z * sy + y) * sx + x],
                            cellMap[(z * sy + (y - 1)) * sx + x],
                            flipOrder: s0 >= 0
                        )
                    }

                    // +Y edge
                    let sy1 = snap.sdf[idx + sx]
                    if (s0 < 0) != (sy1 < 0) {
                        emitQuad(
                            cellMap[((z - 1) * sy + y) * sx + (x - 1)],
                            cellMap[(z * sy + y) * sx + (x - 1)],
                            cellMap[(z * sy + y) * sx + x],
                            cellMap[((z - 1) * sy + y) * sx + x],
                            flipOrder: s0 >= 0
                        )
                    }

                    // +Z edge
                    let sz1 = snap.sdf[idx + strideZ]
                    if (s0 < 0) != (sz1 < 0) {
                        emitQuad(
                            cellMap[(z * sy + (y - 1)) * sx + (x - 1)],
                            cellMap[(z * sy + (y - 1)) * sx + x],
                            cellMap[(z * sy + y) * sx + x],
                            cellMap[(z * sy + y) * sx + (x - 1)],
                            flipOrder: s0 >= 0
                        )
                    }
                }
            }
        }

        if indices.isEmpty { return MeshData() }

        var mesh = MeshData(vertices: vertices, normals: normals, indices: indices)
        if filterDust {
            removeFloatingDust(&mesh)
            if mesh.indices.isEmpty { return MeshData() }
        }
        if smoothPasses >= 2 {
            smoothRidgePreserving(&mesh, passes: smoothPasses)
        } else if smoothPasses == 1 {
            smooth(&mesh, passes: 1)
        }
        return mesh
    }

    private static func removeFloatingDust(_ mesh: inout MeshData) {
        let vCount = mesh.vertices.count
        guard vCount > 0, !mesh.indices.isEmpty else { return }

        var parent = Array(0..<vCount)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r {
                parent[r] = parent[parent[r]]
                r = parent[r]
            }
            return r
        }
        @inline(__always)
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            unite(i0, i1)
            unite(i1, i2)
        }

        var compSize = [Int](repeating: 0, count: vCount)
        for i in 0..<vCount {
            compSize[find(i)] += 1
        }
        var largest = 0
        for c in compSize where c > largest { largest = c }
        let minKeep = max(40, min(250, largest / 50))

        var remap = [Int32](repeating: -1, count: vCount)
        var keptVerts: [SIMD3<Float>] = []
        var keptNorms: [SIMD3<Float>] = []
        keptVerts.reserveCapacity(vCount)
        keptNorms.reserveCapacity(vCount)

        for i in 0..<vCount {
            if compSize[find(i)] >= minKeep {
                remap[i] = Int32(keptVerts.count)
                keptVerts.append(mesh.vertices[i])
                keptNorms.append(mesh.normals[i])
            }
        }

        var keptIndices: [Int32] = []
        keptIndices.reserveCapacity(mesh.indices.count)
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let n0 = remap[Int(mesh.indices[k])]
            let n1 = remap[Int(mesh.indices[k + 1])]
            let n2 = remap[Int(mesh.indices[k + 2])]
            if n0 >= 0 && n1 >= 0 && n2 >= 0 {
                keptIndices.append(contentsOf: [n0, n1, n2])
            }
        }

        mesh.vertices = keptVerts
        mesh.normals = keptNorms
        mesh.indices = keptIndices
    }

    private static func recomputeNormals(_ mesh: inout MeshData) {
        let vCount = mesh.vertices.count
        var nSum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            let fn = simd_cross(mesh.vertices[i1] - mesh.vertices[i0], mesh.vertices[i2] - mesh.vertices[i0])
            nSum[i0] += fn
            nSum[i1] += fn
            nSum[i2] += fn
        }
        for i in 0..<vCount {
            let len = simd_length(nSum[i])
            if len > 1e-8 {
                mesh.normals[i] = nSum[i] / len
            }
        }
    }

    private static func ridgeTaubinStep(_ mesh: inout MeshData, factor: Float,
                                        sum: inout [SIMD3<Float>], wSum: inout [Float]) {
        let vCount = mesh.vertices.count
        for i in 0..<vCount { sum[i] = SIMD3<Float>(); wSum[i] = 0 }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            let p0 = mesh.vertices[i0], p1 = mesh.vertices[i1], p2 = mesh.vertices[i2]
            let n0 = mesh.normals[i0], n1 = mesh.normals[i1], n2 = mesh.normals[i2]

            let d01 = max(Float(0), simd_dot(n0, n1))
            let w01 = max(Float(0.08), d01 * d01 * d01)
            sum[i0] += p1 * w01; wSum[i0] += w01
            sum[i1] += p0 * w01; wSum[i1] += w01

            let d12 = max(Float(0), simd_dot(n1, n2))
            let w12 = max(Float(0.08), d12 * d12 * d12)
            sum[i1] += p2 * w12; wSum[i1] += w12
            sum[i2] += p1 * w12; wSum[i2] += w12

            let d20 = max(Float(0), simd_dot(n2, n0))
            let w20 = max(Float(0.08), d20 * d20 * d20)
            sum[i2] += p0 * w20; wSum[i2] += w20
            sum[i0] += p2 * w20; wSum[i0] += w20
        }
        for i in 0..<vCount where wSum[i] > 0 {
            let avg = sum[i] / wSum[i]
            mesh.vertices[i] += factor * (avg - mesh.vertices[i])
        }
    }

    private static func smoothRidgePreserving(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var wSum = [Float](repeating: 0, count: vCount)

        for _ in 0..<passes {
            recomputeNormals(&mesh)
            ridgeTaubinStep(&mesh, factor: 0.42, sum: &sum, wSum: &wSum)
            ridgeTaubinStep(&mesh, factor: -0.435, sum: &sum, wSum: &wSum)
        }
        recomputeNormals(&mesh)
    }

    private static func taubinStep(_ mesh: inout MeshData, factor: Float,
                                   sum: inout [SIMD3<Float>], cnt: inout [Float]) {
        let vCount = mesh.vertices.count
        for i in 0..<vCount { sum[i] = SIMD3<Float>(); cnt[i] = 0 }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            let p0 = mesh.vertices[i0], p1 = mesh.vertices[i1], p2 = mesh.vertices[i2]
            sum[i0] += p1 + p2; cnt[i0] += 2
            sum[i1] += p0 + p2; cnt[i1] += 2
            sum[i2] += p0 + p1; cnt[i2] += 2
        }
        for i in 0..<vCount where cnt[i] > 0 {
            let avg = sum[i] / cnt[i]
            mesh.vertices[i] += factor * (avg - mesh.vertices[i])
        }
    }

    private static func smooth(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var cnt = [Float](repeating: 0, count: vCount)

        for _ in 0..<passes {
            taubinStep(&mesh, factor: 0.40, sum: &sum, cnt: &cnt)
            taubinStep(&mesh, factor: -0.42, sum: &sum, cnt: &cnt)
        }

        recomputeNormals(&mesh)
    }

    static func makeSceneGeometry(_ mesh: MeshData,
                                  flip: (SIMD3<Float>) -> SIMD3<Float>,
                                  offset: SIMD3<Float> = SIMD3<Float>(),
                                  alpha: CGFloat = 1.0) -> SCNGeometry? {
        guard !mesh.indices.isEmpty else { return nil }
        let verts = mesh.vertices.map { let p = flip($0) + offset; return SCNVector3(p.x, p.y, p.z) }
        let norms = mesh.normals.map { let n = flip($0); return SCNVector3(n.x, n.y, n.z) }
        let vSrc = SCNGeometrySource(vertices: verts)
        let nSrc = SCNGeometrySource(normals: norms)
        let el = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)

        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: [el])
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: alpha)
        mat.roughness.contents = 0.40
        mat.metalness.contents = 0.0
        mat.isDoubleSided = true
        geom.materials = [mat]
        return geom
    }

    static func encodeSTL(_ mesh: MeshData) -> Data {
        let triCount = UInt32(mesh.indices.count / 3)
        var data = Data(capacity: 84 + Int(triCount) * 50)
        var header = Data("Scan3D EM3D-style mesh (mm)".utf8)
        if header.count < 80 { header.append(Data(count: 80 - header.count)) }
        data.append(header.prefix(80))
        var countLE = triCount.littleEndian
        withUnsafeBytes(of: &countLE) { data.append(contentsOf: $0) }

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let p0 = mesh.vertices[Int(mesh.indices[k])] * 1000
            let p1 = mesh.vertices[Int(mesh.indices[k + 1])] * 1000
            let p2 = mesh.vertices[Int(mesh.indices[k + 2])] * 1000
            let c = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(c)
            let fn = len > 1e-6 ? c / len : SIMD3<Float>(0, 0, 1)
            for var v in [fn.x, fn.y, fn.z, p0.x, p0.y, p0.z, p1.x, p1.y, p1.z, p2.x, p2.y, p2.z] {
                withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
            }
            var attr: UInt16 = 0
            withUnsafeBytes(of: &attr) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func encodeOBJ(_ mesh: MeshData) -> Data {
        var text = "# Scan3D mesh (mm)\n"
        text.reserveCapacity(mesh.vertices.count * 48 + mesh.indices.count * 16)
        for v in mesh.vertices {
            let p = v * 1000
            text += "v \(p.x) \(p.y) \(p.z)\n"
        }
        for n in mesh.normals {
            text += "vn \(n.x) \(n.y) \(n.z)\n"
        }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = mesh.indices[k] + 1
            let i1 = mesh.indices[k + 1] + 1
            let i2 = mesh.indices[k + 2] + 1
            text += "f \(i0)//\(i0) \(i1)//\(i1) \(i2)//\(i2)\n"
        }
        return Data(text.utf8)
    }
}
