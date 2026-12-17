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

struct SparseTSDFSnapshot {
    let voxelSize: Float
    let blockCount: Int
    let hashTable: [SIMD4<Int32>]
    let blockCoords: [SIMD4<Int32>]
    let sdfPool: [Int16]
    let weightPool: [UInt8]
}

final class TSDFMesher {
    let n = 192
    let voxelSize: Float = 0.0015 // 1.5 mm -> 28.8 cm cube
    let truncFront: Float = 0.006 // 6 mm free-space carving in front
    let truncBack: Float = 0.003  // 3 mm behind surface to keep sharp crevices

    private var sdf: [Float]
    private var weight: [UInt8]
    private var origin = SIMD3<Float>()
    private var initialized = false
    private(set) var hasPendingMeshUpdate = false
    private var minB = SIMD3<Int>(repeating: 192)
    private var maxB = SIMD3<Int>(repeating: 0)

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
        hasPendingMeshUpdate = false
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
        let step: Float = 0.0012

        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let pWorld = SIMD3(p4.x, p4.y, p4.z)
            let delta = pWorld - camPos
            let len = simd_length(delta)
            guard len > 0.05 else { continue }
            let dir = delta / len

            let cosTheta = max(0.0, -simd_dot(s.n, simd_normalize(s.p)))
            let wAdd = max(Float(1.5), 8.0 * cosTheta * cosTheta)

