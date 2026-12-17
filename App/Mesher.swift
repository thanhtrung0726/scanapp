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
    let qx0: Int, qx1: Int
    let qy0: Int, qy1: Int
    let qz0: Int, qz1: Int
    let isChunk: Bool
    let sdf: [Float]
    let weight: [UInt8]
}

final class TSDFMesher {
    static let chunkSize = 32
    static let chunksPerAxis = 6
    static let totalChunks = chunksPerAxis * chunksPerAxis * chunksPerAxis // 216

    let n = 192
    let voxelSize: Float = 0.0015 // 1.5 mm -> 28.8 cm cube
    let truncFront: Float = 0.006 // 6 mm free-space carving in front
    let truncBack: Float = 0.003  // 3 mm behind surface to keep sharp crevices

    private var sdf: [Float]
    private var weight: [UInt8]
    private var stable: [UInt8]
    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 192)
    private var maxB = SIMD3<Int>(repeating: 0)

    private var dirtyChunks = [Bool](repeating: false, count: totalChunks)
    private var dirtyCount = 0
    private var chunkCursor = 0
    var hasDirtyChunks: Bool { dirtyCount > 0 }

    private static let liveMaterial: SCNMaterial = makeMaterial(alpha: 0.90)
    private static let finalMaterial: SCNMaterial = makeMaterial(alpha: 1.0)

    private static func makeMaterial(alpha: CGFloat) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: alpha)
        mat.roughness.contents = 0.40
        mat.metalness.contents = 0.0
        mat.isDoubleSided = true
        return mat
    }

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
        stable = [UInt8](repeating: 0, count: total)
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
                        stable[base + x] = 0
                    }
                }
            }
        }
        origin = SIMD3<Float>()
        initialized = false
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
        for i in 0..<Self.totalChunks { dirtyChunks[i] = false }
        dirtyCount = 0
        chunkCursor = 0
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
        let step: Float = 0.0012
        let cpa = Self.chunksPerAxis

        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let pWorld = SIMD3(p4.x, p4.y, p4.z)
            let delta = pWorld - camPos
            let len = simd_length(delta)
            guard len > 0.04 else { continue }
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
                    let idx = (gz * n + gy) * n + gx
                    let stCount = stable[idx]
                    if stCount >= 250 {
                        d += step
                        continue
                    }
                    let oldW = Float(weight[idx])
                    let oldSdf = sdf[idx]
                    let tsdf = max(-1.0, min(1.0, -d / truncFront))
                    let totalW = oldW + wAdd
                    let newSdf = (oldSdf * oldW + tsdf * wAdd) / totalW
                    let newW = min(180.0, totalW)
                    sdf[idx] = newSdf
                    weight[idx] = UInt8(newW)

                    if oldW >= 40.0 {
                        let diff = abs(tsdf - oldSdf)
                        if cosTheta > 0.60 && diff < 0.08 {
                            let nextSt = Int(stCount) + 1
                            stable[idx] = nextSt >= 18 ? 250 : UInt8(nextSt)
                        } else if diff > 0.16 {
                            stable[idx] = stCount > 3 ? (stCount - 3) : 0
                        }
                    }

                    if gx < minB.x { minB.x = gx }
                    if gy < minB.y { minB.y = gy }
                    if gz < minB.z { minB.z = gz }
                    if gx > maxB.x { maxB.x = gx }
                    if gy > maxB.y { maxB.y = gy }
                    if gz > maxB.z { maxB.z = gz }

                    if (oldW < 12.0 && newW >= 12.0) || abs(newSdf - oldSdf) > 0.02 {
                        let cx0 = max(0, (gx - 3) >> 5), cx1 = min(cpa - 1, (gx + 4) >> 5)
                        let cy0 = max(0, (gy - 3) >> 5), cy1 = min(cpa - 1, (gy + 4) >> 5)
                        let cz0 = max(0, (gz - 3) >> 5), cz1 = min(cpa - 1, (gz + 4) >> 5)
                        for cz in cz0...cz1 {
                            let czBase = cz * cpa
                            for cy in cy0...cy1 {
                                let cBase = (czBase + cy) * cpa
                                for cx in cx0...cx1 {
                                    let cid = cBase + cx
                                    if !dirtyChunks[cid] {
                                        dirtyChunks[cid] = true
                                        dirtyCount += 1
                                    }
                                }
                            }
                        }
                    }
                }
                d += step
            }
        }
    }

    private func copySubVolume(x0: Int, x1: Int, y0: Int, y1: Int, z0: Int, z1: Int,
                               qx0: Int, qx1: Int, qy0: Int, qy1: Int, qz0: Int, qz1: Int,
                               isChunk: Bool) -> TSDFSnapshot? {
        let sx = x1 - x0, sy = y1 - y0, sz = z1 - z0
        guard sx >= 4, sy >= 4, sz >= 4 else { return nil }
        let count = sx * sy * sz
        var subSdf = [Float](repeating: 1.0, count: count)
        var subWeight = [UInt8](repeating: 0, count: count)

        sdf.withUnsafeBufferPointer { srcSdf in
            subSdf.withUnsafeMutableBufferPointer { dstSdf in
                weight.withUnsafeBufferPointer { srcWeight in
                    subWeight.withUnsafeMutableBufferPointer { dstWeight in
                        guard let sS = srcSdf.baseAddress,
                              let dS = dstSdf.baseAddress,
                              let sW = srcWeight.baseAddress,
                              let dW = dstWeight.baseAddress else { return }
                        for z in z0..<z1 {
                            let dzBase = (z - z0) * sy
                            let szBase = z * n
                            for y in y0..<y1 {
                                let dBase = (dzBase + (y - y0)) * sx
                                let sBase = (szBase + y) * n + x0
                                dS.advanced(by: dBase).update(from: sS.advanced(by: sBase), count: sx)
                                dW.advanced(by: dBase).update(from: sW.advanced(by: sBase), count: sx)
                            }
                        }
                    }
                }
            }
        }

        return TSDFSnapshot(
            voxelSize: voxelSize,
            origin: origin + SIMD3<Float>(Float(x0), Float(y0), Float(z0)) * voxelSize,
            sx: sx, sy: sy, sz: sz,
            qx0: qx0, qx1: qx1,
            qy0: qy0, qy1: qy1,
            qz0: qz0, qz1: qz1,
            isChunk: isChunk,
            sdf: subSdf,
            weight: subWeight
        )
    }

    func popDirtyChunkSnapshots(maxCount: Int = 10) -> [(id: Int, snap: TSDFSnapshot)] {
        guard initialized, dirtyCount > 0 else { return [] }
        var result: [(id: Int, snap: TSDFSnapshot)] = []
        result.reserveCapacity(maxCount)
        let cpa = Self.chunksPerAxis
        let cs = Self.chunkSize

        for _ in 0..<Self.totalChunks {
            let cid = chunkCursor
            chunkCursor = (chunkCursor + 1) % Self.totalChunks
            guard dirtyChunks[cid] else { continue }
            dirtyChunks[cid] = false
            dirtyCount -= 1

            let cx = cid % cpa
            let cy = (cid / cpa) % cpa
            let cz = cid / (cpa * cpa)

            let x0 = max(0, cx * cs - 4), x1 = min(n, (cx + 1) * cs + 3)
            let y0 = max(0, cy * cs - 4), y1 = min(n, (cy + 1) * cs + 3)
            let z0 = max(0, cz * cs - 4), z1 = min(n, (cz + 1) * cs + 3)
            let sx = x1 - x0, sy = y1 - y0, sz = z1 - z0
            let qx0 = max(1, cx * cs - x0), qx1 = min(sx - 1, (cx + 1) * cs - x0)
            let qy0 = max(1, cy * cs - y0), qy1 = min(sy - 1, (cy + 1) * cs - y0)
            let qz0 = max(1, cz * cs - z0), qz1 = min(sz - 1, (cz + 1) * cs - z0)

            if qx0 < qx1, qy0 < qy1, qz0 < qz1,
               let snap = copySubVolume(x0: x0, x1: x1, y0: y0, y1: y1, z0: z0, z1: z1,
                                        qx0: qx0, qx1: qx1, qy0: qy0, qy1: qy1, qz0: qz0, qz1: qz1,
                                        isChunk: true) {
                result.append((cid, snap))
                if result.count >= maxCount { break }
            }
        }
        return result
    }

    func makeSnapshot() -> TSDFSnapshot? {
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else {
            return nil
        }
        let x0 = max(0, minB.x - 1), x1 = min(n, maxB.x + 2)
        let y0 = max(0, minB.y - 1), y1 = min(n, maxB.y + 2)
        let z0 = max(0, minB.z - 1), z1 = min(n, maxB.z + 2)
        let sx = x1 - x0, sy = y1 - y0, sz = z1 - z0
        return copySubVolume(x0: x0, x1: x1, y0: y0, y1: y1, z0: z0, z1: z1,
                             qx0: 1, qx1: sx - 1, qy0: 1, qy1: sy - 1, qz0: 1, qz1: sz - 1,
                             isChunk: false)
    }

    func extractMesh(minWeight: UInt8 = 12, smoothPasses: Int = 2) -> MeshData {
        guard let snap = makeSnapshot() else { return MeshData() }
        return Self.extractMesh(from: snap, minWeight: minWeight, smoothPasses: smoothPasses)
    }

    static func extractMesh(from snap: TSDFSnapshot, minWeight: UInt8 = 12, smoothPasses: Int = 1) -> MeshData {
        var tmp: [Int32] = []
        return extractMesh(from: snap, minWeight: minWeight, smoothPasses: smoothPasses, cellMap: &tmp)
    }

    static func extractMesh(from snap: TSDFSnapshot, minWeight: UInt8 = 12,
                            smoothPasses: Int = 1, cellMap: inout [Int32]) -> MeshData {
        let sx = snap.sx
        let sy = snap.sy
        let sz = snap.sz
        let strideZ = sx * sy
        let cellCount = sx * sy * sz

        var vertices: [SIMD3<Float>] = []
        vertices.reserveCapacity(32768)
        var normals: [SIMD3<Float>] = []
        normals.reserveCapacity(32768)
        if cellMap.count < cellCount {
            cellMap = [Int32](repeating: -1, count: cellCount)
        } else {
            cellMap.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    memset(base, 0xFF, cellCount * MemoryLayout<Int32>.stride)
                }
            }
        }

        let qz0 = max(1, snap.qz0), qz1 = min(sz - 1, snap.qz1)
        let qy0 = max(1, snap.qy0), qy1 = min(sy - 1, snap.qy1)
        let qx0 = max(1, snap.qx0), qx1 = min(sx - 1, snap.qx1)
        guard qz0 < qz1, qy0 < qy1, qx0 < qx1 else { return MeshData() }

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
                    let worldPos = snap.origin + (SIMD3<Float>(Float(x), Float(y), Float(z)) + localPos) * snap.voxelSize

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

        var allIndices: [Int32] = []
        allIndices.reserveCapacity(vertices.count * 6)
        var ownedIndices: [Int32] = []
        if snap.isChunk { ownedIndices.reserveCapacity(vertices.count * 4) }

        @inline(__always)
        func emitQuad(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, flipOrder: Bool, owned: Bool) {
            guard a >= 0, b >= 0, c >= 0, d >= 0 else { return }
            if flipOrder {
                allIndices.append(a); allIndices.append(c); allIndices.append(b)
                allIndices.append(a); allIndices.append(d); allIndices.append(c)
                if owned {
                    ownedIndices.append(a); ownedIndices.append(c); ownedIndices.append(b)
                    ownedIndices.append(a); ownedIndices.append(d); ownedIndices.append(c)
                }
            } else {
                allIndices.append(a); allIndices.append(b); allIndices.append(c)
                allIndices.append(a); allIndices.append(c); allIndices.append(d)
                if owned {
                    ownedIndices.append(a); ownedIndices.append(b); ownedIndices.append(c)
                    ownedIndices.append(a); ownedIndices.append(c); ownedIndices.append(d)
                }
            }
        }

        let zStart = snap.isChunk ? 1 : qz0
        let zEnd = snap.isChunk ? (sz - 1) : qz1
        let yStart = snap.isChunk ? 1 : qy0
        let yEnd = snap.isChunk ? (sy - 1) : qy1
        let xStart = snap.isChunk ? 1 : qx0
        let xEnd = snap.isChunk ? (sx - 1) : qx1

        for z in zStart..<zEnd {
            let inZ = !snap.isChunk || (z >= qz0 && z < qz1)
            for y in yStart..<yEnd {
                let inYZ = inZ && (!snap.isChunk || (y >= qy0 && y < qy1))
                let rowBase = (z * sy + y) * sx
                for x in xStart..<xEnd {
                    let owned = snap.isChunk && inYZ && (x >= qx0 && x < qx1)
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
                            flipOrder: s0 >= 0,
                            owned: owned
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
                            flipOrder: s0 >= 0,
                            owned: owned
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
                            flipOrder: s0 >= 0,
                            owned: owned
                        )
                    }
                }
            }
        }

        if allIndices.isEmpty { return MeshData() }
        if snap.isChunk && ownedIndices.isEmpty { return MeshData() }

        var mesh = MeshData(vertices: vertices, normals: normals, indices: allIndices)
        if smoothPasses > 0 {
            smooth(&mesh, passes: smoothPasses)
        } else {
            recomputeNormals(&mesh)
        }
        if snap.isChunk {
            mesh.indices = ownedIndices
        }
        return mesh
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

    static func removeSmallIslands(_ mesh: MeshData, minRatio: Float = 0.02) -> MeshData {
        let triCount = mesh.indices.count / 3
        let vCount = mesh.vertices.count
        guard triCount > 0, vCount > 0 else { return mesh }

        var parent = Array(0..<vCount)
        var rank = [UInt8](repeating: 0, count: vCount)

        @inline(__always)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var cur = x
            while cur != r {
                let nxt = parent[cur]
                parent[cur] = r
                cur = nxt
            }
            return r
        }

        @inline(__always)
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra == rb { return }
            if rank[ra] < rank[rb] {
                parent[ra] = rb
            } else if rank[ra] > rank[rb] {
                parent[rb] = ra
            } else {
                parent[rb] = ra
                rank[ra] += 1
            }
        }

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            unite(i0, i1)
            unite(i0, i2)
        }

        var compTris = [Int](repeating: 0, count: vCount)
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let root = find(Int(mesh.indices[k]))
            compTris[root] += 1
        }

        var maxTris = 0
        for c in compTris where c > maxTris { maxTris = c }
        let threshold = min(maxTris, max(100, Int(Float(triCount) * minRatio)))

        var remap = [Int32](repeating: -1, count: vCount)
        var outVerts: [SIMD3<Float>] = []
        var outNorms: [SIMD3<Float>] = []
        var outIdx: [Int32] = []
        outVerts.reserveCapacity(vCount)
        outNorms.reserveCapacity(vCount)
        outIdx.reserveCapacity(mesh.indices.count)

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let root = find(Int(mesh.indices[k]))
            guard compTris[root] >= threshold else { continue }
            for offset in 0..<3 {
                let vi = Int(mesh.indices[k + offset])
                if remap[vi] < 0 {
                    remap[vi] = Int32(outVerts.count)
                    outVerts.append(mesh.vertices[vi])
                    outNorms.append(mesh.normals[vi])
                }
                outIdx.append(remap[vi])
            }
        }

        guard !outIdx.isEmpty else { return mesh }
        return MeshData(vertices: outVerts, normals: outNorms, indices: outIdx)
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
        geom.materials = [alpha < 0.99 ? liveMaterial : finalMaterial]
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
