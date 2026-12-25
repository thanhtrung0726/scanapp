import Foundation
import CoreGraphics
import SceneKit
import UIKit
import simd

struct DetectedPlane {
    var point: SIMD3<Float>
    var normal: SIMD3<Float> // Hướng về phía GIỮ LẠI (vật thể)
    var inlierCount: Int
    var inlierRatio: Float
}

struct AlignmentResult {
    var transform: simd_float4x4
    var rmsMM: Float
    var inlierRatio: Float
    var pairCount: Int
}

enum MeshTrimEngine {
    static func makeColoredGeometry(mesh: MeshData,
                                    color: UIColor,
                                    flip: (SIMD3<Float>) -> SIMD3<Float>,
                                    offset: SIMD3<Float> = SIMD3<Float>()) -> SCNGeometry? {
        guard !mesh.indices.isEmpty, !mesh.vertices.isEmpty else { return nil }
        let vCount = mesh.vertices.count
        var vBuf = [Float](repeating: 0, count: vCount * 3)
        var nBuf = [Float](repeating: 0, count: vCount * 3)
        for i in 0..<vCount {
            let p = flip(mesh.vertices[i]) + offset
            let rawN = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let fn = flip(rawN)
            let base = i * 3
            if p.x.isFinite && p.y.isFinite && p.z.isFinite {
                vBuf[base] = p.x; vBuf[base + 1] = p.y; vBuf[base + 2] = p.z
            }
            let nLen = simd_length(fn)
            if fn.x.isFinite && fn.y.isFinite && fn.z.isFinite && nLen.isFinite && nLen >= 1e-5 {
                let nn = fn / nLen
                nBuf[base] = nn.x; nBuf[base + 1] = nn.y; nBuf[base + 2] = nn.z
            } else {
                nBuf[base] = 0; nBuf[base + 1] = 0; nBuf[base + 2] = 1
            }
        }
        let vSrc = SCNGeometrySource(data: vBuf.withUnsafeBytes { Data($0) },
                                     semantic: .vertex, vectorCount: vCount,
                                     usesFloatComponents: true, componentsPerVector: 3,
                                     bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let nSrc = SCNGeometrySource(data: nBuf.withUnsafeBytes { Data($0) },
                                     semantic: .normal, vectorCount: vCount,
                                     usesFloatComponents: true, componentsPerVector: 3,
                                     bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let el = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let mat = SCNMaterial()
        mat.lightingModel = .blinn
        mat.diffuse.contents = color
        mat.specular.contents = UIColor(white: 0.22, alpha: 1.0)
        mat.shininess = 0.25
        mat.isDoubleSided = true
        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: [el])
        geom.materials = [mat]
        return geom
    }

    static func makeCutPreviewGeometry(mesh: MeshData,
                                       cutVertexMask: [Bool],
                                       flip: (SIMD3<Float>) -> SIMD3<Float>,
                                       offset: SIMD3<Float>) -> SCNGeometry? {
        guard !mesh.indices.isEmpty, !mesh.vertices.isEmpty, cutVertexMask.count == mesh.vertices.count else {
            return makeColoredGeometry(mesh: mesh,
                                       color: UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 1.0),
                                       flip: flip,
                                       offset: offset)
        }
        let vCount = mesh.vertices.count
        var vBuf = [Float](repeating: 0, count: vCount * 3)
        var nBuf = [Float](repeating: 0, count: vCount * 3)
        for i in 0..<vCount {
            let p = flip(mesh.vertices[i]) + offset
            let rawN = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let fn = flip(rawN)
            let base = i * 3
            if p.x.isFinite && p.y.isFinite && p.z.isFinite {
                vBuf[base] = p.x; vBuf[base + 1] = p.y; vBuf[base + 2] = p.z
            }
            let nLen = simd_length(fn)
            if fn.x.isFinite && fn.y.isFinite && fn.z.isFinite && nLen.isFinite && nLen >= 1e-5 {
                let nn = fn / nLen
                nBuf[base] = nn.x; nBuf[base + 1] = nn.y; nBuf[base + 2] = nn.z
            } else {
                nBuf[base] = 0; nBuf[base + 1] = 0; nBuf[base + 2] = 1
            }
        }
        let vSrc = SCNGeometrySource(data: vBuf.withUnsafeBytes { Data($0) },
                                     semantic: .vertex, vectorCount: vCount,
                                     usesFloatComponents: true, componentsPerVector: 3,
                                     bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let nSrc = SCNGeometrySource(data: nBuf.withUnsafeBytes { Data($0) },
                                     semantic: .normal, vectorCount: vCount,
                                     usesFloatComponents: true, componentsPerVector: 3,
                                     bytesPerComponent: 4, dataOffset: 0, dataStride: 12)

        var keptIndices: [Int32] = []
        var cutIndices: [Int32] = []
        keptIndices.reserveCapacity(mesh.indices.count)
        cutIndices.reserveCapacity(mesh.indices.count / 3)

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = mesh.indices[k], i1 = mesh.indices[k + 1], i2 = mesh.indices[k + 2]
            if cutVertexMask[Int(i0)] || cutVertexMask[Int(i1)] || cutVertexMask[Int(i2)] {
                cutIndices.append(i0); cutIndices.append(i1); cutIndices.append(i2)
            } else {
                keptIndices.append(i0); keptIndices.append(i1); keptIndices.append(i2)
            }
        }

        let greenMat = SCNMaterial()
        greenMat.lightingModel = .blinn
        greenMat.diffuse.contents = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 1.0)
        greenMat.specular.contents = UIColor(white: 0.22, alpha: 1.0)
        greenMat.shininess = 0.25
        greenMat.isDoubleSided = true

