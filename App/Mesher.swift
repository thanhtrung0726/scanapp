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
    let sx: Int, sy: Int, sz: Int
    let sdf: [Float]
    let weight: [UInt8]
}

final class TSDFMesher {
    let n = 224
    let voxelSize: Float = 0.0012   // 1.2 mm voxel -> ~26.9 cm cube
    let truncFront: Float = 0.0048  // 4.8 mm free-space carving in front
    let truncBack: Float = 0.0024   // 2.4 mm thin band behind surface

    private var sdf: [Float]
    private var weight: [UInt8]
    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 224)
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
        let invVoxel: Float = 1.0 / voxelSize
        let n1 = n - 1
        let step: Float = 0.0010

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
                    let idx = (gz * n + gy) * n + gx
                    let oldW = Float(weight[idx])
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
        let pad = 2 * ds
        let x0 = max(0, minB.x - pad), x1 = min(n, maxB.x + pad + 1)
        let y0 = max(0, minB.y - pad), y1 = min(n, maxB.y + pad + 1)
        let z0 = max(0, minB.z - pad), z1 = min(n, maxB.z + pad + 1)

        let sx = (x1 - x0 + ds - 1) / ds
        let sy = (y1 - y0 + ds - 1) / ds
        let sz = (z1 - z0 + ds - 1) / ds
        guard sx >= 6, sy >= 6, sz >= 6 else { return nil }

        let total = sx * sy * sz
        var subSdf = [Float](repeating: 1.0, count: total)
        var subWeight = [UInt8](repeating: 0, count: total)

        if ds == 1 {
            for z in 0..<sz {
                let szBase = (z0 + z) * n
                let dzBase = z * sy
                for y in 0..<sy {
                    let sBase = (szBase + (y0 + y)) * n + x0
                    let dBase = (dzBase + y) * sx
                    for x in 0..<sx {
                        subSdf[dBase + x] = sdf[sBase + x]
                        subWeight[dBase + x] = weight[sBase + x]
                    }
                }
            }
        } else {
            for z in 0..<sz {
                let szBase = (z0 + z * ds) * n
                let dzBase = z * sy
                for y in 0..<sy {
                    let sBase = (szBase + (y0 + y * ds)) * n + x0
                    let dBase = (dzBase + y) * sx
                    for x in 0..<sx {
                        let si = sBase + x * ds
                        subSdf[dBase + x] = sdf[si]
                        subWeight[dBase + x] = weight[si]
                    }
                }
            }
        }

        let snapOrigin = origin + SIMD3<Float>(Float(x0), Float(y0), Float(z0)) * voxelSize
        return TSDFSnapshot(
            voxelSize: voxelSize * Float(ds),
            origin: snapOrigin,
            sx: sx, sy: sy, sz: sz,
            sdf: subSdf,
            weight: subWeight
        )
    }

    func extractMesh(useQEF: Bool = true, minWeight: UInt8 = 12, smoothPasses: Int = 2) -> MeshData {
        guard let snap = makeSnapshot(downsample: 1) else { return MeshData() }
        return Self.extractMesh(from: snap, useQEF: useQEF, minWeight: minWeight, smoothPasses: smoothPasses)
    }

    static func extractMesh(from snap: TSDFSnapshot,
                            useQEF: Bool,
                            minWeight: UInt8 = 12,
                            smoothPasses: Int = 1) -> MeshData {
        let sx = snap.sx, sy = snap.sy, sz = snap.sz
        let strideZ = sx * sy
        let cellCount = sx * sy * sz

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var cellIndex = [Int32](repeating: -1, count: cellCount)
        var activeIdx: [Int] = []

        var cornerSdf = [Float](repeating: 0, count: 8)
        var cornerGrad = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, -1), count: 8)
        var edgePts = [SIMD3<Float>](repeating: SIMD3<Float>(), count: 12)
        var edgeNrms = [SIMD3<Float>](repeating: SIMD3<Float>(), count: 12)
        let reg: Float = 0.20

        for z in 2..<(sz - 2) {
            let zBase = z * strideZ
            for y in 2..<(sy - 2) {
                let rowBase = zBase + y * sx
                for x in 2..<(sx - 2) {
                    var valid = true
                    var negCount = 0
                    for c in 0..<8 {
                        let o = cornerOffsets[c]
                        let ci = rowBase + x + o.x + o.y * sx + o.z * strideZ
                        if snap.weight[ci] < minWeight { valid = false; break }
                        let val = snap.sdf[ci]
                        cornerSdf[c] = val
                        if val < 0 { negCount += 1 }
                    }
                    if !valid || negCount == 0 || negCount == 8 { continue }

                    let idx = rowBase + x
                    var localPos = SIMD3<Float>()
                    var nrm = SIMD3<Float>(0, 0, -1)

                    if useQEF {
                        for c in 0..<8 {
                            let o = cornerOffsets[c]
                            let ci = idx + o.x + o.y * sx + o.z * strideZ
                            let g = SIMD3<Float>(
                                snap.sdf[ci + 1] - snap.sdf[ci - 1],
                                snap.sdf[ci + sx] - snap.sdf[ci - sx],
                                snap.sdf[ci + strideZ] - snap.sdf[ci - strideZ]
                            )
                            let gLen = simd_length(g)
                            cornerGrad[c] = gLen > 1e-6 ? g / gLen : SIMD3<Float>(0, 0, -1)
                        }

                        var hitCount = 0
                        var massPoint = SIMD3<Float>()
                        var avgNormal = SIMD3<Float>()
                        for (a, b) in cubeEdges {
                            let sa = cornerSdf[a], sb = cornerSdf[b]
                            if (sa < 0) != (sb < 0) {
                                let t = sa / (sa - sb)
                                let oa = cornerOffsets[a], ob = cornerOffsets[b]
                                let pa = SIMD3<Float>(Float(oa.x), Float(oa.y), Float(oa.z))
                                let pb = SIMD3<Float>(Float(ob.x), Float(ob.y), Float(ob.z))
                                let pk = pa + (pb - pa) * t

                                let nRaw = cornerGrad[a] * (1.0 - t) + cornerGrad[b] * t
                                let nLen = simd_length(nRaw)
                                let nk = nLen > 1e-6 ? nRaw / nLen : cornerGrad[a]

                                edgePts[hitCount] = pk
                                edgeNrms[hitCount] = nk
                                massPoint += pk
                                avgNormal += nk
                                hitCount += 1
                            }
                        }
                        guard hitCount > 0 else { continue }
                        massPoint /= Float(hitCount)

                        var m00: Float = reg, m01: Float = 0, m02: Float = 0
                        var m11: Float = reg, m12: Float = 0, m22: Float = reg
                        var r0: Float = 0, r1: Float = 0, r2: Float = 0
                        for k in 0..<hitCount {
                            let n = edgeNrms[k]
                            let dp = edgePts[k] - massPoint
                            let proj = simd_dot(n, dp)
                            m00 += n.x * n.x; m01 += n.x * n.y; m02 += n.x * n.z
                            m11 += n.y * n.y; m12 += n.y * n.z; m22 += n.z * n.z
                            r0 += n.x * proj; r1 += n.y * proj; r2 += n.z * proj
                        }

                        let c00 = m11 * m22 - m12 * m12
                        let c01 = m02 * m12 - m01 * m22
                        let c02 = m01 * m12 - m02 * m11
                        let c11 = m00 * m22 - m02 * m02
                        let c12 = m02 * m01 - m00 * m12
                        let c22 = m00 * m11 - m01 * m01
                        let det = m00 * c00 + m01 * c01 + m02 * c02

                        if abs(det) > 1e-8 {
                            let dx = (c00 * r0 + c01 * r1 + c02 * r2) / det
                            let dy = (c01 * r0 + c11 * r1 + c12 * r2) / det
                            let dz = (c02 * r0 + c12 * r1 + c22 * r2) / det
                            localPos = simd_clamp(
                                massPoint + SIMD3(dx, dy, dz),
                                SIMD3<Float>(repeating: 0.05),
                                SIMD3<Float>(repeating: 0.95)
                            )
                        } else {
                            localPos = massPoint
                        }

                        let nLen = simd_length(avgNormal)
                        if nLen > 1e-6 { nrm = avgNormal / nLen }
                    } else {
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
                        localPos = avg / hits
                        let g = SIMD3<Float>(
                            snap.sdf[idx + 1] - snap.sdf[idx - 1],
                            snap.sdf[idx + sx] - snap.sdf[idx - sx],
                            snap.sdf[idx + strideZ] - snap.sdf[idx - strideZ]
                        )
                        let gLen = simd_length(g)
                        if gLen > 1e-6 { nrm = g / gLen }
                    }

                    let worldPos = snap.origin + (SIMD3<Float>(Float(x), Float(y), Float(z)) + localPos) * snap.voxelSize
                    cellIndex[idx] = Int32(vertices.count)
                    activeIdx.append(idx)
                    vertices.append(worldPos)
                    normals.append(nrm)
                }
            }
        }

        if vertices.isEmpty { return MeshData() }

        var indices: [Int32] = []
        indices.reserveCapacity(activeIdx.count * 6)

        @inline(__always)
        func emitQuad(_ v0: Int32, _ v1: Int32, _ v2: Int32, _ v3: Int32, flipOrder: Bool) {
            guard v0 >= 0 && v1 >= 0 && v2 >= 0 && v3 >= 0 else { return }
            if flipOrder {
                indices.append(contentsOf: [v0, v2, v1, v0, v3, v2])
            } else {
                indices.append(contentsOf: [v0, v1, v2, v0, v2, v3])
            }
        }

        for idx in activeIdx {
            let s0 = snap.sdf[idx]

            // +X edge
            if (s0 < 0) != (snap.sdf[idx + 1] < 0) {
                emitQuad(
                    cellIndex[idx - sx - strideZ],
                    cellIndex[idx - strideZ],
                    cellIndex[idx],
                    cellIndex[idx - sx],
                    flipOrder: s0 >= 0
                )
            }

            // +Y edge
            if (s0 < 0) != (snap.sdf[idx + sx] < 0) {
                emitQuad(
                    cellIndex[idx - 1 - strideZ],
                    cellIndex[idx - 1],
                    cellIndex[idx],
                    cellIndex[idx - strideZ],
                    flipOrder: s0 >= 0
                )
            }

            // +Z edge
            if (s0 < 0) != (snap.sdf[idx + strideZ] < 0) {
                emitQuad(
                    cellIndex[idx - 1 - sx],
                    cellIndex[idx - sx],
                    cellIndex[idx],
                    cellIndex[idx - 1],
                    flipOrder: s0 >= 0
                )
            }
        }

        if indices.isEmpty { return MeshData() }

        var mesh = MeshData(vertices: vertices, normals: normals, indices: indices)
        recomputeNormals(&mesh)
        if smoothPasses > 0 {
            if useQEF {
                smoothBilateral(&mesh, passes: smoothPasses)
            } else {
                smoothGentle(&mesh, passes: smoothPasses)
            }
        }
        return mesh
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

    private static func smoothGentle(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var cnt = [Float](repeating: 0, count: vCount)

        for _ in 0..<passes {
            for factor: Float in [0.40, -0.42] {
                for i in 0..<vCount { sum[i] = SIMD3<Float>(); cnt[i] = 0 }
                for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                    let i0 = Int(mesh.indices[k]), i1 = Int(mesh.indices[k + 1]), i2 = Int(mesh.indices[k + 2])
                    let p0 = mesh.vertices[i0], p1 = mesh.vertices[i1], p2 = mesh.vertices[i2]
                    sum[i0] += p1 + p2; cnt[i0] += 2
                    sum[i1] += p0 + p2; cnt[i1] += 2
                    sum[i2] += p0 + p1; cnt[i2] += 2
                }
                for i in 0..<vCount where cnt[i] > 0 {
                    mesh.vertices[i] += factor * (sum[i] / cnt[i] - mesh.vertices[i])
                }
            }
        }
        recomputeNormals(&mesh)
    }

    private static func smoothBilateral(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var wSum = [Float](repeating: 0, count: vCount)

        @inline(__always)
        func accumEdge(_ a: Int, _ b: Int) {
            let sim = simd_dot(mesh.normals[a], mesh.normals[b])
            guard sim > 0.65 else { return } // Locks corners > ~49 deg
            let u = (sim - 0.65) / 0.35
            let w = u * u
            sum[a] += mesh.vertices[b] * w; wSum[a] += w
            sum[b] += mesh.vertices[a] * w; wSum[b] += w
        }

        for _ in 0..<passes {
            for factor: Float in [0.35, -0.36] {
                for i in 0..<vCount { sum[i] = SIMD3<Float>(); wSum[i] = 0 }
                for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                    let i0 = Int(mesh.indices[k]), i1 = Int(mesh.indices[k + 1]), i2 = Int(mesh.indices[k + 2])
                    accumEdge(i0, i1)
                    accumEdge(i1, i2)
                    accumEdge(i2, i0)
                }
                for i in 0..<vCount where wSum[i] > 1e-6 {
                    mesh.vertices[i] += factor * (sum[i] / wSum[i] - mesh.vertices[i])
                }
            }
        }
        recomputeNormals(&mesh)
    }

    static func makeSceneGeometry(_ mesh: MeshData,
                                  flip: (SIMD3<Float>) -> SIMD3<Float>,
                                  offset: SIMD3<Float> = SIMD3<Float>(),
                                  alpha: CGFloat = 1.0,
                                  splitCreases: Bool = false) -> SCNGeometry? {
        guard !mesh.indices.isEmpty else { return nil }

        let vSrc: SCNGeometrySource
        let nSrc: SCNGeometrySource
        let el: SCNGeometryElement

        if !splitCreases {
            let verts = mesh.vertices.map { let p = flip($0) + offset; return SCNVector3(p.x, p.y, p.z) }
            let norms = mesh.normals.map { let n = flip($0); return SCNVector3(n.x, n.y, n.z) }
            vSrc = SCNGeometrySource(vertices: verts)
            nSrc = SCNGeometrySource(normals: norms)
            el = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        } else {
            let triCount = mesh.indices.count / 3
            var verts: [SCNVector3] = []
            var norms: [SCNVector3] = []
            verts.reserveCapacity(triCount * 3)
            norms.reserveCapacity(triCount * 3)

            for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                let i0 = Int(mesh.indices[k])
                let i1 = Int(mesh.indices[k + 1])
                let i2 = Int(mesh.indices[k + 2])
                let v0 = mesh.vertices[i0], v1 = mesh.vertices[i1], v2 = mesh.vertices[i2]
                let c = simd_cross(v1 - v0, v2 - v0)
                let len = simd_length(c)
                let fn = len > 1e-8 ? c / len : SIMD3<Float>(0, 0, -1)

                for vi in [i0, i1, i2] {
                    let p = flip(mesh.vertices[vi]) + offset
                    let vn = mesh.normals[vi]
                    let n = flip(simd_dot(fn, vn) >= 0.72 ? vn : fn)
                    verts.append(SCNVector3(p.x, p.y, p.z))
                    norms.append(SCNVector3(n.x, n.y, n.z))
                }
            }
            vSrc = SCNGeometrySource(vertices: verts)
            nSrc = SCNGeometrySource(normals: norms)
            let flatIndices = (0..<Int32(verts.count)).map { $0 }
            el = SCNGeometryElement(indices: flatIndices, primitiveType: .triangles)
        }

        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: [el])
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: alpha)
        mat.roughness.contents = 0.38
        mat.metalness.contents = 0.0
        mat.isDoubleSided = true
        geom.materials = [mat]
        return geom
    }

    static func encodeSTL(_ mesh: MeshData) -> Data {
        let triCount = UInt32(mesh.indices.count / 3)
        var data = Data(capacity: 84 + Int(triCount) * 50)
        var header = Data("Scan3D 1.2mm QEF mesh (mm)".utf8)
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
        var text = "# Scan3D 1.2mm QEF mesh (mm)\n"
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

    static func encodePLY(_ mesh: MeshData, binary: Bool) -> Data {
        let count = mesh.vertices.count
        let kind = binary ? "binary_little_endian" : "ascii"
        let props = ["x", "y", "z", "nx", "ny", "nz"].map { "property float \($0)\n" }.joined()
        var data = Data("ply\nformat \(kind) 1.0\nelement vertex \(count)\n\(props)end_header\n".utf8)
        if binary {
            data.reserveCapacity(data.count + count * 24)
            for i in 0..<count {
                let p = mesh.vertices[i] * 1000
                let n = mesh.normals[i]
                for var v in [p.x, p.y, p.z, n.x, n.y, n.z] {
                    withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
                }
            }
        } else {
            var text = ""
            text.reserveCapacity(count * 56)
            for i in 0..<count {
                let p = mesh.vertices[i] * 1000
                let n = mesh.normals[i]
                text += "\(p.x) \(p.y) \(p.z) \(n.x) \(n.y) \(n.z)\n"
            }
            data.append(Data(text.utf8))
        }
        return data
    }

    static func encodeTextCloud(_ mesh: MeshData) -> Data {
        var text = ""
        text.reserveCapacity(mesh.vertices.count * 32)
        for v in mesh.vertices {
            let p = v * 1000
            text += "\(p.x) \(p.y) \(p.z)\n"
        }
        return Data(text.utf8)
    }
}
