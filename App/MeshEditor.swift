import Foundation
import UIKit
import simd

/// Phép chiếu pinhole của camera xem 3D (đo trực tiếp từ SCNView)
struct CameraProjection {
    var viewMat: simd_float4x4   // thế giới SceneKit -> camera
    var cx: Float
    var cy: Float
    var fx: Float
    var fy: Float
}

enum GeometryToolKind {
    case plane, line, curve, circle, cylinder, sphere
}

/// Bộ công cụ hậu kỳ kiểu Creality Scan / Elegoo Scan
enum MeshEditor {

    // MARK: - Tiện ích chung

    @inline(__always)
    static func edgeKey(_ a: Int32, _ b: Int32) -> UInt64 {
        let lo = UInt64(UInt32(min(a, b))), hi = UInt64(UInt32(max(a, b)))
        return (hi << 32) | lo
    }

    static func adjacency(_ mesh: MeshData) -> [[Int32]] {
        var adj = [[Int32]](repeating: [], count: mesh.vertices.count)
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = mesh.indices[k], b = mesh.indices[k + 1], c = mesh.indices[k + 2]
            adj[Int(a)].append(b); adj[Int(a)].append(c)
            adj[Int(b)].append(a); adj[Int(b)].append(c)
            adj[Int(c)].append(a); adj[Int(c)].append(b)
        }
        return adj
    }

    static func edgeCounts(_ mesh: MeshData) -> [UInt64: Int32] {
        var counts: [UInt64: Int32] = [:]
        counts.reserveCapacity(mesh.indices.count)
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = mesh.indices[k], b = mesh.indices[k + 1], c = mesh.indices[k + 2]
            counts[edgeKey(a, b), default: 0] += 1
            counts[edgeKey(b, c), default: 0] += 1
            counts[edgeKey(c, a), default: 0] += 1
        }
        return counts
    }

    static func boundaryFlags(_ mesh: MeshData) -> [Bool] {
        var flags = [Bool](repeating: false, count: mesh.vertices.count)
        for (k, c) in edgeCounts(mesh) where c == 1 {
            flags[Int(UInt32(truncatingIfNeeded: k & 0xFFFF_FFFF))] = true
            flags[Int(UInt32(truncatingIfNeeded: k >> 32))] = true
        }
        return flags
    }

    /// Giữ các tam giác có keep[t] == true, nén lại đỉnh không dùng
    static func compact(_ mesh: MeshData, keep: [Bool]) -> MeshData {
        var remap = [Int32](repeating: -1, count: mesh.vertices.count)
        var out = MeshData()
        out.vertices.reserveCapacity(mesh.vertices.count)
        out.normals.reserveCapacity(mesh.vertices.count)
        out.indices.reserveCapacity(mesh.indices.count)
        for t in 0..<keep.count where keep[t] {
            for j in 0..<3 {
                let v = Int(mesh.indices[t * 3 + j])
                if remap[v] < 0 {
                    remap[v] = Int32(out.vertices.count)
                    out.vertices.append(mesh.vertices[v])
                    out.normals.append(v < mesh.normals.count ? mesh.normals[v] : SIMD3<Float>(0, 0, 1))
                }
                out.indices.append(remap[v])
            }
        }
        TSDFMesher.recomputeNormals(&out)
        return out
    }

    static func selectedTriangleMask(mesh: MeshData, selectedVertices: Set<Int>) -> [Bool] {
        let triCount = mesh.indices.count / 3
        var mask = [Bool](repeating: false, count: triCount)
        if selectedVertices.isEmpty { return mask }
        var flag = [Bool](repeating: false, count: mesh.vertices.count)
        for i in selectedVertices where i < flag.count { flag[i] = true }
        for t in 0..<triCount {
            var c = 0
            if flag[Int(mesh.indices[t * 3])] { c += 1 }
            if flag[Int(mesh.indices[t * 3 + 1])] { c += 1 }
            if flag[Int(mesh.indices[t * 3 + 2])] { c += 1 }
            mask[t] = c >= 2
        }
        return mask
    }

    // MARK: - Khoanh chọn Lasso

    private static func pointInPolygon(_ x: Float, _ y: Float, _ poly: [SIMD2<Float>]) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let pi = poly[i], pj = poly[j]
            if (pi.y > y) != (pj.y > y) {
                let xCross = (pj.x - pi.x) * (y - pi.y) / (pj.y - pi.y) + pi.x
                if x < xCross { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    static func lassoSelect(mesh: MeshData, lasso: [CGPoint], viewport: CGSize, cam: CameraProjection,
                            flip: (SIMD3<Float>) -> SIMD3<Float>, offsetScn: SIMD3<Float>,
                            frontOnly: Bool, subtract: Bool, current: Set<Int>) -> Set<Int> {
        guard lasso.count >= 3, !mesh.vertices.isEmpty else { return current }
        let poly: [SIMD2<Float>] = lasso.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
        var minP = poly[0], maxP = poly[0]
        for p in poly { minP = simd_min(minP, p); maxP = simd_max(maxP, p) }

        let vCount = mesh.vertices.count
        var sxA = [Float](repeating: 0, count: vCount)
        var syA = [Float](repeating: 0, count: vCount)
        var dA = [Float](repeating: -1, count: vCount)
        for i in 0..<vCount {
            let p = flip(mesh.vertices[i]) + offsetScn
            let q = cam.viewMat * SIMD4<Float>(p, 1)
            let depth = -q.z
            guard depth > 0.005 else { continue }
            dA[i] = depth
            sxA[i] = cam.cx + cam.fx * (q.x / depth)
            syA[i] = cam.cy + cam.fy * (q.y / depth)
        }

        // Z-buffer thô 6 pt để chỉ chọn mặt trước
        let cell: Float = 6
        let gw = max(1, Int(Float(viewport.width) / cell) + 2)
        let gh = max(1, Int(Float(viewport.height) / cell) + 2)
        var zGrid = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)
        @inline(__always)
        func splat(_ x: Float, _ y: Float, _ d: Float) {
            let gx = Int(x / cell), gy = Int(y / cell)
            guard gx >= 0, gy >= 0, gx < gw, gy < gh else { return }
            let idx = gy * gw + gx
            if d < zGrid[idx] { zGrid[idx] = d }
        }
        if frontOnly {
            for i in 0..<vCount where dA[i] > 0 { splat(sxA[i], syA[i], dA[i]) }
            for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = Int(mesh.indices[k]), b = Int(mesh.indices[k + 1]), c = Int(mesh.indices[k + 2])
                guard dA[a] > 0, dA[b] > 0, dA[c] > 0 else { continue }
                splat((sxA[a] + sxA[b] + sxA[c]) / 3, (syA[a] + syA[b] + syA[c]) / 3, (dA[a] + dA[b] + dA[c]) / 3)
                splat((sxA[a] + sxA[b]) / 2, (syA[a] + syA[b]) / 2, (dA[a] + dA[b]) / 2)
                splat((sxA[b] + sxA[c]) / 2, (syA[b] + syA[c]) / 2, (dA[b] + dA[c]) / 2)
                splat((sxA[c] + sxA[a]) / 2, (syA[c] + syA[a]) / 2, (dA[c] + dA[a]) / 2)
            }
        }
        @inline(__always)
        func visible(_ i: Int) -> Bool {
            let gx = Int(sxA[i] / cell), gy = Int(syA[i] / cell)
            var localMin = Float.greatestFiniteMagnitude
            for oy in -1...1 {
                for ox in -1...1 {
                    let x = gx + ox, y = gy + oy
                    guard x >= 0, y >= 0, x < gw, y < gh else { continue }
                    localMin = min(localMin, zGrid[y * gw + x])
                }
            }
            return dA[i] <= localMin + 0.006
        }

        // Xác định chiều pháp tuyến (hướng ra ngoài hay vào trong) bằng thống kê các đỉnh thấy được
        var normalSign: Float = 1
        if frontOnly {
            var pos = 0, neg = 0
            var i = 0
            while i < vCount {
                if dA[i] > 0 && i < mesh.normals.count && visible(i) {
                    let n4 = cam.viewMat * SIMD4<Float>(flip(mesh.normals[i]), 0)
                    if n4.z >= 0 { pos += 1 } else { neg += 1 }
                }
                i += 7
            }
            if neg > pos { normalSign = -1 }
        }

        var result = current
        for i in 0..<vCount where dA[i] > 0 {
            let x = sxA[i], y = syA[i]
            guard x >= minP.x, x <= maxP.x, y >= minP.y, y <= maxP.y else { continue }
            if frontOnly {
                guard visible(i) else { continue }
                if i < mesh.normals.count {
                    let n4 = cam.viewMat * SIMD4<Float>(flip(mesh.normals[i]), 0)
                    guard n4.z * normalSign > -0.15 else { continue }
                }
            }
            guard pointInPolygon(x, y, poly) else { continue }
            if subtract { result.remove(i) } else { result.insert(i) }
        }
        return result
    }

    // MARK: - Xóa nhiễu

    static func deleteSelection(_ mesh: MeshData, selectedVertices: Set<Int>, keepSelectedOnly: Bool) -> (MeshData, Int) {
        let mask = selectedTriangleMask(mesh: mesh, selectedVertices: selectedVertices)
        let keep: [Bool] = mask.map { keepSelectedOnly ? $0 : !$0 }
        let removed = keep.filter { !$0 }.count
        if removed == 0 { return (mesh, 0) }
        return (compact(mesh, keep: keep), removed)
    }

    static func removeIsolatedNoise(_ mesh: MeshData) -> (MeshData, Int) {
        let vCount = mesh.vertices.count
        guard vCount > 0 else { return (mesh, 0) }
        var parent = Array(0..<vCount)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { parent[r] = parent[parent[r]]; r = parent[r] }
            return r
        }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = find(Int(mesh.indices[k])), b = find(Int(mesh.indices[k + 1])), c = find(Int(mesh.indices[k + 2]))
            if a != b { parent[b] = a }
            let a2 = find(a)
            if a2 != c { parent[c] = a2 }
        }
        var size = [Int](repeating: 0, count: vCount)
        for i in 0..<vCount { size[find(i)] += 1 }
        var largest = 0
        for s in size where s > largest { largest = s }
        let minKeep = max(120, largest / 6)
        let triCount = mesh.indices.count / 3
        var keep = [Bool](repeating: true, count: triCount)
        var removed = 0
        for t in 0..<triCount {
            let r = find(Int(mesh.indices[t * 3]))
            if size[r] < minKeep && size[r] < largest {
                keep[t] = false
                removed += 1
            }
        }
        if removed == 0 { return (mesh, 0) }
        return (compact(mesh, keep: keep), removed)
    }

    // MARK: - Vá lỗ / Làm kín

    static func fillHoles(_ mesh: MeshData, selectedVertices: Set<Int>) -> (MeshData, Int) {
        guard !mesh.indices.isEmpty else { return (mesh, 0) }
        let counts = edgeCounts(mesh)

        // Nửa cạnh biên của lỗ (đảo chiều so với tam giác sẵn có)
        var halfEdges: [(Int32, Int32)] = []
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let tri = [mesh.indices[k], mesh.indices[k + 1], mesh.indices[k + 2]]
            for j in 0..<3 {
                let a = tri[j], b = tri[(j + 1) % 3]
                if counts[edgeKey(a, b)] == 1 { halfEdges.append((b, a)) }
            }
        }
        if halfEdges.isEmpty { return (mesh, 0) }

        var outgoing: [Int32: [Int]] = [:]
        for (h, e) in halfEdges.enumerated() { outgoing[e.0, default: []].append(h) }
        var visited = [Bool](repeating: false, count: halfEdges.count)
        var loops: [[Int32]] = []
        for h in 0..<halfEdges.count where !visited[h] {
            var loop: [Int32] = []
            var cur = h
            let start = halfEdges[h].0
            var closed = false
            while true {
                visited[cur] = true
                loop.append(halfEdges[cur].0)
                let end = halfEdges[cur].1
                if end == start { closed = true; break }
                if loop.count > 4000 { break }
                guard let outs = outgoing[end], let nxt = outs.first(where: { !visited[$0] }) else { break }
                cur = nxt
            }
            if closed && loop.count >= 3 { loops.append(loop) }
        }
        if loops.isEmpty { return (mesh, 0) }

        var targets: [[Int32]] = []
        if !selectedVertices.isEmpty {
            for loop in loops where loop.count <= 600 {
                let inside = loop.filter { selectedVertices.contains(Int($0)) }.count
                if inside >= 2 || Float(inside) >= 0.2 * Float(loop.count) { targets.append(loop) }
            }
        } else {
            let total = loops.reduce(0) { $0 + $1.count }
            var largestIdx = -1, largestCount = 0
            for (i, l) in loops.enumerated() where l.count > largestCount { largestCount = l.count; largestIdx = i }
            for (i, l) in loops.enumerated() {
                if i == largestIdx && (l.count > 160 || l.count > total / 2) { continue }
                if l.count <= 160 { targets.append(l) }
            }
        }
        if targets.isEmpty { return (mesh, 0) }

        var verts = mesh.vertices
        var tris = mesh.indices
        var newVerts: [Int] = []

        for loop in targets {
            fillLoop(loop, verts: &verts, tris: &tris, newVerts: &newVerts)
        }

        var out = MeshData(vertices: verts,
                           normals: mesh.normals + [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 1), count: verts.count - mesh.vertices.count),
                           indices: tris)

        // Làm mượt miếng vá như sáp: màng Laplacian rồi song-Laplacian khớp độ cong viền
        if !newVerts.isEmpty {
            let adj = adjacency(out)
            for _ in 0..<20 {
                var next = out.vertices
                for i in newVerts where !adj[i].isEmpty {
                    var s = SIMD3<Float>()
                    for j in adj[i] { s += out.vertices[Int(j)] }
                    let avg = s / Float(adj[i].count)
                    next[i] = out.vertices[i] + 0.6 * (avg - out.vertices[i])
                }
                out.vertices = next
            }
            var region = Set<Int>(newVerts)
            for i in newVerts { for j in adj[i] { region.insert(Int(j)) } }
            let regionList = Array(region)
            var lap = [SIMD3<Float>](repeating: SIMD3<Float>(), count: out.vertices.count)
            for _ in 0..<6 {
                for i in regionList where !adj[i].isEmpty {
                    var s = SIMD3<Float>()
                    for j in adj[i] { s += out.vertices[Int(j)] }
                    lap[i] = s / Float(adj[i].count) - out.vertices[i]
                }
                var next = out.vertices
                for i in newVerts where !adj[i].isEmpty {
                    var s = SIMD3<Float>()
                    for j in adj[i] { s += lap[Int(j)] }
                    let l2 = s / Float(adj[i].count) - lap[i]
                    next[i] = out.vertices[i] - 0.2 * l2
                }
                out.vertices = next
            }
        }
        TSDFMesher.recomputeNormals(&out)
        return (out, targets.count)
    }

    private static func fillLoop(_ loop: [Int32], verts: inout [SIMD3<Float>], tris: inout [Int32], newVerts: inout [Int]) {
        var perim: Float = 0
        for i in 0..<loop.count {
            perim += simd_distance(verts[Int(loop[i])], verts[Int(loop[(i + 1) % loop.count])])
        }
        let h = max(Float(0.0010), min(Float(0.0025), perim / Float(loop.count)))

        func zip(_ O: [Int32], _ I: [Int32]) {
            let m = O.count, n = I.count
            var i = 0, j = 0
            while i < m || j < n {
                let o0 = O[i % m], o1 = O[(i + 1) % m]
                let i0 = I[j % n], i1 = I[(j + 1) % n]
                let advOuter: Bool
                if i >= m {
                    advOuter = false
                } else if j >= n {
                    advOuter = true
                } else {
                    advOuter = simd_length_squared(verts[Int(o1)] - verts[Int(i0)])
                        <= simd_length_squared(verts[Int(o0)] - verts[Int(i1)])
                }
                if advOuter {
                    tris.append(contentsOf: [o0, o1, i0]); i += 1
                } else {
                    tris.append(contentsOf: [o0, i1, i0]); j += 1
                }
            }
        }

        var ring = loop
        var iter = 0
        while ring.count > 6 && iter < 80 {
            iter += 1
            let pts = ring.map { verts[Int($0)] }
            var c = SIMD3<Float>()
            for p in pts { c += p }
            c /= Float(pts.count)
            var avgR: Float = 0
            for p in pts { avgR += simd_distance(p, c) }
            avgR /= Float(pts.count)
            if avgR < 1.5 * h { break }
            let s = h / avgR

            var cum = [Float](repeating: 0, count: pts.count + 1)
            for i in 0..<pts.count { cum[i + 1] = cum[i] + simd_distance(pts[i], pts[(i + 1) % pts.count]) }
            let per = cum[pts.count]
            guard per > 1e-6 else { break }
            let nInner = max(3, min(ring.count - 1, Int((per * (1 - s) / h).rounded())))

            var inner: [Int32] = []
            var seg = 0
            for k in 0..<nInner {
                let target = per * Float(k) / Float(nInner)
                while seg < pts.count - 1 && cum[seg + 1] < target { seg += 1 }
                let segLen = cum[seg + 1] - cum[seg]
                let t = segLen > 1e-9 ? (target - cum[seg]) / segLen : 0
                let p = pts[seg] + (pts[(seg + 1) % pts.count] - pts[seg]) * t
                let q = p + (c - p) * s
                inner.append(Int32(verts.count))
                newVerts.append(verts.count)
                verts.append(q)
            }
            zip(ring, inner)
            ring = inner
        }

        var c = SIMD3<Float>()
        for v in ring { c += verts[Int(v)] }
        c /= Float(ring.count)
        let ci = Int32(verts.count)
        newVerts.append(verts.count)
        verts.append(c)
        for i in 0..<ring.count {
            tris.append(contentsOf: [ring[i], ring[(i + 1) % ring.count], ci])
        }
    }

    // MARK: - Đại số tuyến tính (Double)

    /// Trị riêng / vector riêng ma trận đối xứng 3x3, sắp xếp tăng dần
    static func jacobiEigen3x3(_ input: [[Double]]) -> ([Double], [SIMD3<Double>]) {
        var a = input
        var v: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<50 {
            var p = 0, q = 1
            var maxOff = abs(a[0][1])
            if abs(a[0][2]) > maxOff { maxOff = abs(a[0][2]); p = 0; q = 2 }
            if abs(a[1][2]) > maxOff { maxOff = abs(a[1][2]); p = 1; q = 2 }
            if maxOff < 1e-18 { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot()
            let s = t * c
            for k in 0..<3 {
                let akp = a[k][p], akq = a[k][q]
                a[k][p] = c * akp - s * akq
                a[k][q] = s * akp + c * akq
            }
            for k in 0..<3 {
                let apk = a[p][k], aqk = a[q][k]
                a[p][k] = c * apk - s * aqk
                a[q][k] = s * apk + c * aqk
            }
            for k in 0..<3 {
                let vkp = v[k][p], vkq = v[k][q]
                v[k][p] = c * vkp - s * vkq
                v[k][q] = s * vkp + c * vkq
            }
        }
        var pairs: [(Double, SIMD3<Double>)] = []
        for i in 0..<3 {
            pairs.append((a[i][i], simd_normalize(SIMD3<Double>(v[0][i], v[1][i], v[2][i]))))
        }
        pairs.sort { $0.0 < $1.0 }
        return (pairs.map { $0.0 }, pairs.map { $0.1 })
    }

    /// Khử Gauss có chọn trụ
    static func solveLinearSystem(_ A: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var m = A
        var r = b
        for col in 0..<n {
            var piv = col
            for row in (col + 1)..<max(col + 1, n) where abs(m[row][col]) > abs(m[piv][col]) { piv = row }
            if abs(m[piv][col]) < 1e-20 { return nil }
            if piv != col { m.swapAt(piv, col); r.swapAt(piv, col) }
            for row in 0..<n where row != col {
                let f = m[row][col] / m[col][col]
                if f == 0 { continue }
                for k in col..<n { m[row][k] -= f * m[col][k] }
                r[row] -= f * r[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for i in 0..<n { x[i] = r[i] / m[i][i] }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }

    @inline(__always) static func d3(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3<Double>(Double(v.x), Double(v.y), Double(v.z)) }
    @inline(__always) static func f3(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }

    /// PCA: tâm + trị riêng tăng dần + vector riêng
    static func pca(_ pts: [SIMD3<Double>]) -> (SIMD3<Double>, [Double], [SIMD3<Double>]) {
        var c = SIMD3<Double>()
        for p in pts { c += p }
        c /= Double(max(1, pts.count))
        var m: [[Double]] = [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
        for p in pts {
            let d = p - c
            m[0][0] += d.x * d.x; m[0][1] += d.x * d.y; m[0][2] += d.x * d.z
            m[1][1] += d.y * d.y; m[1][2] += d.y * d.z; m[2][2] += d.z * d.z
        }
        m[1][0] = m[0][1]; m[2][0] = m[0][2]; m[2][1] = m[1][2]
        let (vals, vecs) = jacobiEigen3x3(m)
        return (c, vals, vecs)
    }

    static func orthoBasis(_ n: SIMD3<Double>) -> (SIMD3<Double>, SIMD3<Double>) {
        let helper = abs(n.x) < 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
        let e1 = simd_normalize(simd_cross(n, helper))
        let e2 = simd_cross(n, e1)
        return (e1, e2)
    }

    /// Khớp đường tròn 2D: Kåsa đại số + Gauss-Newton hình học. Trả (tâm, bán kính, rms)
    static func fitCircle2D(_ pts: [SIMD2<Double>]) -> (SIMD2<Double>, Double, Double)? {
        guard pts.count >= 3 else { return nil }
        var A: [[Double]] = [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
        var b: [Double] = [0, 0, 0]
        for p in pts {
            let row = [p.x, p.y, 1.0]
            let rhs = -(p.x * p.x + p.y * p.y)
            for i in 0..<3 {
                for j in 0..<3 { A[i][j] += row[i] * row[j] }
                b[i] += row[i] * rhs
            }
        }
        guard let sol = solveLinearSystem(A, b) else { return nil }
        var center = SIMD2<Double>(-sol[0] / 2, -sol[1] / 2)
        let r2 = center.x * center.x + center.y * center.y - sol[2]
        guard r2 > 0 else { return nil }
        var r = r2.squareRoot()
        for _ in 0..<6 {
            var JtJ: [[Double]] = [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
            var Jtr: [Double] = [0, 0, 0]
            for p in pts {
                let d = p - center
                let len = max(1e-12, simd_length(d))
                let res = len - r
                let J = [-d.x / len, -d.y / len, -1.0]
                for i in 0..<3 {
                    for j in 0..<3 { JtJ[i][j] += J[i] * J[j] }
                    Jtr[i] -= J[i] * res
                }
            }
            guard let dx = solveLinearSystem(JtJ, Jtr) else { break }
            center += SIMD2<Double>(dx[0], dx[1])
            r += dx[2]
        }
        var err = 0.0
        for p in pts { let e = simd_length(p - center) - r; err += e * e }
        let rms = (err / Double(pts.count)).squareRoot()
        guard r.isFinite, r > 0, rms.isFinite else { return nil }
        return (center, r, rms)
    }

    // MARK: - Viền chuyển tiếp mềm

    static func featherCollar(_ mesh: inout MeshData, locked: Set<Int>, adj: [[Int32]], passes: Int = 2) {
        var ring1 = Set<Int>()
        for i in locked { for j in adj[i] where !locked.contains(Int(j)) { ring1.insert(Int(j)) } }
        var collar = ring1
        for i in ring1 { for j in adj[i] where !locked.contains(Int(j)) { collar.insert(Int(j)) } }
        let list = Array(collar)
        for _ in 0..<passes {
            var next = mesh.vertices
            for i in list where !adj[i].isEmpty {
                var s = SIMD3<Float>()
                for j in adj[i] { s += mesh.vertices[Int(j)] }
                let avg = s / Float(adj[i].count)
                next[i] = mesh.vertices[i] + 0.5 * (avg - mesh.vertices[i])
            }
            mesh.vertices = next
        }
        TSDFMesher.recomputeNormals(&mesh)
    }

    private static func relax(_ mesh: inout MeshData, movable: [Int], adj: [[Int32]], passes: Int, factor: Float) {
        for _ in 0..<passes {
            var next = mesh.vertices
            for i in movable where !adj[i].isEmpty {
                var s = SIMD3<Float>()
                for j in adj[i] { s += mesh.vertices[Int(j)] }
                next[i] = mesh.vertices[i] + factor * (s / Float(adj[i].count) - mesh.vertices[i])
            }
            mesh.vertices = next
        }
    }

    private static func mm(_ meters: Double) -> String { String(format: "%.2f", meters * 1000) }

    // MARK: - Khớp hình học CAD

    static func apply(_ kind: GeometryToolKind, mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        switch kind {
        case .plane: return fitPlane(mesh, selected: selected)
        case .line: return fitStraightEdge(mesh, selected: selected)
        case .curve: return smoothRegion(mesh, selected: selected)
        case .circle: return fitCircle(mesh, selected: selected)
        case .cylinder: return fitCylinder(mesh, selected: selected)
        case .sphere: return fitSphere(mesh, selected: selected)
        }
    }

    static func fitPlane(_ mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        guard selected.count >= 6 else { return nil }
        let ids = Array(selected)
        let pts = ids.map { d3(mesh.vertices[$0]) }
        let (c, _, vecs) = pca(pts)
        let n = vecs[0]
        var out = mesh
        var err = 0.0
        for (k, i) in ids.enumerated() {
            let d = simd_dot(pts[k] - c, n)
            err += d * d
            out.vertices[i] = f3(pts[k] - n * d)
        }
        let adj = adjacency(out)
        featherCollar(&out, locked: selected, adj: adj)
        let rms = (err / Double(ids.count)).squareRoot()
        return (out, "Đã làm phẳng (sai số cũ \(mm(rms)) mm)")
    }

    private static func planeFit(_ pts: [SIMD3<Double>]) -> (SIMD3<Double>, SIMD3<Double>) {
        let (c, _, vecs) = pca(pts)
        return (c, vecs[0])
    }

    static func fitStraightEdge(_ mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        guard selected.count >= 4 else { return nil }
        let boundary = boundaryFlags(mesh)
        let adj = adjacency(mesh)
        var out = mesh
        let selBoundary = selected.filter { boundary[$0] }

        // 1) Mép biên hở
        if selBoundary.count >= 4 {
            let ids = Array(selBoundary)
            let pts = ids.map { d3(mesh.vertices[$0]) }
            let (c, _, vecs) = pca(pts)
            let u = vecs[2]
            var err = 0.0
            for (k, i) in ids.enumerated() {
                let t = simd_dot(pts[k] - c, u)
                let proj = c + u * t
                err += simd_length_squared(pts[k] - proj)
                out.vertices[i] = f3(proj)
            }
            let interior = selected.filter { !boundary[$0] }
            relax(&out, movable: Array(interior), adj: adj, passes: 2, factor: 0.5)
            featherCollar(&out, locked: selected, adj: adj)
            return (out, "Đã nắn thẳng mép biên (sai số cũ \(mm((err / Double(ids.count)).squareRoot())) mm)")
        }

        // 2) Cạnh giao tuyến giữa 2 mặt
        let ids = Array(selected)
        let normals = ids.map { d3(mesh.normals[$0]) }
        var nA = normals[0]
        var nB = normals[0]
        var minDot = 2.0
        for n in normals { let d = simd_dot(n, nA); if d < minDot { minDot = d; nB = n } }
        var label = [Int](repeating: 0, count: ids.count)
        for _ in 0..<8 {
            var sA = SIMD3<Double>(), sB = SIMD3<Double>()
            for (k, n) in normals.enumerated() {
                if simd_dot(n, nA) >= simd_dot(n, nB) { label[k] = 0; sA += n } else { label[k] = 1; sB += n }
            }
            if simd_length(sA) > 1e-9 { nA = simd_normalize(sA) }
            if simd_length(sB) > 1e-9 { nB = simd_normalize(sB) }
        }
        let countA = label.filter { $0 == 0 }.count
        let countB = ids.count - countA
        if simd_dot(nA, nB) < 0.85 && countA >= 6 && countB >= 6 {
            var ptsA: [SIMD3<Double>] = [], ptsB: [SIMD3<Double>] = []
            var labelOf: [Int: Int] = [:]
            for (k, i) in ids.enumerated() {
                labelOf[i] = label[k]
                if label[k] == 0 { ptsA.append(d3(mesh.vertices[i])) } else { ptsB.append(d3(mesh.vertices[i])) }
            }
            let (cA, pA) = planeFit(ptsA)
            let (cB, pB) = planeFit(ptsB)
            let dir0 = simd_cross(pA, pB)
            if simd_length(dir0) > 1e-6 {
                let dir = simd_normalize(dir0)
                var cAll = SIMD3<Double>()
                for i in ids { cAll += d3(mesh.vertices[i]) }
                cAll /= Double(ids.count)
                let A: [[Double]] = [[pA.x, pA.y, pA.z], [pB.x, pB.y, pB.z], [dir.x, dir.y, dir.z]]
                let rhs = [simd_dot(pA, cA), simd_dot(pB, cB), simd_dot(dir, cAll)]
                if let sol = solveLinearSystem(A, rhs) {
                    let p0 = SIMD3<Double>(sol[0], sol[1], sol[2])
                    for i in ids {
                        let p = d3(mesh.vertices[i])
                        let lab = labelOf[i] ?? 0
                        var spine = false
                        for j in adj[i] {
                            if let lj = labelOf[Int(j)], lj != lab { spine = true; break }
                        }
                        if spine {
                            out.vertices[i] = f3(p0 + dir * simd_dot(p - p0, dir))
                        } else if lab == 0 {
                            out.vertices[i] = f3(p - pA * simd_dot(p - cA, pA))
                        } else {
                            out.vertices[i] = f3(p - pB * simd_dot(p - cB, pB))
                        }
                    }
                    featherCollar(&out, locked: selected, adj: adj)
                    return (out, "Đã nắn thẳng cạnh giao tuyến")
                }
            }
        }

        // 3) Dải cạnh chung: làm mượt dao động mặt cắt dọc trục chính
        let pts = ids.map { d3(mesh.vertices[$0]) }
        let (c, _, vecs) = pca(pts)
        let u = vecs[2]
        var tArr: [Int: Double] = [:]
        var wArr: [Int: SIMD3<Double>] = [:]
        for (k, i) in ids.enumerated() {
            let t = simd_dot(pts[k] - c, u)
            tArr[i] = t
            wArr[i] = pts[k] - c - u * t
        }
        for _ in 0..<6 {
            var next = wArr
            for i in ids {
                var s = wArr[i]!
                var cnt = 1.0
                for j in adj[i] { if let wj = wArr[Int(j)] { s += wj; cnt += 1 } }
                next[i] = s / cnt
            }
            wArr = next
        }
        for i in ids { out.vertices[i] = f3(c + u * tArr[i]! + wArr[i]!) }
        featherCollar(&out, locked: selected, adj: adj)
        return (out, "Đã nắn thẳng dải cạnh")
    }

    static func smoothRegion(_ mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        guard selected.count >= 4 else { return nil }
        let boundary = boundaryFlags(mesh)
        let adj = adjacency(mesh)
        let movable = selected.filter { !boundary[$0] }
        var out = mesh
        let list = Array(movable)
        for _ in 0..<6 {
            relax(&out, movable: list, adj: adj, passes: 1, factor: 0.45)
            relax(&out, movable: list, adj: adj, passes: 1, factor: -0.472)
        }
        featherCollar(&out, locked: selected, adj: adj)
        return (out, "Đã làm mượt mặt cong (\(selected.count) điểm)")
    }

    static func fitCircle(_ mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        guard selected.count >= 6 else { return nil }
        let boundary = boundaryFlags(mesh)
        let adj = adjacency(mesh)
        let selBoundary = selected.filter { boundary[$0] }
        var rim: [Int]
        if selBoundary.count >= 6 {
            rim = Array(selBoundary)
        } else {
            rim = Array(selected.filter { i in adj[i].contains { !selected.contains(Int($0)) } })
        }
        guard rim.count >= 6 else { return nil }
        let rimPts = rim.map { d3(mesh.vertices[$0]) }
        let (c, n) = planeFit(rimPts)
        let (e1, e2) = orthoBasis(n)
        let p2 = rimPts.map { SIMD2<Double>(simd_dot($0 - c, e1), simd_dot($0 - c, e2)) }
        guard let fit = fitCircle2D(p2) else { return nil }
        let (cc, r, rms) = fit
        guard r >= 0.0008, r <= 0.400 else { return nil }
        let center = c + e1 * cc.x + e2 * cc.y
        var out = mesh
        for (k, i) in rim.enumerated() {
            var d = rimPts[k] - center
            d -= n * simd_dot(d, n)
            let len = simd_length(d)
            guard len > 1e-9 else { continue }
            out.vertices[i] = f3(center + d / len * r)
        }
        if selBoundary.count < 6 {
            let rimSet = Set(rim)
            let interior = selected.filter { !rimSet.contains($0) }
            for i in interior {
                let p = d3(out.vertices[i])
                out.vertices[i] = f3(p - n * simd_dot(p - center, n))
            }
            relax(&out, movable: Array(interior), adj: adj, passes: 4, factor: 0.5)
            for i in interior {
                let p = d3(out.vertices[i])
                out.vertices[i] = f3(p - n * simd_dot(p - center, n))
            }
        }
        featherCollar(&out, locked: selected, adj: adj)
        return (out, "Hình tròn: Ø \(mm(2 * r)) mm (sai số cũ \(mm(rms)) mm)")
    }

    private static func cylinderResidual(_ pts: [SIMD3<Double>], origin: SIMD3<Double>, axis: SIMD3<Double>)
        -> (SIMD2<Double>, Double, Double, SIMD3<Double>, SIMD3<Double>)? {
        let (e1, e2) = orthoBasis(axis)
        let p2 = pts.map { SIMD2<Double>(simd_dot($0 - origin, e1), simd_dot($0 - origin, e2)) }
        guard let fit = fitCircle2D(p2) else { return nil }
        return (fit.0, fit.1, fit.2, e1, e2)
    }

    static func fitCylinder(_ mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        guard selected.count >= 12 else { return nil }
        let ids = Array(selected)
        let pts = ids.map { d3(mesh.vertices[$0]) }
        var m: [[Double]] = [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
        for i in ids {
            let n = d3(mesh.normals[i])
            for a in 0..<3 { for b in 0..<3 { m[a][b] += n[a] * n[b] } }
        }
        let (_, vecs) = jacobiEigen3x3(m)
        var axis = vecs[0]
        var origin = SIMD3<Double>()
        for p in pts { origin += p }
        origin /= Double(pts.count)

        guard var best = cylinderResidual(pts, origin: origin, axis: axis) else { return nil }
        var step = 0.06
        for _ in 0..<3 {
            let (t1, t2) = orthoBasis(axis)
            var bestAxis = axis
            for ia in -3...3 {
                for ib in -3...3 {
                    if ia == 0 && ib == 0 { continue }
                    let cand = simd_normalize(axis + t1 * (Double(ia) * step / 3) + t2 * (Double(ib) * step / 3))
                    if let res = cylinderResidual(pts, origin: origin, axis: cand), res.2 < best.2 {
                        best = res
                        bestAxis = cand
                    }
                }
            }
            axis = bestAxis
            step *= 0.35
        }
        let (cc, r, rms, e1, e2) = best
        guard r >= 0.001, r <= 0.450, rms < 0.25 * r else { return nil }
        let axisOrigin = origin + e1 * cc.x + e2 * cc.y
        var out = mesh
        for (k, i) in ids.enumerated() {
            let d = pts[k] - axisOrigin
            let t = simd_dot(d, axis)
            let radial = d - axis * t
            let len = simd_length(radial)
            guard len > 1e-9 else { continue }
            out.vertices[i] = f3(axisOrigin + axis * t + radial / len * r)
        }
        let adj = adjacency(out)
        featherCollar(&out, locked: selected, adj: adj)
        return (out, "Hình trụ: Ø \(mm(2 * r)) mm (sai số cũ \(mm(rms)) mm)")
    }

    static func fitSphere(_ mesh: MeshData, selected: Set<Int>) -> (MeshData, String)? {
        guard selected.count >= 10 else { return nil }
        let ids = Array(selected)
        let raw = ids.map { d3(mesh.vertices[$0]) }
        var c0 = SIMD3<Double>()
        for p in raw { c0 += p }
        c0 /= Double(raw.count)
        let pts = raw.map { $0 - c0 }

        var A = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
        var b = [Double](repeating: 0, count: 4)
        for p in pts {
            let row = [2 * p.x, 2 * p.y, 2 * p.z, 1.0]
            let rhs = simd_length_squared(p)
            for i in 0..<4 {
                for j in 0..<4 { A[i][j] += row[i] * row[j] }
                b[i] += row[i] * rhs
            }
        }
        guard let sol = solveLinearSystem(A, b) else { return nil }
        var center = SIMD3<Double>(sol[0], sol[1], sol[2])
        let r2 = sol[3] + simd_length_squared(center)
        guard r2 > 0 else { return nil }
        var r = r2.squareRoot()
        for _ in 0..<8 {
            var JtJ = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
            var Jtr = [Double](repeating: 0, count: 4)
            for p in pts {
                let d = p - center
                let len = max(1e-12, simd_length(d))
                let res = len - r
                let J = [-d.x / len, -d.y / len, -d.z / len, -1.0]
                for i in 0..<4 {
                    for j in 0..<4 { JtJ[i][j] += J[i] * J[j] }
                    Jtr[i] -= J[i] * res
                }
            }
            guard let dx = solveLinearSystem(JtJ, Jtr) else { break }
            center += SIMD3<Double>(dx[0], dx[1], dx[2])
            r += dx[3]
        }
        guard r.isFinite, r >= 0.001, r <= 0.450 else { return nil }
        var err = 0.0
        var out = mesh
        for (k, i) in ids.enumerated() {
            let d = pts[k] - center
            let len = simd_length(d)
            err += (len - r) * (len - r)
            guard len > 1e-9 else { continue }
            out.vertices[i] = f3(c0 + center + d / len * r)
        }
        let adj = adjacency(out)
        featherCollar(&out, locked: selected, adj: adj)
        let rms = (err / Double(ids.count)).squareRoot()
        return (out, "Hình cầu: R \(mm(r)) mm (Ø \(mm(2 * r)) mm, sai số cũ \(mm(rms)) mm)")
    }
}