        let redMat = SCNMaterial()
        redMat.lightingModel = .blinn
        redMat.diffuse.contents = UIColor(red: 0.95, green: 0.22, blue: 0.22, alpha: 0.92)
        redMat.specular.contents = UIColor(white: 0.22, alpha: 1.0)
        redMat.shininess = 0.25
        redMat.isDoubleSided = true

        var elements: [SCNGeometryElement] = []
        var mats: [SCNMaterial] = []
        if !keptIndices.isEmpty {
            elements.append(SCNGeometryElement(indices: keptIndices, primitiveType: .triangles))
            mats.append(greenMat)
        }
        if !cutIndices.isEmpty {
            elements.append(SCNGeometryElement(indices: cutIndices, primitiveType: .triangles))
            mats.append(redMat)
        }
        guard !elements.isEmpty else { return nil }
        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: elements)
        geom.materials = mats
        return geom
    }

    static func detectDominantPlane(in mesh: MeshData) -> DetectedPlane? {
        let vCount = mesh.vertices.count
        guard vCount >= 30, mesh.normals.count == vCount else { return nil }

        let maxSamples = 8000
        let step = max(1, vCount / maxSamples)
        var pts: [SIMD3<Float>] = []
        var norms: [SIMD3<Float>] = []
        pts.reserveCapacity(min(vCount, maxSamples))
        norms.reserveCapacity(min(vCount, maxSamples))
        for i in stride(from: 0, to: vCount, by: step) {
            let n = mesh.normals[i]
            let len = simd_length(n)
            guard len > 1e-5 else { continue }
            pts.append(mesh.vertices[i])
            norms.append(n / len)
        }
        let nPts = pts.count
        guard nPts >= 30 else { return nil }

        var rng: UInt64 = 0xD00D_FEED_1234_5678
        @inline(__always)
        func nextIdx(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(bound))
        }

        var bestP = SIMD3<Float>()
        var bestN = SIMD3<Float>(0, 1, 0)
        var bestCount = 0
        let distThresh: Float = 0.0035 // 3.5 mm

        for _ in 0..<160 {
            let i0 = nextIdx(nPts)
            let i1 = nextIdx(nPts)
            let i2 = nextIdx(nPts)
            guard i0 != i1, i1 != i2, i0 != i2 else { continue }
            let p0 = pts[i0]
            let cr = simd_cross(pts[i1] - p0, pts[i2] - p0)
            let crLen = simd_length(cr)
            guard crLen > 1e-5 else { continue }
            let n = cr / crLen

            var hits = 0
            for j in 0..<nPts {
                if abs(simd_dot(pts[j] - p0, n)) <= distThresh && abs(simd_dot(norms[j], n)) > 0.70 {
                    hits += 1
                }
            }
            if hits > bestCount {
                bestCount = hits
                bestP = p0
                bestN = n
            }
        }

        guard bestCount >= 20 else { return nil }

        // Tinh chỉnh mặt phẳng bằng phân rã Jacobi 3×3 của ma trận hiệp phương sai các inlier
        var centroid = SIMD3<Float>()
        var inlierIdx: [Int] = []
        inlierIdx.reserveCapacity(bestCount)
        for j in 0..<nPts {
            if abs(simd_dot(pts[j] - bestP, bestN)) <= distThresh && abs(simd_dot(norms[j], bestN)) > 0.70 {
                centroid += pts[j]
                inlierIdx.append(j)
            }
        }
        guard inlierIdx.count >= 20 else { return nil }
        centroid /= Float(inlierIdx.count)

        var cov = [Double](repeating: 0, count: 9)
        for idx in inlierIdx {
            let d = pts[idx] - centroid
            let dx = Double(d.x), dy = Double(d.y), dz = Double(d.z)
            cov[0] += dx * dx; cov[1] += dx * dy; cov[2] += dx * dz
            cov[4] += dy * dy; cov[5] += dy * dz
            cov[8] += dz * dz
        }
        cov[3] = cov[1]; cov[6] = cov[2]; cov[7] = cov[5]
        var V: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        for _ in 0..<12 {
            var changed = false
            for p in 0..<2 {
                for q in (p + 1)..<3 {
                    let mpq = cov[p * 3 + q]
                    if abs(mpq) <= 1e-12 { continue }
                    changed = true
                    let mpp = cov[p * 3 + p]
                    let mqq = cov[q * 3 + q]
                    let tau = (mqq - mpp) / (2.0 * mpq)
                    let t: Double = tau >= 0 ? (1.0 / (tau + sqrt(1.0 + tau * tau))) : (-1.0 / (-tau + sqrt(1.0 + tau * tau)))
                    let c = 1.0 / sqrt(1.0 + t * t)
                    let s = t * c
                    cov[p * 3 + p] = mpp - t * mpq
                    cov[q * 3 + q] = mqq + t * mpq
                    cov[p * 3 + q] = 0; cov[q * 3 + p] = 0
                    for r in 0..<3 where r != p && r != q {
                        let mrp = cov[r * 3 + p], mrq = cov[r * 3 + q]
                        cov[r * 3 + p] = c * mrp - s * mrq
                        cov[p * 3 + r] = cov[r * 3 + p]
                        cov[r * 3 + q] = s * mrp + c * mrq
                        cov[q * 3 + r] = cov[r * 3 + q]
                    }
                    for r in 0..<3 {
                        let vrp = V[r * 3 + p], vrq = V[r * 3 + q]
                        V[r * 3 + p] = c * vrp - s * vrq
                        V[r * 3 + q] = s * vrp + c * vrq
                    }
                }
            }
            if !changed { break }
        }
        var minCol = 0
        if cov[4] < cov[0] { minCol = 1 }
        if cov[8] < cov[minCol * 3 + minCol] { minCol = 2 }
        var refinedN = SIMD3<Float>(Float(V[minCol]), Float(V[3 + minCol]), Float(V[6 + minCol]))
        let nLen = simd_length(refinedN)
        refinedN = nLen > 1e-6 ? (refinedN / nLen) : bestN

        // Hướng pháp tuyến về phía đa số điểm KHÔNG thuộc mặt bàn (tức là phía vật thể cần giữ lại)
        var posCount = 0
        var negCount = 0
        for j in 0..<nPts {
            let sd = simd_dot(pts[j] - centroid, refinedN)
            if abs(sd) > distThresh * 1.5 {
                if sd > 0 { posCount += 1 } else { negCount += 1 }
            }
        }
        if negCount > posCount {
            refinedN = -refinedN
        }

        return DetectedPlane(
            point: centroid,
            normal: refinedN,
            inlierCount: inlierIdx.count,
            inlierRatio: Float(inlierIdx.count) / Float(nPts)
        )
    }

    static func planeCutVertexMask(mesh: MeshData,
                                   plane: DetectedPlane,
                                   offsetMeters: Float,
                                   invert: Bool) -> [Bool] {
        var cut = [Bool](repeating: false, count: mesh.vertices.count)
        for i in 0..<mesh.vertices.count {
            let sd = simd_dot(mesh.vertices[i] - plane.point, plane.normal)
            cut[i] = invert ? (sd >= offsetMeters) : (sd <= offsetMeters)
        }
        return cut
    }

    static func applyVertexKeepMask(mesh: MeshData,
                                    keepVertex: [Bool],
                                    removeIslands: Bool = true) -> MeshData {
        guard keepVertex.count == mesh.vertices.count else { return mesh }
        var keepTri = [Bool](repeating: false, count: mesh.indices.count / 3)
        for t in 0..<keepTri.count {
            let k = t * 3
            let a = Int(mesh.indices[k]), b = Int(mesh.indices[k + 1]), c = Int(mesh.indices[k + 2])
            if keepVertex[a] && keepVertex[b] && keepVertex[c] {
                keepTri[t] = true
            }
        }
        return applyTriangleKeepMask(mesh: mesh, keepTriangle: keepTri, removeIslands: removeIslands)
    }

    static func applyTriangleKeepMask(mesh: MeshData,
                                      keepTriangle: [Bool],
                                      removeIslands: Bool = true) -> MeshData {
        let triCount = mesh.indices.count / 3
        guard keepTriangle.count == triCount else { return mesh }

        var remap = [Int32](repeating: -1, count: mesh.vertices.count)
        var outV: [SIMD3<Float>] = []
        var outN: [SIMD3<Float>] = []
        var outI: [Int32] = []
        outV.reserveCapacity(mesh.vertices.count)
        outN.reserveCapacity(mesh.normals.count)
        outI.reserveCapacity(mesh.indices.count)

        for t in 0..<triCount where keepTriangle[t] {
            let base = t * 3
            for o in 0..<3 {
                let oldIdx = Int(mesh.indices[base + o])
                if remap[oldIdx] < 0 {
                    remap[oldIdx] = Int32(outV.count)
                    outV.append(mesh.vertices[oldIdx])
                    outN.append(oldIdx < mesh.normals.count ? mesh.normals[oldIdx] : SIMD3<Float>(0, 0, 1))
                }
                outI.append(remap[oldIdx])
            }
        }

        guard !outI.isEmpty else { return MeshData() }
        let cleaned = MeshData(vertices: outV, normals: outN, indices: outI)
        return removeIslands ? TSDFMesher.removeSmallIslands(cleaned) : cleaned
    }

    static func pointInPolygon2D(_ pt: CGPoint, polygon: [CGPoint]) -> Bool {
        let n = polygon.count
        guard n >= 3 else { return false }
        var inside = false
        var j = n - 1
        for i in 0..<n {
            let pi = polygon[i]
            let pj = polygon[j]
            let intersects = ((pi.y > pt.y) != (pj.y > pt.y))
                && (pt.x < (pj.x - pi.x) * (pt.y - pi.y) / ((pj.y - pi.y) + 1e-9) + pi.x)
            if intersects { inside.toggle() }
            j = i
        }
        return inside
    }

    private struct DirectedEdge: Hashable {
        let u: Int32
        let v: Int32
    }

    /// Tự động phát hiện và vá các lỗ thủng nhỏ (theo đường chéo bounding box của viền lỗ).
    /// Bỏ qua viền hở lớn (như đáy vật thể quét đặt trên bàn) để không bịt kín sai.
    static func fillSmallHoles(mesh: MeshData,
                               maxHoleDiameterMM: Float = 15.0,
                               smoothPatch: Bool = true) -> (mesh: MeshData, filledCount: Int) {
        let vCount = mesh.vertices.count
        let iCount = mesh.indices.count
        guard vCount >= 3, iCount >= 9 else { return (mesh, 0) }

        var edgeSet = Set<DirectedEdge>()
        edgeSet.reserveCapacity(iCount)
        var k = 0
        while k + 2 < iCount {
            let a = mesh.indices[k]
            let b = mesh.indices[k + 1]
            let c = mesh.indices[k + 2]
            if a != b && b != c && c != a {
                edgeSet.insert(DirectedEdge(u: a, v: b))
                edgeSet.insert(DirectedEdge(u: b, v: c))
                edgeSet.insert(DirectedEdge(u: c, v: a))
            }
            k += 3
        }

        // Các cạnh biên (u->v) không có cạnh ngược (v->u)
        var outgoing: [Int32: [Int32]] = [:]
        for e in edgeSet {
            if !edgeSet.contains(DirectedEdge(u: e.v, v: e.u)) {
                outgoing[e.u, default: []].append(e.v)
            }
        }
        guard !outgoing.isEmpty else { return (mesh, 0) }

        var visitedEdges = Set<DirectedEdge>()
        var loops: [[Int32]] = []
        for (startU, nexts) in outgoing {
            for startV in nexts {
                let firstEdge = DirectedEdge(u: startU, v: startV)
                if visitedEdges.contains(firstEdge) { continue }
                var loop: [Int32] = [startU]
                var cur = startV
                visitedEdges.insert(firstEdge)
                var guardCount = 0
                var closed = false
                while guardCount < 600 {
                    guardCount += 1
                    if cur == startU {
                        closed = true
                        break
                    }
                    loop.append(cur)
                    guard let cands = outgoing[cur] else { break }
                    guard let nxt = cands.first(where: { !visitedEdges.contains(DirectedEdge(u: cur, v: $0)) }) else { break }
                    visitedEdges.insert(DirectedEdge(u: cur, v: nxt))
                    cur = nxt
                }
                if closed && loop.count >= 3 {
                    loops.append(loop)
                }
            }
        }
        guard !loops.isEmpty else { return (mesh, 0) }

        let maxDiagM = max(0.002, maxHoleDiameterMM / 1000.0)
        var out = mesh
        var filledCount = 0
        var interiorRangeList: [(range: Range<Int>, rim: [Int], adj: [[Int]])] = []

        for loop in loops {
            var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            var sum = SIMD3<Float>()
            var valid = true
            for vi32 in loop {
                let vi = Int(vi32)
                guard vi >= 0 && vi < out.vertices.count else { valid = false; break }
                let p = out.vertices[vi]
                guard p.x.isFinite && p.y.isFinite && p.z.isFinite else { valid = false; break }
                minP = simd_min(minP, p)
                maxP = simd_max(maxP, p)
                sum += p
            }
            guard valid else { continue }
            let diag = simd_length(maxP - minP)
            guard diag.isFinite && diag <= maxDiagM else { continue }

            let n = loop.count
            let centroid = sum / Float(n)
            let startNewIdx = out.vertices.count
            let cIdx = Int32(out.vertices.count)
            out.vertices.append(centroid)
            out.normals.append(SIMD3<Float>(0, 0, 1))

            if n >= 10 {
                var midIdx: [Int32] = []
                midIdx.reserveCapacity(n)
                for i in 0..<n {
                    let pRim = out.vertices[Int(loop[i])]
                    let pMid = (pRim + centroid) * 0.5
                    midIdx.append(Int32(out.vertices.count))
                    out.vertices.append(pMid)
                    out.normals.append(SIMD3<Float>(0, 0, 1))
                }
                for i in 0..<n {
                    let j = (i + 1) % n
                    let u = loop[i]
                    let v = loop[j]
                    let mu = midIdx[i]
                    let mv = midIdx[j]
                    // Chiều ngược lại với cạnh biên (u->v) để pháp tuyến hướng ra ngoài giống mesh gốc
                    out.indices.append(v); out.indices.append(u); out.indices.append(mu)
                    out.indices.append(v); out.indices.append(mu); out.indices.append(mv)
                    out.indices.append(mv); out.indices.append(mu); out.indices.append(cIdx)
                }

                // Lập danh sách kề cho các đỉnh mới để làm mượt kiểu màng (Laplacian fairing)
                if smoothPatch {
                    let endNewIdx = out.vertices.count
                    let newCount = endNewIdx - startNewIdx
                    var localAdj = [[Int]](repeating: [], count: newCount)
                    // cIdx là chỉ số 0 trong vùng mới; midIdx[i] là chỉ số 1+i
                    for i in 0..<n {
                        let prev = (i + n - 1) % n
                        let next = (i + 1) % n
                        localAdj[0].append(Int(midIdx[i]))
                        localAdj[1 + i] = [Int(loop[i]), Int(loop[next]), Int(midIdx[prev]), Int(midIdx[next]), Int(cIdx)]
                    }
                    interiorRangeList.append((startNewIdx..<endNewIdx, loop.map { Int($0) }, localAdj))
                }
            } else {
                for i in 0..<n {
                    let u = loop[i]
                    let v = loop[(i + 1) % n]
                    out.indices.append(v); out.indices.append(u); out.indices.append(cIdx)
                }
                if smoothPatch {
                    interiorRangeList.append((startNewIdx..<(startNewIdx + 1), loop.map { Int($0) }, [loop.map { Int($0) }]))
                }
            }
            filledCount += 1
        }

        if smoothPatch && !interiorRangeList.isEmpty {
            for _ in 0..<5 {
                var nextPos = out.vertices
                for patch in interiorRangeList {
                    for (localIdx, globalIdx) in patch.range.enumerated() {
                        let nbs = patch.adj[localIdx]
                        guard !nbs.isEmpty else { continue }
                        var avg = SIMD3<Float>()
                        for nb in nbs { avg += out.vertices[nb] }
                        avg /= Float(nbs.count)
                        nextPos[globalIdx] = out.vertices[globalIdx] * 0.3 + avg * 0.7
                    }
                }
                out.vertices = nextPos
            }
        }

        if filledCount > 0 {
            CADMeshEditor.recomputeNormals(&out)
        }
        return (out, filledCount)
    }
}

