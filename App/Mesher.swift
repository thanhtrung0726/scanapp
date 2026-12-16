import Foundation
import SceneKit
import UIKit
import simd

struct MeshData {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [Int32] = []
}

final class TSDFMesher {
    let n = 160
    let voxelSize: Float = 0.002 // 2 mm -> 32 cm cube
    let trunc: Float = 0.006     // 6 mm truncation

    private var sdf: [Float]
    private var weight: [UInt8]
    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 160)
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
        let total = n * n * n
        for i in 0..<total {
            sdf[i] = 1.0
            weight[i] = 0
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
        let step: Float = 0.0015

        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let pWorld = SIMD3(p4.x, p4.y, p4.z)
            let delta = pWorld - camPos
            let len = simd_length(delta)
            guard len > 0.05 else { continue }
            let dir = delta / len

            var d = -trunc
            while d <= trunc {
                let pt = pWorld + dir * d
                let gx = Int(floor((pt.x - origin.x) * invVoxel))
                let gy = Int(floor((pt.y - origin.y) * invVoxel))
                let gz = Int(floor((pt.z - origin.z) * invVoxel))

                if gx >= 1 && gx < n1 && gy >= 1 && gy < n1 && gz >= 1 && gz < n1 {
                    let tsdf = max(-1.0, min(1.0, -d / trunc))
                    let idx = (gz * n + gy) * n + gx
                    let oldW = Float(weight[idx])
                    let newW = min(60.0, oldW + 1.0)
                    sdf[idx] = (sdf[idx] * oldW + tsdf) / newW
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

    func extractMesh(minWeight: UInt8 = 2, smoothPasses: Int = 1) -> MeshData {
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else {
            return MeshData()
        }

        let x0 = max(1, minB.x - 1), x1 = min(n - 2, maxB.x + 1)
        let y0 = max(1, minB.y - 1), y1 = min(n - 2, maxB.y + 1)
        let z0 = max(1, minB.z - 1), z1 = min(n - 2, maxB.z + 1)

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var cellMap: [Int: Int32] = [:]

        var cornerSdf = [Float](repeating: 0, count: 8)
        for z in z0..<z1 {
            let zBase = z * n
            for y in y0..<y1 {
                let yBase = (zBase + y) * n
                for x in x0..<x1 {
                    var valid = true
                    var negCount = 0
                    for c in 0..<8 {
                        let o = Self.cornerOffsets[c]
                        let ci = ((z + o.z) * n + (y + o.y)) * n + (x + o.x)
                        if weight[ci] < minWeight { valid = false; break }
                        let val = sdf[ci]
                        cornerSdf[c] = val
                        if val < 0 { negCount += 1 }
                    }
                    if !valid || negCount == 0 || negCount == 8 { continue }

                    var avg = SIMD3<Float>()
                    var hits: Float = 0
                    for (a, b) in Self.cubeEdges {
                        let sa = cornerSdf[a], sb = cornerSdf[b]
                        if (sa < 0) != (sb < 0) {
                            let t = sa / (sa - sb)
                            let oa = Self.cornerOffsets[a], ob = Self.cornerOffsets[b]
                            let pa = SIMD3<Float>(Float(oa.x), Float(oa.y), Float(oa.z))
                            let pb = SIMD3<Float>(Float(ob.x), Float(ob.y), Float(ob.z))
                            avg += pa + (pb - pa) * t
                            hits += 1
                        }
                    }
                    guard hits > 0 else { continue }
                    let localPos = avg / hits
                    let worldPos = origin + (SIMD3<Float>(Float(x), Float(y), Float(z)) + localPos) * voxelSize

                    let idx = yBase + x
                    let gx = sdf[idx + 1] - sdf[idx - 1]
                    let gy = sdf[idx + n] - sdf[idx - n]
                    let gz = sdf[idx + n * n] - sdf[idx - n * n]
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
        @inline(__always)
        func emitQuad(_ v0: Int32?, _ v1: Int32?, _ v2: Int32?, _ v3: Int32?, flipOrder: Bool) {
            guard let a = v0, let b = v1, let c = v2, let d = v3 else { return }
            if flipOrder {
                indices.append(contentsOf: [a, c, b, a, d, c])
            } else {
                indices.append(contentsOf: [a, b, c, a, c, d])
            }
        }

        for z in z0..<z1 {
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let idx = (z * n + y) * n + x
                    let s0 = sdf[idx]

                    // +X edge
                    if x + 1 < n && y > 0 && z > 0 {
                        let s1 = sdf[idx + 1]
                        if (s0 < 0) != (s1 < 0) {
                            emitQuad(
                                cellMap[((z - 1) * n + (y - 1)) * n + x],
                                cellMap[((z - 1) * n + y) * n + x],
                                cellMap[(z * n + y) * n + x],
                                cellMap[(z * n + (y - 1)) * n + x],
                                flipOrder: s0 >= 0
                            )
                        }
                    }

                    // +Y edge
                    if y + 1 < n && x > 0 && z > 0 {
                        let s1 = sdf[idx + n]
                        if (s0 < 0) != (s1 < 0) {
                            emitQuad(
                                cellMap[((z - 1) * n + y) * n + (x - 1)],
                                cellMap[(z * n + y) * n + (x - 1)],
                                cellMap[(z * n + y) * n + x],
                                cellMap[((z - 1) * n + y) * n + x],
                                flipOrder: s0 >= 0
                            )
                        }
                    }

                    // +Z edge
                    if z + 1 < n && x > 0 && y > 0 {
                        let s1 = sdf[idx + n * n]
                        if (s0 < 0) != (s1 < 0) {
                            emitQuad(
                                cellMap[(z * n + (y - 1)) * n + (x - 1)],
                                cellMap[(z * n + (y - 1)) * n + x],
                                cellMap[(z * n + y) * n + x],
                                cellMap[(z * n + y) * n + (x - 1)],
                                flipOrder: s0 >= 0
                            )
                        }
                    }
                }
            }
        }

        if indices.isEmpty { return MeshData() }

        var mesh = MeshData(vertices: vertices, normals: normals, indices: indices)
        if smoothPasses > 0 {
            smooth(&mesh, passes: smoothPasses)
        }
        return mesh
    }

    private func smooth(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var cnt = [Float](repeating: 0, count: vCount)

        for _ in 0..<passes {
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
                mesh.vertices[i] = mesh.vertices[i] * 0.55 + avg * 0.45
            }
        }

        // Recompute smooth vertex normals from averaged face normals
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

    static func makeSceneGeometry(_ mesh: MeshData,
                                  flip: (SIMD3<Float>) -> SIMD3<Float>,
                                  alpha: CGFloat = 1.0) -> SCNGeometry? {
        guard !mesh.indices.isEmpty else { return nil }
        let verts = mesh.vertices.map { let p = flip($0); return SCNVector3(p.x, p.y, p.z) }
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
