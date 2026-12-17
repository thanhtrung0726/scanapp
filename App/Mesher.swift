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
    // Bộ đệm tái sử dụng tối đa 232^3 (~100 MB RAM): chứa Lần 1 (192^3) và Lần 2 (232^3 tách riêng để so lệch >= 0.5 mm)
    let maxN = 232
    private(set) var isFineMode = false
    private(set) var n = 192
    private(set) var voxelSize: Float = 0.0015
    private(set) var truncFront: Float = 0.006
    private(set) var truncBack: Float = 0.003

    private static let fineScale: Float = 32767.0
    private static let invFineScale: Float = 1.0 / 32767.0

    private var sdf: [Float]
    private var weight: [UInt8]
    private var fineSdf: [Int16]
    private var fineWeight: [UInt8]
    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 192)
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
        let total = maxN * maxN * maxN
        sdf = [Float](repeating: 1.0, count: total)
        weight = [UInt8](repeating: 0, count: total)
        fineSdf = [Int16](repeating: 32767, count: total)
        fineWeight = [UInt8](repeating: 0, count: total)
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
                        let i = base + x
                        sdf[i] = 1.0
                        weight[i] = 0
                        if isFineMode {
                            fineSdf[i] = 32767
                            fineWeight[i] = 0
                        }
                    }
                }
            }
        }
        origin = SIMD3<Float>()
        initialized = false
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
    }

    // Lần 1 dùng đúng cấu hình chuẩn bản mượt nhất efd34a0 (192^3 x 1.5 mm = 28.8 cm)
    func configureCoarse() {
        reset()
        isFineMode = false
        n = 192
        voxelSize = 0.0015
        truncFront = 0.006
        truncBack = 0.003
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
    }

    // Chuẩn bị Lần 2: giữ nguyên bản thô làm nền (weight=18), dọn sạch bộ tích lũy Lần 2 để đè vùng lệch >= 0.5 mm
    func prepareFineFromCoarse() -> Bool {
        guard let coarseSnap = makeSnapshot() else { return false }
        let oldTruncFront = truncFront
        let csx = coarseSnap.x1 - coarseSnap.x0
        let csy = coarseSnap.y1 - coarseSnap.y0
        let csz = coarseSnap.z1 - coarseSnap.z0

        var wMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var wMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var foundCount = 0

        for z in 0..<csz {
            let zOff = z * csy
            for y in 0..<csy {
                let rowOff = (zOff + y) * csx
                for x in 0..<csx {
                    let ci = rowOff + x
                    if coarseSnap.weight[ci] >= 12 && abs(coarseSnap.sdf[ci]) < 0.85 {
                        let wp = coarseSnap.origin + SIMD3<Float>(
                            Float(coarseSnap.x0 + x),
                            Float(coarseSnap.y0 + y),
                            Float(coarseSnap.z0 + z)
                        ) * coarseSnap.voxelSize
                        wMin = simd_min(wMin, wp)
                        wMax = simd_max(wMax, wp)
                        foundCount += 1
                    }
                }
            }
        }
        guard foundCount > 50 else { return false }

        let boxCenter = (wMin + wMax) * 0.5
        let maxSpan = max(wMax.x - wMin.x, max(wMax.y - wMin.y, wMax.z - wMin.z)) + 0.050

        reset()
        let total = maxN * maxN * maxN
        for i in 0..<total {
            fineSdf[i] = 32767
            fineWeight[i] = 0
        }

        isFineMode = true
        n = maxN
        voxelSize = max(0.00095, min(0.00125, maxSpan / Float(maxN)))
        truncFront = 4.0 * voxelSize
        truncBack = 2.0 * voxelSize
        origin = boxCenter - SIMD3<Float>(repeating: Float(maxN) * voxelSize * 0.5)
        initialized = true
        minB = SIMD3<Int>(repeating: maxN)
        maxB = SIMD3<Int>(repeating: 0)

        let coarseMinW = coarseSnap.origin + SIMD3<Float>(
            Float(coarseSnap.x0), Float(coarseSnap.y0), Float(coarseSnap.z0)
        ) * coarseSnap.voxelSize
        let coarseMaxW = coarseSnap.origin + SIMD3<Float>(
            Float(coarseSnap.x1 - 1), Float(coarseSnap.y1 - 1), Float(coarseSnap.z1 - 1)
        ) * coarseSnap.voxelSize

        let invVoxel = 1.0 / voxelSize
        let fx0 = max(1, Int(floor((coarseMinW.x - origin.x) * invVoxel)))
        let fx1 = min(n - 2, Int(ceil((coarseMaxW.x - origin.x) * invVoxel)))
        let fy0 = max(1, Int(floor((coarseMinW.y - origin.y) * invVoxel)))
        let fy1 = min(n - 2, Int(ceil((coarseMaxW.y - origin.y) * invVoxel)))
        let fz0 = max(1, Int(floor((coarseMinW.z - origin.z) * invVoxel)))
        let fz1 = min(n - 2, Int(ceil((coarseMaxW.z - origin.z) * invVoxel)))
        guard fx0 <= fx1 && fy0 <= fy1 && fz0 <= fz1 else { return false }

        let sdfScale = oldTruncFront / truncFront
        let invCoarse = 1.0 / coarseSnap.voxelSize
        let cOff = SIMD3<Float>(Float(coarseSnap.x0), Float(coarseSnap.y0), Float(coarseSnap.z0))

        for fz in fz0...fz1 {
            let zWorld = origin.z + Float(fz) * voxelSize
            let czf = (zWorld - coarseSnap.origin.z) * invCoarse - cOff.z
            let iz = Int(floor(czf))
            guard iz >= 0 && iz + 1 < csz else { continue }
            let tz = czf - Float(iz)

            for fy in fy0...fy1 {
                let yWorld = origin.y + Float(fy) * voxelSize
                let cyf = (yWorld - coarseSnap.origin.y) * invCoarse - cOff.y
                let iy = Int(floor(cyf))
                guard iy >= 0 && iy + 1 < csy else { continue }
                let ty = cyf - Float(iy)

                let rowBase = (fz * n + fy) * n
                let c00Base = (iz * csy + iy) * csx
                let c01Base = (iz * csy + iy + 1) * csx
                let c10Base = ((iz + 1) * csy + iy) * csx
                let c11Base = ((iz + 1) * csy + iy + 1) * csx

                for fx in fx0...fx1 {
                    let xWorld = origin.x + Float(fx) * voxelSize
                    let cxf = (xWorld - coarseSnap.origin.x) * invCoarse - cOff.x
                    let ix = Int(floor(cxf))
                    guard ix >= 0 && ix + 1 < csx else { continue }
                    let tx = cxf - Float(ix)

                    let i000 = c00Base + ix, i100 = i000 + 1
                    let i010 = c01Base + ix, i110 = i010 + 1
                    let i001 = c10Base + ix, i101 = i001 + 1
                    let i011 = c11Base + ix, i111 = i011 + 1

                    guard coarseSnap.weight[i000] >= 12 && coarseSnap.weight[i100] >= 12 &&
                          coarseSnap.weight[i010] >= 12 && coarseSnap.weight[i110] >= 12 &&
                          coarseSnap.weight[i001] >= 12 && coarseSnap.weight[i101] >= 12 &&
                          coarseSnap.weight[i011] >= 12 && coarseSnap.weight[i111] >= 12 else { continue }

                    let s00 = coarseSnap.sdf[i000] * (1 - tx) + coarseSnap.sdf[i100] * tx
                    let s10 = coarseSnap.sdf[i010] * (1 - tx) + coarseSnap.sdf[i110] * tx
                    let s01 = coarseSnap.sdf[i001] * (1 - tx) + coarseSnap.sdf[i101] * tx
                    let s11 = coarseSnap.sdf[i011] * (1 - tx) + coarseSnap.sdf[i111] * tx
                    let s0 = s00 * (1 - ty) + s10 * ty
                    let s1 = s01 * (1 - ty) + s11 * ty
                    let interp = (s0 * (1 - tz) + s1 * tz) * sdfScale

                    let fIdx = rowBase + fx
                    sdf[fIdx] = max(-1.0, min(1.0, interp))
                    weight[fIdx] = 18

                    if fx < minB.x { minB.x = fx }
                    if fy < minB.y { minB.y = fy }
                    if fz < minB.z { minB.z = fz }
                    if fx > maxB.x { maxB.x = fx }
                    if fy > maxB.y { maxB.y = fy }
                    if fz > maxB.z { maxB.z = fz }
                }
            }
        }

        return minB.x < maxB.x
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
        let step: Float = isFineMode ? (0.78 * voxelSize) : 0.0012
        let lockWeight: UInt8 = 160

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
                    if isFineMode {
                        // Khóa cứng bề mặt đã hội tụ ở Lần 2 để không bị nhòe khi quét sang góc khác
                        if fineWeight[idx] >= lockWeight {
                            d += step
                            continue
                        }
                        let oldFW = Float(fineWeight[idx])
                        let totalFW = oldFW + wAdd
                        let oldFSdf = Float(fineSdf[idx]) * Self.invFineScale
                        let mergedF = max(-1.0, min(1.0, (oldFSdf * oldFW + tsdf * wAdd) / totalFW))
                        fineSdf[idx] = Int16(mergedF * Self.fineScale)
                        fineWeight[idx] = UInt8(min(Float(lockWeight), totalFW))
                    } else {
                        // Khóa cứng voxel đã hội tụ ở Lần 1 (~0.5s trực diện): nhắm mắt hay xoay góc sau không làm biến dạng mặt đã quét
                        if weight[idx] >= lockWeight {
                            d += step
                            continue
                        }
                        let oldW = Float(weight[idx])
                        let totalW = oldW + wAdd
                        sdf[idx] = (sdf[idx] * oldW + tsdf * wAdd) / totalW
                        weight[idx] = UInt8(min(Float(lockWeight), totalW))
                    }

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

    @inline(__always)
    private func mergedFineVoxel(at sIdx: Int) -> (Float, UInt8) {
        let cw = weight[sIdx]
        let cs = sdf[sIdx]
        let fw = fineWeight[sIdx]
        guard fw >= 20 else { return (cs, cw) }

        let fs = Float(fineSdf[sIdx]) * Self.invFineScale
        guard cw > 0 else { return (fs, fw) }

        let diff = abs(fs - cs) * truncFront
        let outSdf: Float
        if diff >= 0.0005 {
            // Lệch >= 0.5 mm: sửa đè trực tiếp bằng dữ liệu Lần 2
            outSdf = fs
        } else if diff >= 0.00025 {
            let t = (diff - 0.00025) / 0.00025
            outSdf = cs * (1.0 - t) + fs * t
        } else {
            outSdf = (cs * Float(cw) + fs * Float(fw)) / Float(Int(cw) + Int(fw))
        }
        return (outSdf, max(cw, fw))
    }

    // Dồn lớp mịn đã quét xong vào nền và mở khóa lớp Lần 2 mới khi người dùng bấm "Quét Bồi Mịn"
    func commitFineLayerForResume() {
        guard isFineMode, initialized, minB.x <= maxB.x, minB.y <= maxB.y, minB.z <= maxB.z else { return }
        let x0 = max(0, minB.x), x1 = min(n - 1, maxB.x)
        let y0 = max(0, minB.y), y1 = min(n - 1, maxB.y)
        let z0 = max(0, minB.z), z1 = min(n - 1, maxB.z)
        for z in z0...z1 {
            let zBase = z * n
            for y in y0...y1 {
                let base = (zBase + y) * n
                for x in x0...x1 {
                    let i = base + x
                    let (mSdf, mWeight) = mergedFineVoxel(at: i)
                    if mWeight > 0 {
                        sdf[i] = mSdf
                        weight[i] = max(weight[i], min(mWeight, 18))
                    }
                    fineSdf[i] = 32767
                    fineWeight[i] = 0
                }
            }
        }
    }

    // Tự động ghép Lần 1 + Lần 2: nơi nào Lần 2 đo lệch >= 0.5 mm (0.0005 m) sẽ SỬA ĐÈ hoàn toàn mesh cũ
    func makeSnapshot() -> TSDFSnapshot? {
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else {
            return nil
        }
        let x0 = max(0, minB.x - 1), x1 = min(n, maxB.x + 2)
        let y0 = max(0, minB.y - 1), y1 = min(n, maxB.y + 2)
        let z0 = max(0, minB.z - 1), z1 = min(n, maxB.z + 2)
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
                if !isFineMode {
                    for dx in 0..<sx {
                        subSdf[dBase + dx] = sdf[sBase + dx]
                        subWeight[dBase + dx] = weight[sBase + dx]
                    }
                } else {
                    for dx in 0..<sx {
                        let (mSdf, mWeight) = mergedFineVoxel(at: sBase + dx)
                        subSdf[dBase + dx] = mSdf
                        subWeight[dBase + dx] = mWeight
                    }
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

    func extractMesh(minWeight: UInt8 = 12, smoothPasses: Int = 2, filterDust: Bool = true) -> MeshData {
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
        @inline(__always)
        func emitQuad(_ v0: Int32?, _ v1: Int32?, _ v2: Int32?, _ v3: Int32?, flipOrder: Bool) {
            guard let a = v0, let b = v1, let c = v2, let d = v3 else { return }
            if flipOrder {
                indices.append(contentsOf: [a, c, b, a, d, c])
            } else {
                indices.append(contentsOf: [a, b, c, a, c, d])
            }
        }

        for z in 1..<(sz - 1) {
            for y in 1..<(sy - 1) {
                let rowBase = (z * sy + y) * sx
                for x in 1..<(sx - 1) {
                    let idx = rowBase + x
                    let s0 = snap.sdf[idx]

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
        if smoothPasses > 0 {
            smooth(&mesh, passes: smoothPasses)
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
        let minKeep = max(25, min(120, largest / 80))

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