enum MeshAlignEngine {
    /// Giải phép biến đổi cứng SE(3) từ >= 3 cặp điểm tương ứng (khởi tạo khung 3 điểm + tinh chỉnh Gauss-Newton).
    static func solveRigidFromPoints(src: [SIMD3<Float>], dst: [SIMD3<Float>]) -> simd_float4x4? {
        guard src.count >= 3, src.count == dst.count else { return nil }
        let n = src.count

        // Tìm 3 điểm không thẳng hàng tốt nhất để dựng khung trực chuẩn khởi tạo
        var bestArea: Float = 0
        var b0 = 0, b1 = 1, b2 = 2
        for i in 0..<(n - 2) {
            for j in (i + 1)..<(n - 1) {
                for k in (j + 1)..<n {
                    let area = simd_length(simd_cross(src[j] - src[i], src[k] - src[i]))
                    if area > bestArea {
                        bestArea = area
                        b0 = i; b1 = j; b2 = k
                    }
                }
            }
        }
        guard bestArea > 1e-6 else { return nil }

        let s0 = src[b0], s1 = src[b1], s2 = src[b2]
        let d0 = dst[b0], d1 = dst[b1], d2 = dst[b2]
        let s10 = s1 - s0, d10 = d1 - d0
        let ls = simd_length(s10), ld = simd_length(d10)
        guard ls > 1e-4, ld > 1e-4 else { return nil }

        let sx = s10 / ls
        let szRaw = simd_cross(sx, s2 - s0)
        let szLen = simd_length(szRaw)
        guard szLen > 1e-5 else { return nil }
        let sz = szRaw / szLen
        let sy = simd_cross(sz, sx)

        let dx = d10 / ld
        let dzRaw = simd_cross(dx, d2 - d0)
        let dzLen = simd_length(dzRaw)
        guard dzLen > 1e-5 else { return nil }
        let dz = dzRaw / dzLen
        let dy = simd_cross(dz, dx)

        let rs = simd_float3x3(columns: (sx, sy, sz))
        let rd = simd_float3x3(columns: (dx, dy, dz))
        let rInit = rd * rs.transpose
        let sMean = (s0 + s1 + s2) / 3.0
        let dMean = (d0 + d1 + d2) / 3.0
        let tInit = dMean - rInit * sMean

        var t = simd_float4x4(columns: (
            SIMD4<Float>(rInit.columns.0, 0),
            SIMD4<Float>(rInit.columns.1, 0),
            SIMD4<Float>(rInit.columns.2, 0),
            SIMD4<Float>(tInit, 1)
        ))

        // Tinh chỉnh trên toàn bộ các cặp điểm bằng 6 vòng SE(3) Gauss-Newton
        var A = [Double](repeating: 0, count: 42)
        for _ in 0..<6 {
            for i in 0..<42 { A[i] = 0 }
            var center = SIMD3<Float>()
            for i in 0..<n {
                let q4 = t * SIMD4<Float>(src[i], 1)
                center += SIMD3<Float>(q4.x, q4.y, q4.z)
            }
            center /= Float(n)

            for i in 0..<n {
                let q4 = t * SIMD4<Float>(src[i], 1)
                let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                let qc = q - center
                let err = q - dst[i]
                let rows: [(SIMD3<Double>, SIMD3<Double>, Double)] = [
                    (SIMD3(0.0, Double(qc.z), Double(-qc.y)), SIMD3(1.0, 0.0, 0.0), Double(err.x)),
                    (SIMD3(Double(-qc.z), 0.0, Double(qc.x)), SIMD3(0.0, 1.0, 0.0), Double(err.y)),
                    (SIMD3(Double(qc.y), Double(-qc.x), 0.0), SIMD3(0.0, 0.0, 1.0), Double(err.z))
                ]
                for (jRot, jTr, r) in rows {
                    let J = [jRot.x, jRot.y, jRot.z, jTr.x, jTr.y, jTr.z]
                    for a in 0..<6 {
                        let Ja = J[a], rowA = a * 7
                        for b in a..<6 { A[rowA + b] += Ja * J[b] }
                        A[rowA + 6] -= Ja * r
                    }
                }
            }
            guard let dxSol = solve6x6(&A, damping: 1e-6) else { break }
            let rot = SIMD3<Float>(Float(dxSol[0]), Float(dxSol[1]), Float(dxSol[2]))
            let tr = SIMD3<Float>(Float(dxSol[3]), Float(dxSol[4]), Float(dxSol[5]))
            let ang = simd_length(rot)
            if !ang.isFinite || ang > 0.6 || simd_length(tr) > 0.3 { break }
            let q = ang > 1e-7 ? simd_quatf(angle: ang, axis: rot / ang) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            var dMat = simd_float4x4(q)
            dMat.columns.3 = SIMD4<Float>(center - q.act(center) + tr, 1)
            t = dMat * t
        }
        return t
    }