            var d = -truncFront
            while d <= truncBack {
                let pt = pWorld + dir * d
                let gx = Int(floor((pt.x - origin.x) * invVoxel))
                let gy = Int(floor((pt.y - origin.y) * invVoxel))
                let gz = Int(floor((pt.z - origin.z) * invVoxel))

                if gx >= 1 && gx < n1 && gy >= 1 && gy < n1 && gz >= 1 && gz < n1 {
                    let idx = (gz * n + gy) * n + gx
                    let rawW = weight[idx]
                    if rawW == 255 {
                        d += step
                        continue
                    }
                    let tsdf = max(-1.0, min(1.0, -d / truncFront))
                    let oldW = Float(rawW)
                    let totalW = oldW + wAdd
                    let newSdf = (sdf[idx] * oldW + tsdf * wAdd) / totalW
                    sdf[idx] = newSdf
                    if totalW >= 250.0 && abs(newSdf) < 0.70 {
                        weight[idx] = 255
                    } else {
                        weight[idx] = UInt8(min(249.0, totalW))
                    }
                    hasPendingMeshUpdate = true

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

    /// Frame-to-Model TSDF Raycasting (chuẩn KinectFusion): bắn tia xuyên khối TSDF tạo bản đồ đỉnh + pháp tuyến tham chiếu sạch nhiễu.
    @discardableResult
    func raycast(camPose: simd_float4x4,
                 fx: Float, fy: Float, cx: Float, cy: Float,
                 gw: Int, gh: Int,
                 minDepth: Float, maxDepth: Float,
                 outRef: inout [Sample?]) -> Int {
        let totalPixels = gw * gh
        if outRef.count != totalPixels {
            outRef = [Sample?](repeating: nil, count: totalPixels)
        } else {
            for i in 0..<totalPixels { outRef[i] = nil }
        }
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else { return 0 }

        let n1 = n - 1
        let n2 = n - 2
        let strideZ = n * n
        let invVoxel = 1.0 / voxelSize
        let stepFine = voxelSize * 0.8
        let stepEmpty = voxelSize * 2.0

        let boxMin = origin + SIMD3<Float>(Float(max(1, minB.x)), Float(max(1, minB.y)), Float(max(1, minB.z))) * voxelSize
        let boxMax = origin + SIMD3<Float>(Float(min(n2, maxB.x)), Float(min(n2, maxB.y)), Float(min(n2, maxB.z))) * voxelSize

        let camPos = SIMD3<Float>(camPose.columns.3.x, camPose.columns.3.y, camPose.columns.3.z)
        let r0 = SIMD3<Float>(camPose.columns.0.x, camPose.columns.0.y, camPose.columns.0.z)
        let r1 = SIMD3<Float>(camPose.columns.1.x, camPose.columns.1.y, camPose.columns.1.z)
        let r2 = SIMD3<Float>(camPose.columns.2.x, camPose.columns.2.y, camPose.columns.2.z)

        var hits = 0
        sdf.withUnsafeBufferPointer { sdfBuf in
            weight.withUnsafeBufferPointer { wBuf in
                guard let sPtr = sdfBuf.baseAddress, let wPtr = wBuf.baseAddress else { return }

                @inline(__always)
                func sampleTrilinear(_ fxv: Float, _ fyv: Float, _ fzv: Float) -> Float? {
                    let ix = Int(floor(fxv)), iy = Int(floor(fyv)), iz = Int(floor(fzv))
                    guard ix >= 1, ix < n2, iy >= 1, iy < n2, iz >= 1, iz < n2 else { return nil }
                    let tx = fxv - Float(ix), ty = fyv - Float(iy), tz = fzv - Float(iz)
                    let i000 = iz * strideZ + iy * n + ix
                    let i100 = i000 + 1
                    let i010 = i000 + n
                    let i110 = i010 + 1
                    let i001 = i000 + strideZ
                    let i101 = i001 + 1
                    let i011 = i010 + strideZ
                    let i111 = i011 + 1
                    guard wPtr[i000] >= 4, wPtr[i100] >= 4, wPtr[i010] >= 4, wPtr[i110] >= 4,
                          wPtr[i001] >= 4, wPtr[i101] >= 4, wPtr[i011] >= 4, wPtr[i111] >= 4 else {
                        return nil
                    }
                    let c00 = sPtr[i000] * (1 - tx) + sPtr[i100] * tx
                    let c10 = sPtr[i010] * (1 - tx) + sPtr[i110] * tx
                    let c01 = sPtr[i001] * (1 - tx) + sPtr[i101] * tx
                    let c11 = sPtr[i011] * (1 - tx) + sPtr[i111] * tx
                    let c0 = c00 * (1 - ty) + c10 * ty
                    let c1 = c01 * (1 - ty) + c11 * ty
                    return c0 * (1 - tz) + c1 * tz
                }

                for v in 0..<gh {
                    let py = Float(v) * 4.0 + 2.0
                    let nyCam = (py - cy) / fy
                    let rowOut = v * gw
                    for u in 0..<gw {
                        let px = Float(u) * 4.0 + 2.0
                        let dCam = simd_normalize(SIMD3<Float>((px - cx) / fx, nyCam, 1.0))
                        let dWorld = r0 * dCam.x + r1 * dCam.y + r2 * dCam.z

                        var tEnter = minDepth
                        var tExit = maxDepth

                        if abs(dWorld.x) < 1e-7 {
                            if camPos.x < boxMin.x || camPos.x > boxMax.x { continue }
                        } else {
                            let invD = 1.0 / dWorld.x
                            let t0 = (boxMin.x - camPos.x) * invD
                            let t1 = (boxMax.x - camPos.x) * invD
                            tEnter = max(tEnter, min(t0, t1))
                            tExit = min(tExit, max(t0, t1))
                        }

                        if abs(dWorld.y) < 1e-7 {
                            if camPos.y < boxMin.y || camPos.y > boxMax.y { continue }
                        } else {
                            let invD = 1.0 / dWorld.y
                            let t0 = (boxMin.y - camPos.y) * invD
                            let t1 = (boxMax.y - camPos.y) * invD
                            tEnter = max(tEnter, min(t0, t1))
                            tExit = min(tExit, max(t0, t1))
                        }

                        if abs(dWorld.z) < 1e-7 {
                            if camPos.z < boxMin.z || camPos.z > boxMax.z { continue }
                        } else {
                            let invD = 1.0 / dWorld.z
                            let t0 = (boxMin.z - camPos.z) * invD
                            let t1 = (boxMax.z - camPos.z) * invD
                            tEnter = max(tEnter, min(t0, t1))
                            tExit = min(tExit, max(t0, t1))
                        }

                        guard tEnter < tExit else { continue }

                        var t = tEnter
                        var prevValid = false
                        var prevS: Float = 1.0
                        var prevT: Float = tEnter

                        while t < tExit {
                            let pt = camPos + dWorld * t
                            let gx = Int(floor((pt.x - origin.x) * invVoxel))
                            let gy = Int(floor((pt.y - origin.y) * invVoxel))
                            let gz = Int(floor((pt.z - origin.z) * invVoxel))

                            if gx < 1 || gx >= n1 || gy < 1 || gy >= n1 || gz < 1 || gz >= n1 {
                                prevValid = false
                                t += stepEmpty
                                continue
                            }

                            let idx = gz * strideZ + gy * n + gx
                            if wPtr[idx] < 4 {
                                prevValid = false
                                t += stepEmpty
                                continue
                            }

                            let s = sPtr[idx]
                            if s <= 0 {
                                if prevValid && prevS > 0 {
                                    let tHit = prevT + (prevS / (prevS - s)) * (t - prevT)
                                    let pHit = camPos + dWorld * tHit
                                    let hx = (pHit.x - origin.x) * invVoxel
                                    let hy = (pHit.y - origin.y) * invVoxel
                                    let hz = (pHit.z - origin.z) * invVoxel

                                    var grad: SIMD3<Float>?
                                    if let sxP = sampleTrilinear(hx + 1.0, hy, hz),
                                       let sxM = sampleTrilinear(hx - 1.0, hy, hz),
                                       let syP = sampleTrilinear(hx, hy + 1.0, hz),
                                       let syM = sampleTrilinear(hx, hy - 1.0, hz),
                                       let szP = sampleTrilinear(hx, hy, hz + 1.0),
                                       let szM = sampleTrilinear(hx, hy, hz - 1.0) {
                                        grad = SIMD3<Float>(sxP - sxM, syP - syM, szP - szM)
                                    } else if gx >= 1 && gx < n1 && gy >= 1 && gy < n1 && gz >= 1 && gz < n1 {
                                        grad = SIMD3<Float>(
                                            sPtr[idx + 1] - sPtr[idx - 1],
                                            sPtr[idx + n] - sPtr[idx - n],
                                            sPtr[idx + strideZ] - sPtr[idx - strideZ]
                                        )
                                    }

                                    if let g = grad {
                                        let gLen = simd_length(g)
                                        if gLen > 1e-5 {
                                            var nrm = g / gLen
                                            if simd_dot(nrm, dWorld) > 0 { nrm = -nrm }
                                            outRef[rowOut + u] = Sample(p: pHit, n: nrm)
                                            hits += 1
                                        }
                                    }
                                }
                                break
                            } else {
                                prevS = s
                                prevT = t
                                prevValid = true
                                t += (s > 0.5) ? max(stepFine, s * truncFront * 0.65) : stepFine
                            }
                        }
                    }
                }
            }
        }
        return hits
    }

    private func copySubVolume(x0: Int, x1: Int, y0: Int, y1: Int, z0: Int, z1: Int) -> TSDFSnapshot? {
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
            sdf: subSdf,
            weight: subWeight
        )
    }

    func makeSnapshot() -> TSDFSnapshot? {
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else {
            return nil
        }
        hasPendingMeshUpdate = false
        let x0 = max(0, minB.x - 1), x1 = min(n, maxB.x + 2)
        let y0 = max(0, minB.y - 1), y1 = min(n, maxB.y + 2)
        let z0 = max(0, minB.z - 1), z1 = min(n, maxB.z + 2)
        return copySubVolume(x0: x0, x1: x1, y0: y0, y1: y1, z0: z0, z1: z1)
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

        guard sx >= 3, sy >= 3, sz >= 3 else { return MeshData() }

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

        var indices: [Int32] = []
        indices.reserveCapacity(vertices.count * 6)

        @inline(__always)
        func emitQuad(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, flipOrder: Bool) {
            guard a >= 0, b >= 0, c >= 0, d >= 0 else { return }
            if flipOrder {
                indices.append(a); indices.append(c); indices.append(b)
                indices.append(a); indices.append(d); indices.append(c)
            } else {
                indices.append(a); indices.append(b); indices.append(c)
                indices.append(a); indices.append(c); indices.append(d)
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
        if smoothPasses > 0 {
            smooth(&mesh, passes: smoothPasses)
        } else {
            recomputeNormals(&mesh)
        }
        return mesh
    }

    static func extractSparseMesh(from snap: SparseTSDFSnapshot,
                                  minWeight: UInt8 = 12,
                                  smoothPasses: Int = 2) -> MeshData {
        let blockCount = snap.blockCount
        guard blockCount > 0, snap.hashTable.count == 131072 else { return MeshData() }

        let voxelCount = blockCount * 512
        var cellMap = [Int32](repeating: -1, count: voxelCount)
        var vertices: [SIMD3<Float>] = []
        vertices.reserveCapacity(max(8192, blockCount * 24))
        var normals: [SIMD3<Float>] = []
        normals.reserveCapacity(max(8192, blockCount * 24))
        var indices: [Int32] = []

        let invInt16: Float = 1.0 / 32767.0
        var cornerSdf = [Float](repeating: 0, count: 8)

        snap.hashTable.withUnsafeBufferPointer { hBuf in
            snap.blockCoords.withUnsafeBufferPointer { cBuf in
                snap.sdfPool.withUnsafeBufferPointer { sBuf in
                    snap.weightPool.withUnsafeBufferPointer { wBuf in
                        cellMap.withUnsafeMutableBufferPointer { cmBuf in
                            guard let hPtr = hBuf.baseAddress,
                                  let cPtr = cBuf.baseAddress,
                                  let sPtr = sBuf.baseAddress,
                                  let wPtr = wBuf.baseAddress,
                                  let cmPtr = cmBuf.baseAddress else { return }

                            @inline(__always)
                            func lookupBlock(_ bx: Int32, _ by: Int32, _ bz: Int32) -> Int {
                                var slot = Int(((UInt32(bitPattern: bx) &* 73856093)
                                    ^ (UInt32(bitPattern: by) &* 19349663)
                                    ^ (UInt32(bitPattern: bz) &* 83492791)) & 131071)
                                for _ in 0..<64 {
                                    let entry = hPtr[slot]
                                    if entry.w < 0 { return -1 }
                                    if entry.x == bx && entry.y == by && entry.z == bz {
                                        return Int(entry.w)
                                    }
                                    slot = (slot + 1) & 131071
                                }
                                return -1
                            }

                            @inline(__always)
                            func voxelIndex(_ gx: Int32, _ gy: Int32, _ gz: Int32) -> Int {
                                let ptr = lookupBlock(gx >> 3, gy >> 3, gz >> 3)
                                if ptr < 0 { return -1 }
                                let lx = Int(gx & 7)
                                let ly = Int(gy & 7)
                                let lz = Int(gz & 7)
                                return ptr * 512 + ((lz << 6) | (ly << 3) | lx)
                            }

                            @inline(__always)
                            func cellAt(_ gx: Int32, _ gy: Int32, _ gz: Int32) -> Int32 {
                                let vi = voxelIndex(gx, gy, gz)
                                return vi >= 0 ? cmPtr[vi] : -1
                            }

                            // Pass 1: Sinh đỉnh Surface Nets trong tất cả các ô có giao bề mặt
                            for b in 0..<blockCount {
                                let bc = cPtr[b]
                                let bx8 = bc.x * 8
                                let by8 = bc.y * 8
                                let bz8 = bc.z * 8
                                let bBase = b * 512

                                for lz in 0..<8 {
                                    let gz = bz8 + Int32(lz)
                                    for ly in 0..<8 {
                                        let gy = by8 + Int32(ly)
                                        for lx in 0..<8 {
                                            let gx = bx8 + Int32(lx)
                                            let localIdx = (lz << 6) | (ly << 3) | lx
                                            let insideBlock = (lx < 7 && ly < 7 && lz < 7)

                                            var valid = true
                                            var negCount = 0
                                            for c in 0..<8 {
                                                let o = cornerOffsets[c]
                                                let ci: Int
                                                if insideBlock {
                                                    ci = bBase + (((lz + o.z) << 6) | ((ly + o.y) << 3) | (lx + o.x))
                                                } else {
                                                    ci = voxelIndex(gx + Int32(o.x), gy + Int32(o.y), gz + Int32(o.z))
                                                    if ci < 0 { valid = false; break }
                                                }
                                                if wPtr[ci] < minWeight { valid = false; break }
                                                let val = Float(sPtr[ci]) * invInt16
                                                cornerSdf[c] = val
                                                if val < 0 { negCount += 1 }
                                            }
                                            if !valid || negCount == 0 || negCount == 8 { continue }

                                            var avg = SIMD3<Float>()
                                            var hits: Float = 0
                                            for (eA, eB) in cubeEdges {
                                                let sa = cornerSdf[eA], sb = cornerSdf[eB]
                                                if (sa < 0) != (sb < 0) {
                                                    let t = sa / (sa - sb)
                                                    let oa = cornerOffsets[eA], ob = cornerOffsets[eB]
                                                    let pa = SIMD3<Float>(Float(oa.x), Float(oa.y), Float(oa.z))
                                                    let pb = SIMD3<Float>(Float(ob.x), Float(ob.y), Float(ob.z))
                                                    avg += pa + (pb - pa) * t
                                                    hits += 1
                                                }
                                            }
                                            guard hits > 0 else { continue }
                                            let localPos = avg / hits
                                            let worldPos = (SIMD3<Float>(Float(gx) + 0.5, Float(gy) + 0.5, Float(gz) + 0.5) + localPos) * snap.voxelSize

                                            cmPtr[bBase + localIdx] = Int32(vertices.count)
                                            vertices.append(worldPos)
                                            normals.append(SIMD3<Float>(0, 0, -1))
                                        }
                                    }
                                }
                            }

                            if vertices.isEmpty { return }
                            indices.reserveCapacity(vertices.count * 6)

                            @inline(__always)
                            func emitQuad(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, flipOrder: Bool) {
                                guard a >= 0, b >= 0, c >= 0, d >= 0 else { return }
                                if flipOrder {
                                    indices.append(a); indices.append(c); indices.append(b)
                                    indices.append(a); indices.append(d); indices.append(c)
                                } else {
                                    indices.append(a); indices.append(b); indices.append(c)
                                    indices.append(a); indices.append(c); indices.append(d)
                                }
                            }

                            // Pass 2: Nối mặt quad qua các cạnh đổi dấu (+X, +Y, +Z)
                            for b in 0..<blockCount {
                                let bc = cPtr[b]
                                let bx8 = bc.x * 8
                                let by8 = bc.y * 8
                                let bz8 = bc.z * 8
                                let bBase = b * 512

                                for lz in 0..<8 {
                                    let gz = bz8 + Int32(lz)
                                    for ly in 0..<8 {
                                        let gy = by8 + Int32(ly)
                                        for lx in 0..<8 {
                                            let idx0 = bBase + ((lz << 6) | (ly << 3) | lx)
                                            if wPtr[idx0] < minWeight { continue }
                                            let gx = bx8 + Int32(lx)
                                            let s0 = sPtr[idx0]

                                            let idxX = (lx < 7) ? (idx0 + 1) : voxelIndex(gx + 1, gy, gz)
                                            if idxX >= 0 && wPtr[idxX] >= minWeight && ((s0 < 0) != (sPtr[idxX] < 0)) {
                                                let a = cellAt(gx, gy - 1, gz - 1)
                                                let b0 = cellAt(gx, gy, gz - 1)
                                                let c0 = cmPtr[idx0]
                                                let d = cellAt(gx, gy - 1, gz)
                                                emitQuad(a, b0, c0, d, flipOrder: s0 >= 0)
                                            }

                                            let idxY = (ly < 7) ? (idx0 + 8) : voxelIndex(gx, gy + 1, gz)
                                            if idxY >= 0 && wPtr[idxY] >= minWeight && ((s0 < 0) != (sPtr[idxY] < 0)) {
                                                let a = cellAt(gx - 1, gy, gz - 1)
                                                let b0 = cellAt(gx - 1, gy, gz)
                                                let c0 = cmPtr[idx0]
                                                let d = cellAt(gx, gy, gz - 1)
                                                emitQuad(a, b0, c0, d, flipOrder: s0 >= 0)
                                            }

                                            let idxZ = (lz < 7) ? (idx0 + 64) : voxelIndex(gx, gy, gz + 1)
                                            if idxZ >= 0 && wPtr[idxZ] >= minWeight && ((s0 < 0) != (sPtr[idxZ] < 0)) {
                                                let a = cellAt(gx - 1, gy - 1, gz)
                                                let b0 = cellAt(gx, gy - 1, gz)
                                                let c0 = cmPtr[idx0]
                                                let d = cellAt(gx - 1, gy, gz)
                                                emitQuad(a, b0, c0, d, flipOrder: s0 >= 0)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if indices.isEmpty { return MeshData() }
        var mesh = MeshData(vertices: vertices, normals: normals, indices: indices)
        if smoothPasses > 0 {
            smooth(&mesh, passes: smoothPasses)
        } else {
            recomputeNormals(&mesh)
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
        let vCount = mesh.vertices.count
        var vBuf = [Float](repeating: 0, count: vCount * 3)
        var nBuf = [Float](repeating: 0, count: vCount * 3)
        for i in 0..<vCount {
            let p = flip(mesh.vertices[i]) + offset
            let n = flip(mesh.normals[i])
            let base = i * 3
            vBuf[base] = p.x; vBuf[base + 1] = p.y; vBuf[base + 2] = p.z
            nBuf[base] = n.x; nBuf[base + 1] = n.y; nBuf[base + 2] = n.z
        }
        let vData = vBuf.withUnsafeBytes { Data($0) }
        let nData = nBuf.withUnsafeBytes { Data($0) }
        let vSrc = SCNGeometrySource(data: vData, semantic: .vertex, vectorCount: vCount,
                                     usesFloatComponents: true, componentsPerVector: 3,
                                     bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let nSrc = SCNGeometrySource(data: nData, semantic: .normal, vectorCount: vCount,
                                     usesFloatComponents: true, componentsPerVector: 3,
                                     bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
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
