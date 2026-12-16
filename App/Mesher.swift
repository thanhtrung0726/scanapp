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
    let blockMap: [SIMD3<Int32>: Int32]
    let blockCoords: [SIMD3<Int32>]
    let sdfPool: [Float]
    let weightPool: [UInt8]

    @inline(__always)
    func getVoxel(_ gx: Int32, _ gy: Int32, _ gz: Int32) -> (Float, UInt8) {
        let bk = SIMD3<Int32>(gx >> 3, gy >> 3, gz >> 3)
        guard let bIdx = blockMap[bk] else { return (1.0, 0) }
        let loc = (Int(gz & 7) << 6) | (Int(gy & 7) << 3) | Int(gx & 7)
        let idx = Int(bIdx) * 512 + loc
        return (sdfPool[idx], weightPool[idx])
    }

    @inline(__always)
    func getSdf(_ gx: Int32, _ gy: Int32, _ gz: Int32) -> Float {
        let bk = SIMD3<Int32>(gx >> 3, gy >> 3, gz >> 3)
        guard let bIdx = blockMap[bk] else { return 1.0 }
        let loc = (Int(gz & 7) << 6) | (Int(gy & 7) << 3) | Int(gx & 7)
        return sdfPool[Int(bIdx) * 512 + loc]
    }
}

final class TSDFMesher {
    let voxelSize: Float = 0.001   // 1.0 mm resolution
    let truncFront: Float = 0.004  // 4.0 mm free-space carving in front
    let truncBack: Float = 0.0020  // 2.0 mm behind surface
    let maxBlocks = 48000

    private var blockMap: [SIMD3<Int32>: Int32] = [:]
    private var blockCoords: [SIMD3<Int32>] = []
    private var sdfPool: [Float] = []
    private var weightPool: [UInt8] = []

    private static let cubeEdges: [(Int, Int)] = [
        (0, 1), (1, 3), (3, 2), (2, 0),
        (4, 5), (5, 7), (7, 6), (6, 4),
        (0, 4), (1, 5), (2, 6), (3, 7)
    ]