    /// Coarse-to-Fine Point-to-Plane ICP dùng bảng băm voxel 3D, trọng số Huber để khớp khít < 0.5 mm.
    static func refineICP(source: MeshData,
                          target: MeshData,
                          initTransform: simd_float4x4) -> AlignmentResult? {
        guard !source.vertices.isEmpty, !target.vertices.isEmpty else { return nil }

        let tgtPts = subsample(target, maxCount: 24000)
        let srcPts = subsample(source, maxCount: 12000)
        guard tgtPts.count >= 80, srcPts.count >= 80 else { return nil }

        var t = initTransform

        // Coarse stage: 15 vòng (cell 10 mm, maxDist 25 mm, <= 6k điểm nguồn)
        let coarseGrid = buildVoxelGrid(points: tgtPts, cellSize: 0.010)
        let coarseStep = max(1, srcPts.count / 6000)
        var coarseSrc: [(p: SIMD3<Float>, n: SIMD3<Float>)] = []
        coarseSrc.reserveCapacity(min(srcPts.count, 6000))
        for i in stride(from: 0, to: srcPts.count, by: coarseStep) {
            coarseSrc.append(srcPts[i])
        }
        _ = runICPStage(
            src: coarseSrc, tgt: tgtPts, grid: coarseGrid,
            cellSize: 0.010, transform: &t,
            iters: 15, maxDistStart: 0.025, maxDistEnd: 0.014,
            minNormalDot: 0.50
        )

        // Fine stage: 20 vòng (cell 4 mm, maxDist 8 mm -> 3.8 mm, <= 12k điểm nguồn)
        let fineGrid = buildVoxelGrid(points: tgtPts, cellSize: 0.004)
        guard let finalStats = runICPStage(
            src: srcPts, tgt: tgtPts, grid: fineGrid,
            cellSize: 0.004, transform: &t,
            iters: 20, maxDistStart: 0.008, maxDistEnd: 0.0038,
            minNormalDot: 0.68
        ) else {
            return nil
        }

        guard finalStats.pairCount >= 80 else { return nil }
        return AlignmentResult(
            transform: t,
            rmsMM: finalStats.rms * 1000.0,
            inlierRatio: Float(finalStats.pairCount) / Float(srcPts.count),
            pairCount: finalStats.pairCount
        )
    }

