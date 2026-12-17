import Foundation
import SceneKit
import UIKit
import simd

struct MeshData {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [Int32] = []
    var vertLocked: [Bool] = []
}

struct TSDFSnapshot {
    let voxelSize: Float
    let origin: SIMD3<Float>
    let x0: Int, x1: Int
    let y0: Int, y1: Int
    let z0: Int, z1: Int
    let sdf: [Float]
    let weight: [UInt8]
    let state: [UInt8]
}

// TSDF 1.5 mm (đúng độ phân giải thật của TrueDepth) + khóa voxel theo ĐỒNG THUẬN thống kê
final class TSDFMesher {
    let n = 208                       // 208^3 x 1.5 mm = 31.2 cm
    let voxelSize: Float = 0.0015
    let truncFront: Float = 0.006
    let truncBack: Float = 0.003

    static let lockBit: UInt8 = 0x80
    static let countMask: UInt8 = 0x7F

    private var sdf: [Float]
    private var m2: [Float]           // tổng bình phương lệch (Welford có trọng số) -> đo độ đồng thuận
    private var weight: [UInt8]
    private var state: [UInt8]        // bit7 = đã khóa, bit0-6 = số khung hình độc lập đã quan sát
    private var stamp: [UInt8]
    private var stampCounter: UInt8 = 0

    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 208)
    private var maxB = SIMD3<Int>(repeating: 0)
    private(set) var lockedVoxels = 0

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
        m2 = [Float](repeating: 0, count: total)
        weight = [UInt8](repeating: 0, count: total)
        state = [UInt8](repeating: 0, count: total)
        stamp = [UInt8](repeating: 0, count: total)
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
                        m2[i] = 0
                        weight[i] = 0
                        state[i] = 0
                        stamp[i] = 0
                    }
                }
            }
        }
        origin = SIMD3<Float>()
        initialized = false
        stampCounter = 0
        lockedVoxels = 0
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
    }

    func integrate(samples: [Sample], pose: simd_float4x4, onlyNew: Bool = false) {
        guard !samples.isEmpty else { return }

        let camPos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let camFwd = SIMD3<Float>(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)

        if !initialized {
            var sum = SIMD3<Float>()
            for s in samples {
                let p4 = pose * SIMD4(s.p, 1)
                sum += SIMD3(p4.x, p4.y, p4.z)
            }
            // Dịch tâm khối ra sau mặt trước 6 cm để ôm trọn chiều sâu vật thể
            let center = sum / Float(samples.count) + camFwd * 0.06
            origin = center - SIMD3<Float>(repeating: Float(n) * voxelSize * 0.5)
            initialized = true
        }

        stampCounter = (stampCounter == 255) ? 1 : (stampCounter + 1)
        let curStamp = stampCounter
        let invVoxel = 1.0 / voxelSize
        let invTrunc = 1.0 / truncFront
        let n1 = n - 1
        let step: Float = 0.8 * voxelSize
        let stepCount = Int((truncFront + truncBack) / step) + 1

        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let n4 = pose * SIMD4(s.n, 0)
            let pWorld = SIMD3<Float>(p4.x, p4.y, p4.z)
            let nWorld = SIMD3<Float>(n4.x, n4.y, n4.z)
            let delta = pWorld - camPos
            let len = simd_length(delta)
            guard len > 0.05 else { continue }
            let dir = delta / len

            let cosTheta = max(Float(0), -simd_dot(s.n, simd_normalize(s.p)))
            // Nhiễu TrueDepth tăng theo khoảng cách -> tia càng gần càng có trọng số cao
            let zc = max(s.p.z, Float(0.1))
            let zr = Float(0.30) / zc
            let distW = max(Float(0.5), min(Float(2.0), zr * zr))
            let wAdd = max(Float(1.5), 10.0 * cosTheta * cosTheta) * distW
            let goodAngle = cosTheta >= 0.5

            var lastIdx = -1
            for si in 0..<stepCount {
                let d = -truncFront + Float(si) * step
                let pt = pWorld + dir * d
                let gx = Int(((pt.x - origin.x) * invVoxel).rounded())
                let gy = Int(((pt.y - origin.y) * invVoxel).rounded())
                let gz = Int(((pt.z - origin.z) * invVoxel).rounded())
                guard gx >= 1 && gx < n1 && gy >= 1 && gy < n1 && gz >= 1 && gz < n1 else { continue }

                let idx = (gz * n + gy) * n + gx
                if idx == lastIdx { continue }
                lastIdx = idx

                let st = state[idx]
                let locked = st & TSDFMesher.lockBit != 0
                // Khung chưa đủ tin cậy: chỉ lấp chỗ còn trống, không sửa bề mặt đã có
                if onlyNew && (locked || (st & TSDFMesher.countMask) >= 4) { continue }

                // Khoảng cách có dấu CHÍNH XÁC từ điểm lưới tới mặt phẳng tiếp tuyến (không còn nhiễu do vị trí lấy mẫu)
                let lattice = SIMD3<Float>(Float(gx), Float(gy), Float(gz)) * voxelSize + origin
                let sdfm = simd_dot(lattice - pWorld, nWorld)
                guard sdfm >= -truncBack && sdfm <= truncFront else { continue }
                let tsdf = max(Float(-1), min(Float(1), sdfm * invTrunc))

                let oldW = Float(weight[idx])
                let mean = sdf[idx]
                let dv = tsdf - mean
                // Khóa mềm: bỏ giá trị lệch > 1.5 mm, giá trị gần đúng chỉ tinh chỉnh rất nhẹ
                if locked && abs(dv) > 0.25 { continue }
                let wa = locked ? wAdd * 0.25 : wAdd
                let totalW = oldW + wa
                let newMean: Float
                if oldW > 0 {
                    newMean = mean + dv * (wa / totalW)
                    m2[idx] += wa * dv * (tsdf - newMean)
                } else {
                    newMean = tsdf
                }
                sdf[idx] = newMean
                weight[idx] = UInt8(min(Float(240), totalW))

                if stamp[idx] != curStamp {
                    stamp[idx] = curStamp
                    var k = st & TSDFMesher.countMask
                    if k < 127 { k += 1 }
                    state[idx] = k | (st & TSDFMesher.lockBit)

                    // KHÓA THEO ĐỒNG THUẬN: nhiều khung hình độc lập cùng cho một giá trị -> chốt bề mặt
                    if !locked && goodAngle && k >= 10 && abs(newMean) <= 0.5 {
                        let wv = max(Float(1), min(Float(240), totalW))
                        let variance = max(Float(0), m2[idx]) / wv
                        let sdMm = variance.squareRoot() * truncFront * 1000.0
                        if sdMm <= 0.70 || (k >= 24 && sdMm <= 1.0) {
                            state[idx] = k | TSDFMesher.lockBit
                            lockedVoxels += 1
                        }
                    }
                }

                if gx < minB.x { minB.x = gx }
                if gy < minB.y { minB.y = gy }
                if gz < minB.z { minB.z = gz }
                if gx > maxB.x { maxB.x = gx }
                if gy > maxB.y { maxB.y = gy }
                if gz > maxB.z { maxB.z = gz }
            }
        }
    }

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
        var subState = [UInt8](repeating: 0, count: count)

        for z in z0..<z1 {
            let dzBase = (z - z0) * sy
            let szBase = z * n
            for y in y0..<y1 {
                let dBase = (dzBase + (y - y0)) * sx
                let sBase = (szBase + y) * n + x0
                for dx in 0..<sx {
                    subSdf[dBase + dx] = sdf[sBase + dx]
                    subWeight[dBase + dx] = weight[sBase + dx]
                    subState[dBase + dx] = state[sBase + dx]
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
            state: subState
        )
    }

    func extractMesh(minWeight: UInt8 = 12, minObs: UInt8 = 2, smoothPasses: Int = 3, filterDust: Bool = true) -> MeshData {
        guard let snap = makeSnapshot() else { return MeshData() }
        return Self.extractMesh(from: snap, minWeight: minWeight, minObs: minObs,
                                smoothPasses: smoothPasses, filterDust: filterDust)
    }

    static func extractMesh(from snap: TSDFSnapshot, minWeight: UInt8 = 12, minObs: UInt8 = 2,
                            smoothPasses: Int = 1, filterDust: Bool = false) -> MeshData {
        let sx = snap.x1 - snap.x0
        let sy = snap.y1 - snap.y0
        let sz = snap.z1 - snap.z0
        let strideZ = sx * sy

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var vertLocked: [Bool] = []
        var cellMap: [Int: Int32] = [:]

        var cornerSdf = [Float](repeating: 0, count: 8)
        for z in 1..<(sz - 1) {
            for y in 1..<(sy - 1) {
                let rowBase = (z * sy + y) * sx
                for x in 1..<(sx - 1) {
                    var valid = true
                    var allLocked = true
                    var negCount = 0
                    for c in 0..<8 {
                        let o = cornerOffsets[c]
                        let ci = ((z + o.z) * sy + (y + o.y)) * sx + (x + o.x)
                        let st = snap.state[ci]
                        if snap.weight[ci] < minWeight || (st & TSDFMesher.countMask) < minObs {
                            valid = false
                            break
                        }
                        if st & TSDFMesher.lockBit == 0 { allLocked = false }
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
                    vertLocked.append(allLocked)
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

        var mesh = MeshData(vertices: vertices, normals: normals, indices: indices, vertLocked: vertLocked)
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
        var keptLocked: [Bool] = []
        keptVerts.reserveCapacity(vCount)
        keptNorms.reserveCapacity(vCount)
        keptLocked.reserveCapacity(vCount)
        let hasLock = mesh.vertLocked.count == vCount

        for i in 0..<vCount {
            if compSize[find(i)] >= minKeep {
                remap[i] = Int32(keptVerts.count)
                keptVerts.append(mesh.vertices[i])
                keptNorms.append(mesh.normals[i])
                keptLocked.append(hasLock ? mesh.vertLocked[i] : false)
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
        mesh.vertLocked = keptLocked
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

    // Taubin không co ngót: mịn như sáp EM3D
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
            taubinStep(&mesh, factor: 0.50, sum: &sum, cnt: &cnt)
            taubinStep(&mesh, factor: -0.53, sum: &sum, cnt: &cnt)
        }

        recomputeNormals(&mesh)
    }

    private static func waxMaterial(_ color: UIColor) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = color
        mat.roughness.contents = 0.40
        mat.metalness.contents = 0.0
        mat.isDoubleSided = true
        return mat
    }

    // showLock = true: vùng ĐÃ KHÓA xanh đậm, vùng còn đang gom dữ liệu xanh nhạt để biết chỗ nào cần quét thêm
    static func makeSceneGeometry(_ mesh: MeshData,
                                  flip: (SIMD3<Float>) -> SIMD3<Float>,
                                  offset: SIMD3<Float> = SIMD3<Float>(),
                                  alpha: CGFloat = 1.0,
                                  showLock: Bool = false) -> SCNGeometry? {
        guard !mesh.indices.isEmpty else { return nil }
        let verts = mesh.vertices.map { v -> SCNVector3 in
            let p = flip(v) + offset
            return SCNVector3(p.x, p.y, p.z)
        }
        let norms = mesh.normals.map { v -> SCNVector3 in
            let nn = flip(v)
            return SCNVector3(nn.x, nn.y, nn.z)
        }
        let vSrc = SCNGeometrySource(vertices: verts)
        let nSrc = SCNGeometrySource(normals: norms)

        let lockedColor = UIColor(red: 0.18, green: 0.74, blue: 0.40, alpha: alpha)
        if showLock && mesh.vertLocked.count == mesh.vertices.count {
            let freeColor = UIColor(red: 0.62, green: 0.90, blue: 0.74, alpha: alpha)
            var lockedIdx: [Int32] = []
            var freeIdx: [Int32] = []
            for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = mesh.indices[k], b = mesh.indices[k + 1], c = mesh.indices[k + 2]
                if mesh.vertLocked[Int(a)] && mesh.vertLocked[Int(b)] && mesh.vertLocked[Int(c)] {
                    lockedIdx.append(contentsOf: [a, b, c])
                } else {
                    freeIdx.append(contentsOf: [a, b, c])
                }
            }
            var elements: [SCNGeometryElement] = []
            var mats: [SCNMaterial] = []
            if !lockedIdx.isEmpty {
                elements.append(SCNGeometryElement(indices: lockedIdx, primitiveType: .triangles))
                mats.append(waxMaterial(lockedColor))
            }
            if !freeIdx.isEmpty {
                elements.append(SCNGeometryElement(indices: freeIdx, primitiveType: .triangles))
                mats.append(waxMaterial(freeColor))
            }
            let geom = SCNGeometry(sources: [vSrc, nSrc], elements: elements)
            geom.materials = mats
            return geom
        }

        let el = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: [el])
        geom.materials = [waxMaterial(lockedColor)]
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