    private static let cornerOffsets: [SIMD3<Int32>] = [
        SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0),
        SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(0, 1, 1), SIMD3(1, 1, 1)
    ]

    init() {
        blockMap.reserveCapacity(16384)
    }

    func reset() {
        blockMap.removeAll(keepingCapacity: false)
        blockMap.reserveCapacity(16384)
        blockCoords.removeAll(keepingCapacity: false)
        sdfPool.removeAll(keepingCapacity: false)
        weightPool.removeAll(keepingCapacity: false)
    }

    func integrate(samples: [Sample], pose: simd_float4x4) {
        guard !samples.isEmpty else { return }

        let camPos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let invVoxel: Float = 1.0 / voxelSize
        let step: Float = 0.0009

        var lastKey = SIMD3<Int32>(Int32.max, Int32.max, Int32.max)
        var lastBase = -1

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
                let gx = Int32(floor(pt.x * invVoxel))
                let gy = Int32(floor(pt.y * invVoxel))
                let gz = Int32(floor(pt.z * invVoxel))
                let bk = SIMD3<Int32>(gx >> 3, gy >> 3, gz >> 3)

                var baseIdx = lastBase
                if bk != lastKey {
                    if let existing = blockMap[bk] {
                        baseIdx = Int(existing) * 512
                    } else if blockCoords.count < maxBlocks {
                        let newBlockIdx = Int32(blockCoords.count)
                        blockMap[bk] = newBlockIdx
                        blockCoords.append(bk)
                        sdfPool.append(contentsOf: repeatElement(Float(1.0), count: 512))
                        weightPool.append(contentsOf: repeatElement(UInt8(0), count: 512))
                        baseIdx = Int(newBlockIdx) * 512
                    } else {
                        d += step
                        continue
                    }
                    lastKey = bk
                    lastBase = baseIdx
                }

                let loc = (Int(gz & 7) << 6) | (Int(gy & 7) << 3) | Int(gx & 7)
                let idx = baseIdx + loc
                let tsdf = max(-1.0, min(1.0, -d / truncFront))
                let oldW = Float(weightPool[idx])
                let newW = min(240.0, oldW + wAdd)
                sdfPool[idx] = (sdfPool[idx] * oldW + tsdf * wAdd) / newW
                weightPool[idx] = UInt8(newW)

                d += step
            }
        }
    }

    func makeSnapshot() -> TSDFSnapshot? {
        guard !blockCoords.isEmpty else { return nil }
        return TSDFSnapshot(
            voxelSize: voxelSize,
            blockMap: blockMap,
            blockCoords: blockCoords,
            sdfPool: sdfPool,
            weightPool: weightPool
        )
    }

    func extractMesh(step: Int = 1, minWeight: UInt8 = 12, smoothPasses: Int = 1) -> MeshData {
        guard let snap = makeSnapshot() else { return MeshData() }
        return Self.extractMesh(from: snap, step: step, minWeight: minWeight, smoothPasses: smoothPasses)
    }

    static func extractMesh(from snap: TSDFSnapshot, step: Int = 1, minWeight: UInt8 = 12, smoothPasses: Int = 1) -> MeshData {
        let s = Int32(max(1, step))
        let sFloat = Float(s)

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var cellMap: [SIMD3<Int32>: Int32] = [:]
        var activeCells: [(SIMD3<Int32>, Float)] = []

        var cornerSdf = [Float](repeating: 0, count: 8)
        var cornerGrad = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, -1), count: 8)
        var edgePts = [SIMD3<Float>](repeating: SIMD3<Float>(), count: 12)
        var edgeNrms = [SIMD3<Float>](repeating: SIMD3<Float>(), count: 12)
        let useQEF = (s == 1)
        let reg: Float = 0.25
        let strides = stride(from: Int32(0), to: 8, by: Int(s))

        for (bIdx, bk) in snap.blockCoords.enumerated() {
            let bBase = bIdx * 512
            let bx = bk.x << 3
            let by = bk.y << 3
            let bz = bk.z << 3

            for lz in strides {
                let gz = bz + lz
                for ly in strides {
                    let gy = by + ly
                    for lx in strides {
                        let gx = bx + lx
                        var valid = true
                        var negCount = 0

                        if lx + s < 8 && ly + s < 8 && lz + s < 8 {
                            for c in 0..<8 {
                                let o = cornerOffsets[c]
                                let loc = (Int(lz + o.z * s) << 6) | (Int(ly + o.y * s) << 3) | Int(lx + o.x * s)
                                let idx = bBase + loc
                                if snap.weightPool[idx] < minWeight { valid = false; break }
                                let val = snap.sdfPool[idx]
                                cornerSdf[c] = val
                                if val < 0 { negCount += 1 }
                            }
                        } else {
                            for c in 0..<8 {
                                let o = cornerOffsets[c]
                                let (val, w) = snap.getVoxel(gx + o.x * s, gy + o.y * s, gz + o.z * s)
                                if w < minWeight { valid = false; break }
                                cornerSdf[c] = val
                                if val < 0 { negCount += 1 }
                            }
                        }

                        if !valid || negCount == 0 || negCount == 8 { continue }

                        let localPos: SIMD3<Float>
                        let nrm: SIMD3<Float>

                        if useQEF {
                            for c in 0..<8 {
                                let o = cornerOffsets[c]
                                let cx = gx + o.x * s, cy = gy + o.y * s, cz = gz + o.z * s
                                let g = SIMD3<Float>(
                                    snap.getSdf(cx + s, cy, cz) - snap.getSdf(cx - s, cy, cz),
                                    snap.getSdf(cx, cy + s, cz) - snap.getSdf(cx, cy - s, cz),
                                    snap.getSdf(cx, cy, cz + s) - snap.getSdf(cx, cy, cz - s)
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
                                    SIMD3<Float>(repeating: 0.10),
                                    SIMD3<Float>(repeating: 0.90)
                                )
                            } else {
                                localPos = massPoint
                            }
                            let nLen = simd_length(avgNormal)
                            nrm = nLen > 1e-6 ? avgNormal / nLen : SIMD3<Float>(0, 0, -1)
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
                            localPos = (avg / hits) * sFloat
                            let gradX = snap.getSdf(gx + s, gy, gz) - snap.getSdf(gx - s, gy, gz)
                            let gradY = snap.getSdf(gx, gy + s, gz) - snap.getSdf(gx, gy - s, gz)
                            let gradZ = snap.getSdf(gx, gy, gz + s) - snap.getSdf(gx, gy, gz - s)
                            let g = SIMD3<Float>(gradX, gradY, gradZ)
                            nrm = simd_length(g) > 1e-6 ? simd_normalize(g) : SIMD3<Float>(0, 0, -1)
                        }

                        let worldPos = (SIMD3<Float>(Float(gx), Float(gy), Float(gz)) + localPos) * snap.voxelSize

                        let coord = SIMD3<Int32>(gx, gy, gz)
                        cellMap[coord] = Int32(vertices.count)
                        activeCells.append((coord, cornerSdf[0]))
                        vertices.append(worldPos)
                        normals.append(nrm)
                    }
                }
            }
        }

        if vertices.isEmpty { return MeshData() }

        var indices: [Int32] = []
        indices.reserveCapacity(activeCells.count * 6)

        @inline(__always)
        func emitQuad(_ v0: Int32?, _ v1: Int32?, _ v2: Int32?, _ v3: Int32?, flipOrder: Bool) {
            guard let a = v0, let b = v1, let c = v2, let d = v3 else { return }
            if flipOrder {
                indices.append(contentsOf: [a, c, b, a, d, c])
            } else {
                indices.append(contentsOf: [a, b, c, a, c, d])
            }
        }

        for (coord, s0) in activeCells {
            let gx = coord.x, gy = coord.y, gz = coord.z

            // +X edge
            let sx1 = snap.getSdf(gx + s, gy, gz)
            if (s0 < 0) != (sx1 < 0) {
                emitQuad(
                    cellMap[SIMD3(gx, gy - s, gz - s)],
                    cellMap[SIMD3(gx, gy, gz - s)],
                    cellMap[SIMD3(gx, gy, gz)],
                    cellMap[SIMD3(gx, gy - s, gz)],
                    flipOrder: s0 >= 0
                )
            }

            // +Y edge
            let sy1 = snap.getSdf(gx, gy + s, gz)
            if (s0 < 0) != (sy1 < 0) {
                emitQuad(
                    cellMap[SIMD3(gx - s, gy, gz - s)],
                    cellMap[SIMD3(gx - s, gy, gz)],
                    cellMap[SIMD3(gx, gy, gz)],
                    cellMap[SIMD3(gx, gy, gz - s)],
                    flipOrder: s0 >= 0
                )
            }

            // +Z edge
            let sz1 = snap.getSdf(gx, gy, gz + s)
            if (s0 < 0) != (sz1 < 0) {
                emitQuad(
                    cellMap[SIMD3(gx - s, gy - s, gz)],
                    cellMap[SIMD3(gx, gy - s, gz)],
                    cellMap[SIMD3(gx, gy, gz)],
                    cellMap[SIMD3(gx - s, gy, gz)],
                    flipOrder: s0 >= 0
                )
            }
        }

        if indices.isEmpty { return MeshData() }

        var mesh = MeshData(vertices: vertices, normals: normals, indices: indices)
        if smoothPasses > 0 {
            if useQEF {
                recomputeNormals(&mesh)
                smoothBilateral(&mesh, passes: smoothPasses)
            } else {
                smooth(&mesh, passes: smoothPasses)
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

    private static func smoothBilateral(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var wSum = [Float](repeating: 0, count: vCount)

        @inline(__always)
        func accumEdge(_ a: Int, _ b: Int) {
            let sim = simd_dot(mesh.normals[a], mesh.normals[b])
            guard sim > 0.70 else { return } // Khóa cạnh > 45 độ
            let u = (sim - 0.70) / 0.30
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
        var header = Data("Scan3D 1mm mesh (mm)".utf8)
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
        var text = "# Scan3D 1mm mesh (mm)\n"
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