    private static func subsample(_ mesh: MeshData, maxCount: Int) -> [(p: SIMD3<Float>, n: SIMD3<Float>)] {
        let count = mesh.vertices.count
        let step = max(1, count / maxCount)
        var out: [(SIMD3<Float>, SIMD3<Float>)] = []
        out.reserveCapacity(min(count, maxCount))
        for i in stride(from: 0, to: count, by: step) {
            let rawN = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let nLen = simd_length(rawN)
            guard nLen > 1e-5 else { continue }
            out.append((mesh.vertices[i], rawN / nLen))
        }
        return out
    }

    private static func buildVoxelGrid(points: [(p: SIMD3<Float>, n: SIMD3<Float>)],
                                       cellSize: Float) -> [SIMD3<Int32>: [Int]] {
        let inv = 1.0 / cellSize
        var grid: [SIMD3<Int32>: [Int]] = [:]
        grid.reserveCapacity(points.count)
        for (idx, pt) in points.enumerated() {
            let key = SIMD3<Int32>(
                Int32(floor(pt.p.x * inv)),
                Int32(floor(pt.p.y * inv)),
                Int32(floor(pt.p.z * inv))
            )
            grid[key, default: []].append(idx)
        }
        return grid
    }

    private static func runICPStage(src: [(p: SIMD3<Float>, n: SIMD3<Float>)],
                                    tgt: [(p: SIMD3<Float>, n: SIMD3<Float>)],
                                    grid: [SIMD3<Int32>: [Int]],
                                    cellSize: Float,
                                    transform t: inout simd_float4x4,
                                    iters: Int,
                                    maxDistStart: Float,
                                    maxDistEnd: Float,
                                    minNormalDot: Float) -> (rms: Float, pairCount: Int)? {
        let invCell = 1.0 / cellSize
        var A = [Double](repeating: 0, count: 42)
        var J = [Double](repeating: 0, count: 6)
        var lastRms: Float = 1.0
        var lastPairs = 0

        var pairs: [(q: SIMD3<Float>, tp: SIMD3<Float>, tn: SIMD3<Float>, r: Float)] = []
        pairs.reserveCapacity(src.count)

        for iter in 0..<iters {
            let maxDist = iter < (iters / 2) ? maxDistStart : maxDistEnd
            let maxDist2 = maxDist * maxDist
            let huberDelta = max(0.001, maxDist * 0.35)

            pairs.removeAll(keepingCapacity: true)
            var center = SIMD3<Float>()

            for s in src {
                let q4 = t * SIMD4<Float>(s.p, 1)
                let n4 = t * SIMD4<Float>(s.n, 0)
                let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                let qn = SIMD3<Float>(n4.x, n4.y, n4.z)

                let cx = Int32(floor(q.x * invCell))
                let cy = Int32(floor(q.y * invCell))
                let cz = Int32(floor(q.z * invCell))

                var bestIdx = -1
                var bestD2 = maxDist2
                for dz in Int32(-1)...1 {
                    for dy in Int32(-1)...1 {
                        for dx in Int32(-1)...1 {
                            guard let bucket = grid[SIMD3<Int32>(cx + dx, cy + dy, cz + dz)] else { continue }
                            for ti in bucket {
                                let d2 = simd_length_squared(q - tgt[ti].p)
                                if d2 < bestD2 && simd_dot(qn, tgt[ti].n) > minNormalDot {
                                    bestD2 = d2
                                    bestIdx = ti
                                }
                            }
                        }
                    }
                }
                if bestIdx >= 0 {
                    let tp = tgt[bestIdx].p
                    let tn = tgt[bestIdx].n
                    let r = simd_dot(q - tp, tn)
                    pairs.append((q, tp, tn, r))
                    center += q
                }
            }

            let count = pairs.count
            guard count >= 60 else { return nil }
            center /= Float(count)

            for i in 0..<42 { A[i] = 0 }
            var err2: Double = 0
            for pr in pairs {
                let c = simd_cross(pr.q - center, pr.tn)
                J[0] = Double(c.x); J[1] = Double(c.y); J[2] = Double(c.z)
                J[3] = Double(pr.tn.x); J[4] = Double(pr.tn.y); J[5] = Double(pr.tn.z)
                let rD = Double(pr.r)
                let absR = abs(pr.r)
                let w = Double(absR <= huberDelta ? 1.0 : (huberDelta / absR))
                err2 += rD * rD
                for a in 0..<6 {
                    let wJa = w * J[a]
                    let rowA = a * 7
                    for b in a..<6 { A[rowA + b] += wJa * J[b] }
                    A[rowA + 6] -= wJa * rD
                }
            }

            lastRms = Float((err2 / Double(count)).squareRoot())
            lastPairs = count

            guard let dxSol = solve6x6(&A, damping: 1e-5) else { break }
            let rot = SIMD3<Float>(Float(dxSol[0]), Float(dxSol[1]), Float(dxSol[2]))
            let tr = SIMD3<Float>(Float(dxSol[3]), Float(dxSol[4]), Float(dxSol[5]))
            let ang = simd_length(rot)
            let trLen = simd_length(tr)
            if !ang.isFinite || !trLen.isFinite || ang > 0.4 || trLen > 0.15 { break }

            let q = ang > 1e-7 ? simd_quatf(angle: ang, axis: rot / ang) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            var dMat = simd_float4x4(q)
            dMat.columns.3 = SIMD4<Float>(center - q.act(center) + tr, 1)
            t = dMat * t

            if ang < 1e-4 && trLen < 5e-5 { break }
        }

        return lastPairs >= 60 ? (lastRms, lastPairs) : nil
    }

