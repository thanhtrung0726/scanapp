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
    let sdf: [Int16]
    let weight: [UInt8]
    let obsCount: [UInt8]
}

final class TSDFMesher {
    // 304^3 x 1.0 mm = 30.4 cm cube (~140 MB compact Int16+UInt8 layout, an toàn trên iPhone XS Max)
    let n = 304
    let voxelSize: Float = 0.0010
    let truncFront: Float = 0.0045 // 4.5 mm khắc khoảng trống phía trước (mở khe & góc khuất)
    let truncBack: Float = 0.0014  // 1.4 mm phía sau mặt (< 2.0 mm để không nối khe hở > 2 mm)

    private static let sdfScale: Float = 32767.0
    private static let invSdfScale: Float = 1.0 / 32767.0

    private var sdf: [Int16]
    private var weight: [UInt8]
    private var obsCount: [UInt8]
    private var lastStamp: [UInt8]
    private var stampCounter: UInt8 = 0

    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 304)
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
        sdf = [Int16](repeating: 32767, count: total)
        weight = [UInt8](repeating: 0, count: total)
        obsCount = [UInt8](repeating: 0, count: total)
        lastStamp = [UInt8](repeating: 0, count: total)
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
                        sdf[i] = 32767
                        weight[i] = 0
                        obsCount[i] = 0
                        lastStamp[i] = 0
                    }
                }
            }
        }
        origin = SIMD3<Float>()
        initialized = false
        stampCounter = 0
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
    }

    func integrate(samples: [Sample], pose: simd_float4x4) {
        guard !samples.isEmpty else { return }

        let camPos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let camFwd = SIMD3<Float>(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)

        if !initialized {
            var sum = SIMD3<Float>()
            for s in samples {
                let p4 = pose * SIMD4(s.p, 1)
                sum += SIMD3(p4.x, p4.y, p4.z)
            }
            // Dịch tâm khối lùi vào trong vật thể 5.5 cm dọc trục nhìn để lấy trọn mặt sau/bên
            let center = sum / Float(samples.count) + camFwd * 0.055
            origin = center - SIMD3<Float>(repeating: Float(n) * voxelSize * 0.5)
            initialized = true
        }

        stampCounter = (stampCounter == 255) ? 1 : (stampCounter + 1)
        let curStamp = stampCounter
        let invVoxel = 1.0 / voxelSize
        let n1 = n - 1
        let step: Float = 0.0009
        let invTruncFront = 1.0 / truncFront

        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let pWorld = SIMD3(p4.x, p4.y, p4.z)
            let delta = pWorld - camPos
            let len = simd_length(delta)
            guard len > 0.05 && len <= 0.42 else { continue }
            let dir = delta / len

            // Trọng số ưu tiên góc vuông và khoảng cách gần (càng gần càng chuẩn)
            let cosTheta = max(0.0, -simd_dot(s.n, simd_normalize(s.p)))
            let distFactor = max(0.55, min(1.15, (0.43 - s.p.z) / 0.22))
            let baseW = max(Float(0.9), 4.2 * cosTheta * cosTheta * distFactor)

            var d = -truncFront
            while d <= truncBack {
                let pt = pWorld + dir * d
                let gx = Int(floor((pt.x - origin.x) * invVoxel))
                let gy = Int(floor((pt.y - origin.y) * invVoxel))
                let gz = Int(floor((pt.z - origin.z) * invVoxel))

                if gx >= 1 && gx < n1 && gy >= 1 && gy < n1 && gz >= 1 && gz < n1 {
                    let tsdf = max(-1.0, min(1.0, -d * invTruncFront))
                    let idx = (gz * n + gy) * n + gx
                    let oldObs = obsCount[idx]
                    let oldW = Float(weight[idx])
                    let oldSdf = Float(sdf[idx]) * Self.invSdfScale

                    // Chặn trôi sai số khi quét quá nhiều lượt lên cùng 1 vị trí đã hội tụ
                    // Vẫn cho phép tia trực diện khắc mở khoảng trống (d < -1.8 mm) ở góc khuất
                    let isDirectCarving = (d < -0.0018 && cosTheta > 0.65 && oldSdf < 0.25)
                    var wAdd = baseW
                    if oldObs >= 16 && abs(oldSdf) < 0.35 && !isDirectCarving {
                        if cosTheta < 0.62 || oldObs >= 28 {
                            d += step
                            continue
                        }
                        wAdd *= 0.25
                    }

                    // Mỗi khung hình chỉ tính tối đa 1 lần quan sát (tránh 1 frame nhiều pixel cộng dồn thành 4 hits)
                    let isNewFrameHit = (lastStamp[idx] != curStamp)
                    if isNewFrameHit {
                        lastStamp[idx] = curStamp
                        if oldObs < 255 {
                            obsCount[idx] = oldObs + 1
                        }
                    } else {
                        // Cùng 1 frame lướt qua cùng 1 voxel: giảm trọng số xuống 0.35 để không đè tín hiệu đa khung
                        wAdd *= 0.35
                    }

                    let newW = min(240.0, oldW + wAdd)
                    let merged = (oldSdf * oldW + tsdf * wAdd) / newW
                    sdf[idx] = Int16(max(-32767.0, min(32767.0, merged * Self.sdfScale)))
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
            var subSdf = [Int16](repeating: 32767, count: count)
            var subWeight = [UInt8](repeating: 0, count: count)
            var subObs = [UInt8](repeating: 0, count: count)

            for z in z0..<z1 {
                let dzBase = (z - z0) * sy
                let szBase = z * n
                for y in y0..<y1 {
                    let dBase = (dzBase + (y - y0)) * sx
                    let sBase = (szBase + y) * n + x0
                    for dx in 0..<sx {
                        subSdf[dBase + dx] = sdf[sBase + dx]
                        subWeight[dBase + dx] = weight[sBase + dx]
                        subObs[dBase + dx] = obsCount[sBase + dx]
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
                weight: subWeight,
                obsCount: subObs
            )
        }

        let sx = (x1 - x0 + ds - 1) / ds
        let sy = (y1 - y0 + ds - 1) / ds
        let sz = (z1 - z0 + ds - 1) / ds
        guard sx >= 4, sy >= 4, sz >= 4 else { return nil }

        let count = sx * sy * sz
        var subSdf = [Int16](repeating: 32767, count: count)
        var subWeight = [UInt8](repeating: 0, count: count)
        var subObs = [UInt8](repeating: 0, count: count)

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
                    var obsSum: Int = 0
                    var hits: Int = 0
                    for gz in gz0..<gz1 {
                        let zOff = gz * n
                        for gy in gy0..<gy1 {
                            let yOff = (zOff + gy) * n
                            for gx in gx0..<gx1 {
                                let i = yOff + gx
                                let w = Float(weight[i])
                                if w > 0 {
                                    wSum += w
                                    sSum += Float(sdf[i]) * w
                                    obsSum += Int(obsCount[i])
                                    hits += 1
                                }
                            }
                        }
                    }
                    if hits >= 2 {
                        let avgSdf = sSum / wSum
                        subSdf[dRow + dx] = Int16(max(-32767.0, min(32767.0, avgSdf)))
                        subWeight[dRow + dx] = UInt8(min(255.0, wSum / Float(max(hits, 3))))
                        subObs[dRow + dx] = UInt8(min(255, obsSum / hits))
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
            weight: subWeight,
            obsCount: subObs
        )
    }

    func extractMesh(minObs: UInt8 = 4, minWeight: UInt8 = 10, smoothPasses: Int = 3, filterDust: Bool = true) -> MeshData {
        guard let snap = makeSnapshot() else { return MeshData() }
        return Self.extractMesh(from: snap, minObs: minObs, minWeight: minWeight, smoothPasses: smoothPasses, filterDust: filterDust)
    }

    static func extractMesh(from snap: TSDFSnapshot, minObs: UInt8 = 4, minWeight: UInt8 = 10,
                            smoothPasses: Int = 2, filterDust: Bool = false) -> MeshData {
        let sx = snap.x1 - snap.x0
        let sy = snap.y1 - snap.y0
        let sz = snap.z1 - snap.z0
        let strideZ = sx * sy
        let invS = Self.invSdfScale

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var cellMap: [Int: Int32] = [:]

        var cornerSdf = [Float](repeating: 0, count: 8)
        var cornerGrad = [SIMD3<Float>](repeating: SIMD3<Float>(), count: 8)

        for z in 1..<(sz - 1) {
            for y in 1..<(sy - 1) {
                let rowBase = (z * sy + y) * sx
                for x in 1..<(sx - 1) {
                    var valid = true
                    var negCount = 0
                    for c in 0..<8 {
                        let o = cornerOffsets[c]
                        let ci = ((z + o.z) * sy + (y + o.y)) * sx + (x + o.x)
                        // Đòi hỏi đủ số lần bắn IR đa khung (obsCount >= minObs) + đủ độ tin cậy góc (weight >= minWeight)
                        // Mặt phẳng trực diện đạt sau ~3-4 lần; góc khuất xiên cần ~5-6 lần rồi mới nối lưới
                        if snap.obsCount[ci] < minObs || snap.weight[ci] < minWeight {
                            valid = false
                            break
                        }
                        let val = Float(snap.sdf[ci]) * invS
                        cornerSdf[c] = val
                        if val < 0 { negCount += 1 }
                    }
                    if !valid || negCount == 0 || negCount == 8 { continue }

                    // Gradient SDF tại 8 góc để giữ đỉnh góc vuông sắc mà không tạo mảng/ô
                    for c in 0..<8 {
                        let o = cornerOffsets[c]
                        let cx = x + o.x, cy = y + o.y, cz = z + o.z
                        let xm = max(0, cx - 1), xp = min(sx - 1, cx + 1)
                        let ym = max(0, cy - 1), yp = min(sy - 1, cy + 1)
                        let zm = max(0, cz - 1), zp = min(sz - 1, cz + 1)
                        let rowC = (cz * sy + cy) * sx
                        let gxv = (Float(snap.sdf[rowC + xp]) - Float(snap.sdf[rowC + xm])) * invS
                        let gyv = (Float(snap.sdf[(cz * sy + yp) * sx + cx]) - Float(snap.sdf[(cz * sy + ym) * sx + cx])) * invS
                        let gzv = (Float(snap.sdf[(zp * sy + cy) * sx + cx]) - Float(snap.sdf[(zm * sy + cy) * sx + cx])) * invS
                        cornerGrad[c] = SIMD3<Float>(gxv, gyv, gzv)
                    }

                    var avg = SIMD3<Float>()
                    var hits: Float = 0
                    var ata = simd_float3x3()
                    var atb = SIMD3<Float>()
                    for (a, b) in cubeEdges {
                        let sa = cornerSdf[a], sb = cornerSdf[b]
                        if (sa < 0) != (sb < 0) {
                            // Bỏ giao cắt giả giữa vùng cắt lưng (-0.31) và khoảng trống (+1.0) qua khe hở
                            if abs(sa - sb) > 0.72 { continue }
                            let t = sa / (sa - sb)
                            let oa = cornerOffsets[a], ob = cornerOffsets[b]
                            let pa = SIMD3<Float>(Float(oa.x), Float(oa.y), Float(oa.z))
                            let pb = SIMD3<Float>(Float(ob.x), Float(ob.y), Float(ob.z))
                            let pos = pa + (pb - pa) * t
                            avg += pos
                            hits += 1
                            let g = cornerGrad[a] + (cornerGrad[b] - cornerGrad[a]) * t
                            let gl = simd_length(g)
                            if gl > 1e-6 {
                                let nk = g / gl
                                ata += simd_float3x3(nk * nk.x, nk * nk.y, nk * nk.z)
                                atb += nk * simd_dot(nk, pos)
                            }
                        }
                    }
                    guard hits > 0 else { continue }
                    let avgPos = avg / hits

                    // Chiếu mặt phẳng có giảm chấn (lambda = 0.50): mặt cong vẫn mượt sáp, góc vuông sắc hơn
                    let lambda: Float = 0.50
                    let damped = ata + simd_float3x3(diagonal: SIMD3<Float>(repeating: lambda))
                    var localPos = avgPos
                    if abs(damped.determinant) > 1e-8 {
                        let sol = damped.inverse * (atb + lambda * avgPos)
                        if sol.x.isFinite && sol.y.isFinite && sol.z.isFinite {
                            localPos = simd_clamp(sol, SIMD3<Float>(repeating: 0.12), SIMD3<Float>(repeating: 0.88))
                        }
                    }

                    let gxGlobal = Float(snap.x0 + x)
                    let gyGlobal = Float(snap.y0 + y)
                    let gzGlobal = Float(snap.z0 + z)
                    let worldPos = snap.origin + (SIMD3<Float>(gxGlobal, gyGlobal, gzGlobal) + localPos) * snap.voxelSize

                    let idx = rowBase + x
                    let gx = Float(snap.sdf[idx + 1]) - Float(snap.sdf[idx - 1])
                    let gy = Float(snap.sdf[idx + sx]) - Float(snap.sdf[idx - sx])
                    let gz = Float(snap.sdf[idx + strideZ]) - Float(snap.sdf[idx - strideZ])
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
        // Luật khe hở nghiêm ngặt: tại lưới 1.0 mm không bao giờ nối tam giác có cạnh > 2.0 mm
        let maxEdge: Float = snap.voxelSize <= 0.0011 ? 0.0020 : 2.05 * snap.voxelSize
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
                    let s0 = Float(snap.sdf[idx]) * invS

                    let sx1 = Float(snap.sdf[idx + 1]) * invS
                    if (s0 < 0) != (sx1 < 0) && abs(s0 - sx1) <= 0.72 {
                        emitQuad(
                            cellMap[((z - 1) * sy + (y - 1)) * sx + x],
                            cellMap[((z - 1) * sy + y) * sx + x],
                            cellMap[(z * sy + y) * sx + x],
                            cellMap[(z * sy + (y - 1)) * sx + x],
                            flipOrder: s0 >= 0
                        )
                    }

                    let sy1 = Float(snap.sdf[idx + sx]) * invS
                    if (s0 < 0) != (sy1 < 0) && abs(s0 - sy1) <= 0.72 {
                        emitQuad(
                            cellMap[((z - 1) * sy + y) * sx + (x - 1)],
                            cellMap[(z * sy + y) * sx + (x - 1)],
                            cellMap[(z * sy + y) * sx + x],
                            cellMap[((z - 1) * sy + y) * sx + x],
                            flipOrder: s0 >= 0
                        )
                    }

                    let sz1 = Float(snap.sdf[idx + strideZ]) * invS
                    if (s0 < 0) != (sz1 < 0) && abs(s0 - sz1) <= 0.72 {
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
        let minKeep = max(40, min(220, largest / 50))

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

    private static func findBoundaryVertices(_ mesh: MeshData) -> [Bool] {
        let vCount = mesh.vertices.count
        var edgeCounts: [UInt64: Int] = [:]
        edgeCounts.reserveCapacity(mesh.indices.count)
        @inline(__always)
        func addEdge(_ a: Int32, _ b: Int32) {
            let lo = UInt64(min(a, b)), hi = UInt64(max(a, b))
            edgeCounts[(lo << 32) | hi, default: 0] += 1
        }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = mesh.indices[k], i1 = mesh.indices[k + 1], i2 = mesh.indices[k + 2]
            addEdge(i0, i1); addEdge(i1, i2); addEdge(i2, i0)
        }
        var isBoundary = [Bool](repeating: false, count: vCount)
        for (ek, cnt) in edgeCounts where cnt == 1 {
            let a = Int(ek >> 32)
            let b = Int(ek & 0xFFFFFFFF)
            isBoundary[a] = true
            isBoundary[b] = true
        }
        return isBoundary
    }

    private static func ridgeTaubinStep(_ mesh: inout MeshData, factor: Float,
                                        isBoundary: [Bool],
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
            let w01 = max(Float(0.06), d01 * d01 * d01)
            sum[i0] += p1 * w01; wSum[i0] += w01
            sum[i1] += p0 * w01; wSum[i1] += w01

            let d12 = max(Float(0), simd_dot(n1, n2))
            let w12 = max(Float(0.06), d12 * d12 * d12)
            sum[i1] += p2 * w12; wSum[i1] += w12
            sum[i2] += p1 * w12; wSum[i2] += w12

            let d20 = max(Float(0), simd_dot(n2, n0))
            let w20 = max(Float(0.06), d20 * d20 * d20)
            sum[i2] += p0 * w20; wSum[i2] += w20
            sum[i0] += p2 * w20; wSum[i0] += w20
        }
        for i in 0..<vCount where wSum[i] > 0 {
            // Giữ mép khe hở không bị co/bo tròn vào trong khe
            if isBoundary[i] { continue }
            let avg = sum[i] / wSum[i]
            mesh.vertices[i] += factor * (avg - mesh.vertices[i])
        }
    }

    private static func smoothRidgePreserving(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var wSum = [Float](repeating: 0, count: vCount)
        let isBoundary = findBoundaryVertices(mesh)

        for _ in 0..<passes {
            recomputeNormals(&mesh)
            ridgeTaubinStep(&mesh, factor: 0.38, isBoundary: isBoundary, sum: &sum, wSum: &wSum)
            ridgeTaubinStep(&mesh, factor: -0.40, isBoundary: isBoundary, sum: &sum, wSum: &wSum)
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
            taubinStep(&mesh, factor: 0.38, sum: &sum, cnt: &cnt)
            taubinStep(&mesh, factor: -0.40, sum: &sum, cnt: &cnt)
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