    private static func solve6x6(_ A: inout [Double], damping: Double) -> [Double]? {
        for a in 0..<6 {
            for b in 0..<a { A[a * 7 + b] = A[b * 7 + a] }
        }
        for i in 0..<6 {
            A[i * 7 + i] += damping
            let pivot = A[i * 7 + i]
            guard abs(pivot) > 1e-12 else { return nil }
            for r in 0..<6 where r != i {
                let f = A[r * 7 + i] / pivot
                for c in i..<7 { A[r * 7 + c] -= f * A[i * 7 + c] }
            }
        }
        return [A[6] / A[0], A[13] / A[8], A[20] / A[16], A[27] / A[24], A[34] / A[32], A[41] / A[40]]
    }
}

enum MeshMergeEngine {
    private static let hashBuckets = 262144
    private static let hashMask = 262143
    private static let maxBlocks = 65536
    private static let chunkBlocks = 2048

    /// Hòa lưới nhiều bản quét đã căn chỉnh bằng Sparse TSDF Re-Fusion (tái sử dụng TSDFMesher.extractSparseMesh).
    static func fuseMeshes(_ items: [(mesh: MeshData, transform: simd_float4x4)],
                           voxelSize: Float = 0.00135) -> MeshData {
        guard !items.isEmpty else { return MeshData() }
        let trunc = max(voxelSize * 3.0, 0.0036)
        let invVoxel = 1.0 / voxelSize
        let invTrunc = 1.0 / trunc
        let tangMax2 = (voxelSize * 1.65) * (voxelSize * 1.65)
        let invInt16: Float = 1.0 / 32767.0

        var hashTable = [SIMD4<Int32>](repeating: SIMD4<Int32>(0, 0, 0, -1), count: hashBuckets)
        var blockCoords: [SIMD4<Int32>] = []
        blockCoords.reserveCapacity(chunkBlocks)
        var sdfPool = [Int16](repeating: 32767, count: chunkBlocks * 512)
        var weightPool = [UInt8](repeating: 0, count: chunkBlocks * 512)
        var blockCount = 0

        func getOrAllocBlock(_ bx: Int32, _ by: Int32, _ bz: Int32) -> Int {
            var slot = Int(((UInt32(bitPattern: bx) &* 73856093)
                ^ (UInt32(bitPattern: by) &* 19349663)
                ^ (UInt32(bitPattern: bz) &* 83492791)) & UInt32(hashMask))
            for _ in 0..<64 {
                let entry = hashTable[slot]
                if entry.w >= 0 {
                    if entry.x == bx && entry.y == by && entry.z == bz {
                        return Int(entry.w)
                    }
                    slot = (slot + 1) & hashMask
                } else {
                    guard blockCount < maxBlocks else { return -1 }
                    let ptr = blockCount
                    blockCount += 1
                    if ptr * 512 >= sdfPool.count {
                        sdfPool.append(contentsOf: repeatElement(Int16(32767), count: chunkBlocks * 512))
                        weightPool.append(contentsOf: repeatElement(UInt8(0), count: chunkBlocks * 512))
                    }
                    blockCoords.append(SIMD4<Int32>(bx, by, bz, 0))
                    hashTable[slot] = SIMD4<Int32>(bx, by, bz, Int32(ptr))
                    return ptr
                }
            }
            return -1
        }

        @inline(__always)
        func splat(_ pW: SIMD3<Float>, _ nW: SIMD3<Float>, _ wAdd: Float) {
            let cgx = Int32(floor(pW.x * invVoxel))
            let cgy = Int32(floor(pW.y * invVoxel))
            let cgz = Int32(floor(pW.z * invVoxel))
            for dz in Int32(-2)...2 {
                let gz = cgz + dz
                let vz = (Float(gz) + 0.5) * voxelSize
                let bz = gz >> 3
                let lz = Int(gz & 7) << 6
                for dy in Int32(-2)...2 {
                    let gy = cgy + dy
                    let vy = (Float(gy) + 0.5) * voxelSize
                    let by = gy >> 3
                    let ly = Int(gy & 7) << 3
                    for dx in Int32(-2)...2 {
                        let gx = cgx + dx
                        let vx = (Float(gx) + 0.5) * voxelSize
                        let diff = SIMD3<Float>(vx - pW.x, vy - pW.y, vz - pW.z)
                        let signedD = simd_dot(diff, nW)
                        if abs(signedD) > trunc { continue }
                        let tang = diff - nW * signedD
                        if simd_length_squared(tang) > tangMax2 { continue }

                        let bx = gx >> 3
                        let ptr = getOrAllocBlock(bx, by, bz)
                        if ptr < 0 { continue }
                        let vIdx = ptr * 512 + (lz | ly | Int(gx & 7))
                        let oldW = Float(weightPool[vIdx])
                        let oldSdf = Float(sdfPool[vIdx]) * invInt16
                        let tsdf = max(-1.0, min(1.0, signedD * invTrunc))
                        let totalW = oldW + wAdd
                        let newSdf = oldW > 0 ? ((oldSdf * oldW + tsdf * wAdd) / totalW) : tsdf
                        sdfPool[vIdx] = Int16(max(-32767.0, min(32767.0, (newSdf * 32767.0).rounded())))
                        weightPool[vIdx] = UInt8(min(250.0, totalW))
                    }
                }
            }
        }

        let edgeMidThresh = voxelSize * 1.4
        let edgeDenseThresh = voxelSize * 2.4

        for item in items {
            let mesh = item.mesh
            let xf = item.transform
            let vCount = mesh.vertices.count
            guard vCount > 0 else { continue }

            var worldV = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
            var worldN = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 1), count: vCount)
            var validN = [Bool](repeating: false, count: vCount)

            for i in 0..<vCount {
                let p4 = xf * SIMD4<Float>(mesh.vertices[i], 1)
                worldV[i] = SIMD3<Float>(p4.x, p4.y, p4.z)
                let rawN = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
                let n4 = xf * SIMD4<Float>(rawN, 0)
                let nv = SIMD3<Float>(n4.x, n4.y, n4.z)
                let nLen = simd_length(nv)
                if nLen > 1e-5 {
                    worldN[i] = nv / nLen
                    validN[i] = true
                    splat(worldV[i], worldN[i], 2.0)
                }
            }

            // Nội suy thêm tâm/trung điểm cạnh cho tam giác lớn hơn ô voxel để tránh hở lỗ
            for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                let i0 = Int(mesh.indices[k]), i1 = Int(mesh.indices[k + 1]), i2 = Int(mesh.indices[k + 2])
                guard validN[i0], validN[i1], validN[i2] else { continue }
                let p0 = worldV[i0], p1 = worldV[i1], p2 = worldV[i2]
                let e01 = simd_distance(p0, p1)
                let e12 = simd_distance(p1, p2)
                let e02 = simd_distance(p0, p2)
                let maxEdge = max(e01, max(e12, e02))
                if maxEdge > edgeMidThresh {
                    let fnRaw = simd_cross(p1 - p0, p2 - p0)
                    let fnLen = simd_length(fnRaw)
                    guard fnLen > 1e-7 else { continue }
                    let fn = fnRaw / fnLen
                    splat((p0 + p1 + p2) / 3.0, fn, 1.5)
                    if maxEdge > edgeDenseThresh {
                        if e01 > edgeMidThresh { splat(0.5 * (p0 + p1), fn, 1.0) }
                        if e12 > edgeMidThresh { splat(0.5 * (p1 + p2), fn, 1.0) }
                        if e02 > edgeMidThresh { splat(0.5 * (p0 + p2), fn, 1.0) }
                    }
                }
            }
        }

        guard blockCount > 0 else { return MeshData() }
        let snap = SparseTSDFSnapshot(
            voxelSize: voxelSize,
            blockCount: blockCount,
            hashTable: hashTable,
            blockCoords: blockCoords,
            sdfPool: sdfPool,
            weightPool: weightPool
        )
        let merged = TSDFMesher.extractSparseMesh(from: snap, minWeight: 2, smoothPasses: 1)
        return TSDFMesher.removeSmallIslands(merged)
    }
}
