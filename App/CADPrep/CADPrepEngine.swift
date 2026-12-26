import Foundation
import CoreGraphics
import SceneKit
import UIKit
import simd

// MARK: - CAD Primitive Models

enum CADPrimitiveKind: String, CaseIterable, Identifiable, Codable {
    case plane = "Phẳng"
    case cylinder = "Trụ"
    case sphere = "Cầu"
    case cone = "Côn"

    var id: String { rawValue }

    var defaultPrefix: String {
        switch self {
        case .plane: return "Mặt"
        case .cylinder: return "Trụ"
        case .sphere: return "Cầu"
        case .cone: return "Côn"
        }
    }

    var systemImage: String {
        switch self {
        case .plane: return "square.3.layers.3d.down.right"
        case .cylinder: return "cylinder"
        case .sphere: return "globe"
        case .cone: return "cone"
        }
    }
}

enum CADAxisLock: String, CaseIterable, Identifiable {
    case free = "Tự do"
    case alignZ = "Trục Z"
    case alignX = "Trục X"
    case alignY = "Trục Y"

    var id: String { rawValue }
}

enum CADPlaneRelation: String, CaseIterable, Identifiable {
    case none = "Độc lập"
    case parallel = "Song song"
    case perpendicular = "Vuông 90°"

    var id: String { rawValue }
}

struct CADPrimitive: Identifiable, Equatable, Codable {
    var id: UUID = UUID()
    var name: String
    var kind: CADPrimitiveKind
    /// Meters: plane center, cylinder/cone mid-axis center, or sphere center
    var origin: SIMD3<Float>
    /// Unit vector: plane normal, or cylinder/cone axis (pointing from radius1 end toward radius2 end)
    var axis: SIMD3<Float>
    /// Unit tangent vector orthogonal to axis
    var uAxis: SIMD3<Float>
    /// Plane: half-extent U (m). Cylinder/Sphere: radius (m). Cone: small radius (m).
    var radius1: Float
    /// Plane: half-extent V (m). Cone: large radius (m).
    var radius2: Float
    /// Cylinder/Cone axial length (m).
    var length: Float
    var rmsMM: Float
    var inlierCount: Int

    // Use the same right-handed frame for preview, sections and STEP.
    var frame: (u: SIMD3<Float>, v: SIMD3<Float>, w: SIMD3<Float>) {
        let base = CADMath.orthonormalBasis(for: axis)
        let projected = uAxis - base.w * simd_dot(uAxis, base.w)
        let u = CADMath.normalizedOrDefault(projected, fallback: base.u)
        return (u, simd_cross(base.w, u), base.w)
    }

    var diameterMM: Float { radius1 * 2000.0 }
    var diameter2MM: Float { radius2 * 2000.0 }
    var radiusMM: Float { radius1 * 1000.0 }
    var lengthMM: Float { length * 1000.0 }
    var halfAngleDeg: Float {
        guard kind == .cone, length > 1e-5 else { return 0 }
        return atan2(max(0, radius2 - radius1), length) * 180.0 / Float.pi
    }

    var shortSummary: String {
        switch kind {
        case .plane:
            return String(format: "Rộng %.1f×%.1f mm • RMS %.2f mm", radius1 * 2000.0, radius2 * 2000.0, rmsMM)
        case .cylinder:
            return String(format: "Ø %.2f mm • L %.1f mm • RMS %.2f", diameterMM, lengthMM, rmsMM)
        case .sphere:
            return String(format: "Ø %.2f mm (R %.2f) • RMS %.2f", diameterMM, radiusMM, rmsMM)
        case .cone:
            return String(format: "Ø %.1f→%.1f • L %.1f mm • %.1f°", diameterMM, diameter2MM, lengthMM, halfAngleDeg)
        }
    }
}

struct CADMeasurement {
    var title: String
    var lines: [String]
    var segmentStart: SIMD3<Float>?
    var segmentEnd: SIMD3<Float>?
}

// MARK: - Linear Algebra Helpers

private enum CADMath {
    @inline(__always)
    static func isFiniteVec(_ v: SIMD3<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }

    static func normalizedOrDefault(_ v: SIMD3<Float>, fallback: SIMD3<Float> = SIMD3<Float>(0, 0, 1)) -> SIMD3<Float> {
        guard isFiniteVec(v) else { return fallback }
        let len = simd_length(v)
        guard len.isFinite && len > 1e-6 else { return fallback }
        return v / len
    }

    static func orthonormalBasis(for axisIn: SIMD3<Float>) -> (u: SIMD3<Float>, v: SIMD3<Float>, w: SIMD3<Float>) {
        let w = normalizedOrDefault(axisIn)
        let ref = abs(w.z) < 0.85 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(1, 0, 0)
        let u = normalizedOrDefault(simd_cross(ref, w), fallback: SIMD3<Float>(1, 0, 0))
        let v = normalizedOrDefault(simd_cross(w, u), fallback: SIMD3<Float>(0, 1, 0))
        return (u, v, w)
    }

    /// Jacobi 3x3 symmetric eigensolver returning unit eigenvector for the smallest eigenvalue.
    static func jacobiSmallestEigenvector3x3(_ covIn: [Double]) -> SIMD3<Float> {
        var cov = covIn
        var V: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        for _ in 0..<16 {
            var changed = false
            for p in 0..<2 {
                for q in (p + 1)..<3 {
                    let mpq = cov[p * 3 + q]
                    if abs(mpq) <= 1e-15 { continue }
                    changed = true
                    let mpp = cov[p * 3 + p]
                    let mqq = cov[q * 3 + q]
                    let tau = (mqq - mpp) / (2.0 * mpq)
                    let t: Double = tau >= 0
                        ? (1.0 / (tau + sqrt(1.0 + tau * tau)))
                        : (-1.0 / (-tau + sqrt(1.0 + tau * tau)))
                    let c = 1.0 / sqrt(1.0 + t * t)
                    let s = t * c
                    cov[p * 3 + p] = mpp - t * mpq
                    cov[q * 3 + q] = mqq + t * mpq
                    cov[p * 3 + q] = 0
                    cov[q * 3 + p] = 0
                    for r in 0..<3 where r != p && r != q {
                        let mrp = cov[r * 3 + p]
                        let mrq = cov[r * 3 + q]
                        cov[r * 3 + p] = c * mrp - s * mrq
                        cov[p * 3 + r] = cov[r * 3 + p]
                        cov[r * 3 + q] = s * mrp + c * mrq
                        cov[q * 3 + r] = cov[r * 3 + q]
                    }
                    for r in 0..<3 {
                        let vrp = V[r * 3 + p]
                        let vrq = V[r * 3 + q]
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
        return normalizedOrDefault(SIMD3<Float>(Float(V[minCol]), Float(V[3 + minCol]), Float(V[6 + minCol])))
    }

    /// Gaussian elimination with partial pivoting for dense n×n linear system A * x = b.
    static func solveLinearSystem(_ aIn: [[Double]], _ bIn: [Double]) -> [Double]? {
        let n = bIn.count
        guard n > 0, aIn.count == n else { return nil }
        var a = aIn
        var b = bIn
        for col in 0..<n {
            var pivotRow = col
            var bestVal = abs(a[col][col])
            for row in (col + 1)..<n {
                let v = abs(a[row][col])
                if v > bestVal {
                    bestVal = v
                    pivotRow = row
                }
            }
            guard bestVal > 1e-13 && bestVal.isFinite else { return nil }
            if pivotRow != col {
                a.swapAt(col, pivotRow)
                b.swapAt(col, pivotRow)
            }
            let diag = a[col][col]
            for row in (col + 1)..<n {
                let factor = a[row][col] / diag
                a[row][col] = 0
                for k in (col + 1)..<n {
                    a[row][k] -= factor * a[col][k]
                }
                b[row] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<n {
                sum -= a[row][k] * x[k]
            }
            let val = sum / a[row][row]
            guard val.isFinite else { return nil }
            x[row] = val
        }
        return x
    }

    static func kasaCircle2D(_ pts: [SIMD2<Double>]) -> (cx: Double, cy: Double, r: Double)? {
        guard pts.count >= 3 else { return nil }
        var mx = 0.0, my = 0.0
        for p in pts { mx += p.x; my += p.y }
        let invN = 1.0 / Double(pts.count)
        mx *= invN; my *= invN

        var a = [[Double]](repeating: [Double](repeating: 0, count: 3), count: 3)
        var b = [Double](repeating: 0, count: 3)
        for p in pts {
            let x = p.x - mx
            let y = p.y - my
            let s = x * x + y * y
            let row = [x, y, 1.0]
            for r in 0..<3 {
                b[r] += row[r] * s
                for c in 0..<3 { a[r][c] += row[r] * row[c] }
            }
        }
        guard let sol = solveLinearSystem(a, b) else { return nil }
        let cxL = sol[0] * 0.5
        let cyL = sol[1] * 0.5
        let r2 = sol[2] + cxL * cxL + cyL * cyL
        guard r2 > 1e-9 && r2.isFinite else { return nil }
        let r = sqrt(r2)
        guard r >= 0.001 && r <= 2.0 else { return nil }
        return (cxL + mx, cyL + my, r)
    }

    static func kasaSphere3D(_ pts: [SIMD3<Double>]) -> (c: SIMD3<Double>, r: Double)? {
        guard pts.count >= 4 else { return nil }
        var mean = SIMD3<Double>()
        for p in pts { mean += p }
        mean /= Double(pts.count)

        var a = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
        var b = [Double](repeating: 0, count: 4)
        for p in pts {
            let q = p - mean
            let s = simd_length_squared(q)
            let row = [q.x, q.y, q.z, 1.0]
            for r in 0..<4 {
                b[r] += row[r] * s
                for c in 0..<4 { a[r][c] += row[r] * row[c] }
            }
        }
        guard let sol = solveLinearSystem(a, b) else { return nil }
        let cL = SIMD3<Double>(sol[0] * 0.5, sol[1] * 0.5, sol[2] * 0.5)
        let r2 = sol[3] + simd_length_squared(cL)
        guard r2 > 1e-9 && r2.isFinite else { return nil }
        let r = sqrt(r2)
        guard r >= 0.0015 && r <= 2.0 else { return nil }
        return (cL + mean, r)
    }
}

// MARK: - Region Selector (1-Tap Region Growing + Lasso)

enum CADRegionSelector {
    static func buildVertexNeighbors(_ mesh: MeshData) -> [[Int]] {
        let vCount = mesh.vertices.count
        var adjSets = [Set<Int>](repeating: Set<Int>(), count: vCount)
        let iCount = mesh.indices.count
        var k = 0
        while k + 2 < iCount {
            let a = Int(mesh.indices[k])
            let b = Int(mesh.indices[k + 1])
            let c = Int(mesh.indices[k + 2])
            if a >= 0 && a < vCount && b >= 0 && b < vCount && c >= 0 && c < vCount {
                adjSets[a].insert(b); adjSets[a].insert(c)
                adjSets[b].insert(a); adjSets[b].insert(c)
                adjSets[c].insert(a); adjSets[c].insert(b)
            }
            k += 3
        }
        return adjSets.map { Array($0) }
    }

    static func findNearestVertex(_ mesh: MeshData, to point: SIMD3<Float>) -> Int? {
        guard !mesh.vertices.isEmpty else { return nil }
        var bestIdx = -1
        var bestDist2 = Float.greatestFiniteMagnitude
        for i in 0..<mesh.vertices.count {
            let v = mesh.vertices[i]
            guard CADMath.isFiniteVec(v) else { continue }
            let d2 = simd_length_squared(v - point)
            if d2 < bestDist2 {
                bestDist2 = d2
                bestIdx = i
            }
        }
        return bestIdx >= 0 ? bestIdx : nil
    }

    static func growRegion(mesh: MeshData,
                           neighbors: [[Int]],
                           seedVertex: Int,
                           angleThresholdDeg: Float,
                           curvedMode: Bool,
                           maxRadiusMeters: Float = 0.25) -> [Bool] {
        let vCount = mesh.vertices.count
        var selected = [Bool](repeating: false, count: vCount)
        guard seedVertex >= 0, seedVertex < vCount, mesh.normals.count == vCount else { return selected }

        let seedPos = mesh.vertices[seedVertex]
        var seedNSum = CADMath.normalizedOrDefault(mesh.normals[seedVertex])
        if seedVertex < neighbors.count {
            for nb in neighbors[seedVertex] {
                seedNSum += CADMath.normalizedOrDefault(mesh.normals[nb])
            }
        }
        let seedN = CADMath.normalizedOrDefault(seedNSum)
        let cosGlobal = cos(angleThresholdDeg * Float.pi / 180.0)
        let stepAngleDeg = max(8.0, angleThresholdDeg * 0.45)
        let cosStep = cos(stepAngleDeg * Float.pi / 180.0)
        let maxR2 = maxRadiusMeters * maxRadiusMeters

        var queue: [Int] = []
        queue.reserveCapacity(min(vCount, 4096))
        selected[seedVertex] = true
        queue.append(seedVertex)

        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            let nCur = CADMath.normalizedOrDefault(mesh.normals[cur])
            guard cur < neighbors.count else { continue }
            for nb in neighbors[cur] {
                if selected[nb] { continue }
                let posNb = mesh.vertices[nb]
                guard CADMath.isFiniteVec(posNb) else { continue }
                if simd_length_squared(posNb - seedPos) > maxR2 { continue }
                let nNb = CADMath.normalizedOrDefault(mesh.normals[nb])
                if curvedMode {
                    if simd_dot(nNb, nCur) >= cosStep {
                        selected[nb] = true
                        queue.append(nb)
                    }
                } else {
                    if simd_dot(nNb, seedN) >= cosGlobal && simd_dot(nNb, nCur) >= cosStep {
                        selected[nb] = true
                        queue.append(nb)
                    }
                }
            }
        }
        return selected
    }

    static func selectByLasso(mesh: MeshData,
                              polygon: [CGPoint],
                              centerScn: SIMD3<Float>,
                              project: (SIMD3<Float>) -> CGPoint?) -> [Bool] {
        var mask = [Bool](repeating: false, count: mesh.vertices.count)
        guard polygon.count >= 3 else { return mask }
        for i in 0..<mesh.vertices.count {
            let v = mesh.vertices[i]
            guard CADMath.isFiniteVec(v) else { continue }
            let pScn = meshFlip(v) - centerScn
            if let pt2D = project(pScn), MeshTrimEngine.pointInPolygon2D(pt2D, polygon: polygon) {
                mask[i] = true
            }
        }
        return mask
    }

    static func makeSelectionGeometry(mesh: MeshData,
                                      selectedMask: [Bool],
                                      flip: (SIMD3<Float>) -> SIMD3<Float>,
                                      offset: SIMD3<Float>) -> SCNGeometry? {
        guard !mesh.indices.isEmpty, !mesh.vertices.isEmpty else { return nil }
        let hasValidMask = (selectedMask.count == mesh.vertices.count)
        let vCount = mesh.vertices.count
        var vBuf = [Float](repeating: 0, count: vCount * 3)
        var nBuf = [Float](repeating: 0, count: vCount * 3)
        for i in 0..<vCount {
            let p = flip(mesh.vertices[i]) + offset
            let rawN = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let fn = flip(rawN)
            let base = i * 3
            if CADMath.isFiniteVec(p) {
                vBuf[base] = p.x; vBuf[base + 1] = p.y; vBuf[base + 2] = p.z
            }
            let nLen = simd_length(fn)
            if CADMath.isFiniteVec(fn) && nLen.isFinite && nLen >= 1e-5 {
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

        var normalIdx: [Int32] = []
        var selIdx: [Int32] = []
        normalIdx.reserveCapacity(mesh.indices.count)
        selIdx.reserveCapacity(mesh.indices.count / 3)

        var k = 0
        while k + 2 < mesh.indices.count {
            let i0 = mesh.indices[k], i1 = mesh.indices[k + 1], i2 = mesh.indices[k + 2]
            let isSel = hasValidMask && (selectedMask[Int(i0)] || selectedMask[Int(i1)] || selectedMask[Int(i2)])
            if isSel {
                selIdx.append(i0); selIdx.append(i1); selIdx.append(i2)
            } else {
                normalIdx.append(i0); normalIdx.append(i1); normalIdx.append(i2)
            }
            k += 3
        }

        let greenMat = SCNMaterial()
        greenMat.lightingModel = .blinn
        greenMat.diffuse.contents = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 1.0)
        greenMat.specular.contents = UIColor(white: 0.20, alpha: 1.0)
        greenMat.shininess = 0.25
        greenMat.isDoubleSided = true

        let selMat = SCNMaterial()
        selMat.lightingModel = .blinn
        selMat.diffuse.contents = UIColor(red: 1.0, green: 0.56, blue: 0.14, alpha: 1.0)
        selMat.specular.contents = UIColor(white: 0.28, alpha: 1.0)
        selMat.shininess = 0.30
        selMat.isDoubleSided = true

        var elements: [SCNGeometryElement] = []
        var mats: [SCNMaterial] = []
        if !normalIdx.isEmpty {
            elements.append(SCNGeometryElement(indices: normalIdx, primitiveType: .triangles))
            mats.append(greenMat)
        }
        if !selIdx.isEmpty {
            elements.append(SCNGeometryElement(indices: selIdx, primitiveType: .triangles))
            mats.append(selMat)
        }
        guard !elements.isEmpty else { return nil }
        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: elements)
        geom.materials = mats
        return geom
    }
}

// MARK: - 4 Mathematical Primitive Fitters

enum CADPrimitiveFitter {
    static func extractSamples(mesh: MeshData, mask: [Bool], maxSamples: Int = 2500) -> (pts: [SIMD3<Float>], norms: [SIMD3<Float>]) {
        guard mask.count == mesh.vertices.count else { return ([], []) }
        var indices: [Int] = []
        indices.reserveCapacity(min(mesh.vertices.count, 8192))
        for i in 0..<mesh.vertices.count where mask[i] {
            if CADMath.isFiniteVec(mesh.vertices[i]) {
                indices.append(i)
            }
        }
        guard !indices.isEmpty else { return ([], []) }
        let step = max(1, indices.count / maxSamples)
        var pts: [SIMD3<Float>] = []
        var norms: [SIMD3<Float>] = []
        pts.reserveCapacity(min(indices.count, maxSamples))
        norms.reserveCapacity(min(indices.count, maxSamples))
        for idx in stride(from: 0, to: indices.count, by: step) {
            let vi = indices[idx]
            pts.append(mesh.vertices[vi])
            let rawN = vi < mesh.normals.count ? mesh.normals[vi] : SIMD3<Float>(0, 0, 1)
            norms.append(CADMath.normalizedOrDefault(rawN))
        }
        return (pts, norms)
    }

    static func computeRMSMM(pts: [SIMD3<Float>], prim: CADPrimitive) -> Float {
        guard !pts.isEmpty else { return 0 }
        let basis = CADMath.orthonormalBasis(for: prim.axis)
        var sumSq: Double = 0
        for p in pts {
            let d: Double
            switch prim.kind {
            case .plane:
                d = Double(simd_dot(p - prim.origin, basis.w))
            case .cylinder:
                let rel = p - prim.origin
                let radial = rel - basis.w * simd_dot(rel, basis.w)
                d = Double(simd_length(radial) - prim.radius1)
            case .sphere:
                d = Double(simd_length(p - prim.origin) - prim.radius1)
            case .cone:
                let rel = p - prim.origin
                let t = simd_dot(rel, basis.w)
                let radial = rel - basis.w * t
                let rho = simd_length(radial)
                let slope = prim.length > 1e-5 ? (prim.radius2 - prim.radius1) / prim.length : 0
                let rAtT = prim.radius1 + slope * (t + prim.length * 0.5)
                let cosAlpha = 1.0 / sqrt(1.0 + slope * slope)
                d = Double((rho - rAtT) * cosAlpha)
            }
            sumSq += d * d
        }
        return Float(sqrt(sumSq / Double(pts.count)) * 1000.0)
    }

    static func recomputePlaneExtents(origin: SIMD3<Float>, normal: SIMD3<Float>, pts: [SIMD3<Float>]) -> (u: SIMD3<Float>, centeredOrigin: SIMD3<Float>, hu: Float, hv: Float) {
        let basis = CADMath.orthonormalBasis(for: normal)
        guard !pts.isEmpty else { return (basis.u, origin, 0.025, 0.025) }
        var minU = Float.greatestFiniteMagnitude, maxU = -Float.greatestFiniteMagnitude
        var minV = Float.greatestFiniteMagnitude, maxV = -Float.greatestFiniteMagnitude
        for p in pts {
            let rel = p - origin
            let u = simd_dot(rel, basis.u)
            let v = simd_dot(rel, basis.v)
            if u < minU { minU = u }; if u > maxU { maxU = u }
            if v < minV { minV = v }; if v > maxV { maxV = v }
        }
        let midU = (minU + maxU) * 0.5
        let midV = (minV + maxV) * 0.5
        let centered = origin + basis.u * midU + basis.v * midV
        let hu = max(0.008, (maxU - minU) * 0.5)
        let hv = max(0.008, (maxV - minV) * 0.5)
        return (basis.u, centered, hu, hv)
    }

    static func fitPlane(mesh: MeshData, mask: [Bool]) -> CADPrimitive? {
        let samples = extractSamples(mesh: mesh, mask: mask)
        let pts = samples.pts, norms = samples.norms
        guard pts.count >= 6 else { return nil }

        var rng: UInt64 = 0x517C_C1B7_2722_0A95
        @inline(__always)
        func nextIdx(_ n: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(n))
        }

        var bestP = pts[0]
        var bestN = norms[0]
        var bestHits = 0
        let thresh: Float = 0.0025

        for _ in 0..<120 {
            let i0 = nextIdx(pts.count), i1 = nextIdx(pts.count), i2 = nextIdx(pts.count)
            guard i0 != i1, i1 != i2, i0 != i2 else { continue }
            let cr = simd_cross(pts[i1] - pts[i0], pts[i2] - pts[i0])
            let cl = simd_length(cr)
            guard cl > 1e-6 else { continue }
            let n = cr / cl
            var hits = 0
            for j in 0..<pts.count {
                if abs(simd_dot(pts[j] - pts[i0], n)) <= thresh {
                    hits += 1
                }
            }
            if hits > bestHits {
                bestHits = hits
                bestP = pts[i0]
                bestN = n
            }
        }

        var inliers: [SIMD3<Float>] = []
        var nSum = SIMD3<Float>()
        for j in 0..<pts.count {
            if abs(simd_dot(pts[j] - bestP, bestN)) <= thresh * 1.6 {
                inliers.append(pts[j])
                nSum += norms[j]
            }
        }
        if inliers.count < 6 {
            inliers = pts
            nSum = norms.reduce(SIMD3<Float>(), +)
        }

        var centroid = SIMD3<Float>()
        for p in inliers { centroid += p }
        centroid /= Float(inliers.count)

        var cov = [Double](repeating: 0, count: 9)
        for p in inliers {
            let d = p - centroid
            let dx = Double(d.x), dy = Double(d.y), dz = Double(d.z)
            cov[0] += dx * dx; cov[1] += dx * dy; cov[2] += dx * dz
            cov[4] += dy * dy; cov[5] += dy * dz
            cov[8] += dz * dz
        }
        cov[3] = cov[1]; cov[6] = cov[2]; cov[7] = cov[5]
        var normal = CADMath.jacobiSmallestEigenvector3x3(cov)
        if simd_dot(normal, nSum) < 0 { normal = -normal }

        let ext = recomputePlaneExtents(origin: centroid, normal: normal, pts: pts)
        var prim = CADPrimitive(
            name: "",
            kind: .plane,
            origin: ext.centeredOrigin,
            axis: normal,
            uAxis: ext.u,
            radius1: ext.hu,
            radius2: ext.hv,
            length: 0,
            rmsMM: 0,
            inlierCount: inliers.count
        )
        prim.rmsMM = computeRMSMM(pts: pts, prim: prim)
        return prim
    }

    static func fitCylinder(mesh: MeshData, mask: [Bool]) -> CADPrimitive? {
        let samples = extractSamples(mesh: mesh, mask: mask)
        let pts = samples.pts, norms = samples.norms
        guard pts.count >= 12 else { return nil }

        var rng: UInt64 = 0xA5A5_1234_9E37_79B9
        @inline(__always)
        func nextIdx(_ n: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(n))
        }

        // Step 1: Normal cross-product RANSAC to find candidate axis
        var bestAxis = SIMD3<Float>(0, 1, 0)
        var bestAxisHits = 0
        let orthoTol: Float = 0.24 // ~14 deg from perpendicular to axis

        for _ in 0..<250 {
            let i0 = nextIdx(pts.count), i1 = nextIdx(pts.count)
            guard i0 != i1 else { continue }
            let cr = simd_cross(norms[i0], norms[i1])
            let cl = simd_length(cr)
            guard cl > 0.15 else { continue }
            let candAxis = cr / cl
            var hits = 0
            for j in stride(from: 0, to: norms.count, by: 2) {
                if abs(simd_dot(norms[j], candAxis)) <= orthoTol {
                    hits += 1
                }
            }
            if hits > bestAxisHits {
                bestAxisHits = hits
                bestAxis = candAxis
            }
        }

        // Step 2: Refine axis via smallest eigenvector of normal covariance matrix
        var nCov = [Double](repeating: 0, count: 9)
        var normalUsed = 0
        for j in 0..<norms.count {
            if abs(simd_dot(norms[j], bestAxis)) <= 0.38 {
                let n = norms[j]
                let nx = Double(n.x), ny = Double(n.y), nz = Double(n.z)
                nCov[0] += nx * nx; nCov[1] += nx * ny; nCov[2] += nx * nz
                nCov[4] += ny * ny; nCov[5] += ny * nz
                nCov[8] += nz * nz
                normalUsed += 1
            }
        }
        if normalUsed >= 10 {
            nCov[3] = nCov[1]; nCov[6] = nCov[2]; nCov[7] = nCov[5]
            bestAxis = CADMath.jacobiSmallestEigenvector3x3(nCov)
        }

        var basis = CADMath.orthonormalBasis(for: bestAxis)
        var meanP = SIMD3<Float>()
        for p in pts { meanP += p }
        meanP /= Float(pts.count)

        // Step 3: 2D circle RANSAC + Kasa fit in plane perpendicular to axis
        var pts2D: [SIMD2<Double>] = []
        pts2D.reserveCapacity(pts.count)
        for p in pts {
            let rel = p - meanP
            pts2D.append(SIMD2<Double>(Double(simd_dot(rel, basis.u)), Double(simd_dot(rel, basis.v))))
        }

        var bestCx = 0.0, bestCy = 0.0, bestR = 0.025
        var bestCircleHits = 0
        let rTol = 0.003
        for _ in 0..<120 {
            let i0 = nextIdx(pts2D.count), i1 = nextIdx(pts2D.count), i2 = nextIdx(pts2D.count)
            guard i0 != i1, i1 != i2, i0 != i2 else { continue }
            guard let circ = CADMath.kasaCircle2D([pts2D[i0], pts2D[i1], pts2D[i2]]) else { continue }
            var hits = 0
            for j in stride(from: 0, to: pts2D.count, by: 2) {
                let d = hypot(pts2D[j].x - circ.cx, pts2D[j].y - circ.cy)
                if abs(d - circ.r) <= rTol { hits += 1 }
            }
            if hits > bestCircleHits {
                bestCircleHits = hits
                bestCx = circ.cx; bestCy = circ.cy; bestR = circ.r
            }
        }
        var inlier2D: [SIMD2<Double>] = []
        for q in pts2D {
            if abs(hypot(q.x - bestCx, q.y - bestCy) - bestR) <= rTol * 2.0 {
                inlier2D.append(q)
            }
        }
        if let kasa = CADMath.kasaCircle2D(inlier2D.count >= 6 ? inlier2D : pts2D) {
            bestCx = kasa.cx; bestCy = kasa.cy; bestR = kasa.r
        }

        // Step 4: 10-iteration damped Gauss-Newton refining (cx, cy, r, dThetaU, dThetaV)
        var axisCur = basis.w
        var originCur = meanP + basis.u * Float(bestCx) + basis.v * Float(bestCy)
        var radiusCur = bestR
        var lambda = 1e-3

        func evalCylResiduals(_ org: SIMD3<Float>, _ ax: SIMD3<Float>, _ rad: Double) -> (cost: Double, res: [Double]) {
            var res = [Double](repeating: 0, count: pts.count)
            var cost = 0.0
            for i in 0..<pts.count {
                let rel = pts[i] - org
                let axial = rel - ax * simd_dot(rel, ax)
                let dist = Double(simd_length(axial))
                let r = dist - rad
                res[i] = r
                cost += r * r
            }
            return (cost, res)
        }

        for _ in 0..<10 {
            basis = CADMath.orthonormalBasis(for: axisCur)
            let cur = evalCylResiduals(originCur, axisCur, radiusCur)
            let epsPos: Double = 1e-4
            let epsAng: Double = 1e-4
            let epsRad: Double = 1e-4

            var jtj = [[Double]](repeating: [Double](repeating: 0, count: 5), count: 5)
            var jtr = [Double](repeating: 0, count: 5)

            func perturb(_ idx: Int, _ h: Double) -> (SIMD3<Float>, SIMD3<Float>, Double) {
                switch idx {
                case 0: return (originCur + basis.u * Float(h), axisCur, radiusCur)
                case 1: return (originCur + basis.v * Float(h), axisCur, radiusCur)
                case 2: return (originCur, axisCur, max(0.001, radiusCur + h))
                case 3: return (originCur, CADMath.normalizedOrDefault(axisCur + basis.u * Float(h)), radiusCur)
                default: return (originCur, CADMath.normalizedOrDefault(axisCur + basis.v * Float(h)), radiusCur)
                }
            }

            var cols: [[Double]] = []
            cols.reserveCapacity(5)
            let steps = [epsPos, epsPos, epsRad, epsAng, epsAng]
            for pIdx in 0..<5 {
                let h = steps[pIdx]
                let st = perturb(pIdx, h)
                let ev = evalCylResiduals(st.0, st.1, st.2)
                var col = [Double](repeating: 0, count: pts.count)
                for i in 0..<pts.count {
                    col[i] = (ev.res[i] - cur.res[i]) / h
                }
                cols.append(col)
            }

            for i in 0..<pts.count {
                let r = cur.res[i]
                for a in 0..<5 {
                    let ja = cols[a][i]
                    jtr[a] -= ja * r
                    for b in a..<5 {
                        jtj[a][b] += ja * cols[b][i]
                    }
                }
            }
            for a in 0..<5 {
                jtj[a][a] += lambda * max(1.0, jtj[a][a])
                for b in 0..<a { jtj[a][b] = jtj[b][a] }
            }
            guard let step = CADMath.solveLinearSystem(jtj, jtr) else { break }
            let nextOrg = originCur + basis.u * Float(step[0]) + basis.v * Float(step[1])
            let nextRad = max(0.0015, min(2.0, radiusCur + step[2]))
            let nextAx = CADMath.normalizedOrDefault(axisCur + basis.u * Float(step[3]) + basis.v * Float(step[4]))
            let nextEval = evalCylResiduals(nextOrg, nextAx, nextRad)
            if nextEval.cost < cur.cost {
                originCur = nextOrg
                axisCur = nextAx
                radiusCur = nextRad
                lambda = max(1e-6, lambda * 0.4)
            } else {
                lambda = min(1e2, lambda * 4.0)
            }
        }

        // Axial extent [tMin, tMax]
        var tMin = Float.greatestFiniteMagnitude
        var tMax = -Float.greatestFiniteMagnitude
        for p in pts {
            let t = simd_dot(p - originCur, axisCur)
            if t < tMin { tMin = t }
            if t > tMax { tMax = t }
        }
        let len = max(0.004, tMax - tMin)
        let centerOrigin = originCur + axisCur * ((tMin + tMax) * 0.5)
        let finalBasis = CADMath.orthonormalBasis(for: axisCur)

        var prim = CADPrimitive(
            name: "",
            kind: .cylinder,
            origin: centerOrigin,
            axis: finalBasis.w,
            uAxis: finalBasis.u,
            radius1: Float(radiusCur),
            radius2: Float(radiusCur),
            length: len,
            rmsMM: 0,
            inlierCount: pts.count
        )
        prim.rmsMM = computeRMSMM(pts: pts, prim: prim)
        return prim
    }

    static func fitSphere(mesh: MeshData, mask: [Bool]) -> CADPrimitive? {
        let samples = extractSamples(mesh: mesh, mask: mask)
        let pts = samples.pts
        guard pts.count >= 10 else { return nil }

        var rng: UInt64 = 0xC0FF_EE42_1337_BEEF
        @inline(__always)
        func nextIdx(_ n: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(n))
        }

        var ptsD: [SIMD3<Double>] = []
        ptsD.reserveCapacity(pts.count)
        for p in pts { ptsD.append(SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z))) }

        var bestCenter = ptsD[0]
        var bestR = 0.025
        var bestHits = 0
        let tol = 0.0025

        for _ in 0..<120 {
            let i0 = nextIdx(ptsD.count), i1 = nextIdx(ptsD.count), i2 = nextIdx(ptsD.count), i3 = nextIdx(ptsD.count)
            guard i0 != i1, i0 != i2, i0 != i3, i1 != i2, i1 != i3, i2 != i3 else { continue }
            guard let sph = CADMath.kasaSphere3D([ptsD[i0], ptsD[i1], ptsD[i2], ptsD[i3]]) else { continue }
            var hits = 0
            for j in stride(from: 0, to: ptsD.count, by: 2) {
                if abs(simd_length(ptsD[j] - sph.c) - sph.r) <= tol { hits += 1 }
            }
            if hits > bestHits {
                bestHits = hits
                bestCenter = sph.c
                bestR = sph.r
            }
        }

        var inliers: [SIMD3<Double>] = []
        for p in ptsD {
            if abs(simd_length(p - bestCenter) - bestR) <= tol * 2.0 { inliers.append(p) }
        }
        if let kasa = CADMath.kasaSphere3D(inliers.count >= 8 ? inliers : ptsD) {
            bestCenter = kasa.c
            bestR = kasa.r
        }

        // 10-iteration damped Gauss-Newton refining (cx, cy, cz, r)
        var lambda = 1e-3
        var cCur = bestCenter
        var rCur = bestR

        func evalSph(_ c: SIMD3<Double>, _ r: Double) -> Double {
            var cost = 0.0
            for p in ptsD {
                let d = simd_length(p - c) - r
                cost += d * d
            }
            return cost
        }

        var curCost = evalSph(cCur, rCur)
        for _ in 0..<10 {
            var jtj = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
            var jtr = [Double](repeating: 0, count: 4)
            for p in ptsD {
                let diff = p - cCur
                let dist = simd_length(diff)
                guard dist > 1e-8 else { continue }
                let inv = -1.0 / dist
                let j = [diff.x * inv, diff.y * inv, diff.z * inv, -1.0]
                let err = dist - rCur
                for a in 0..<4 {
                    jtr[a] -= j[a] * err
                    for b in a..<4 { jtj[a][b] += j[a] * j[b] }
                }
            }
            for a in 0..<4 {
                jtj[a][a] += lambda * max(1.0, jtj[a][a])
                for b in 0..<a { jtj[a][b] = jtj[b][a] }
            }
            guard let step = CADMath.solveLinearSystem(jtj, jtr) else { break }
            let nextC = cCur + SIMD3<Double>(step[0], step[1], step[2])
            let nextR = max(0.0015, min(2.0, rCur + step[3]))
            let nextCost = evalSph(nextC, nextR)
            if nextCost < curCost {
                cCur = nextC
                rCur = nextR
                curCost = nextCost
                lambda = max(1e-6, lambda * 0.4)
            } else {
                lambda = min(1e2, lambda * 4.0)
            }
        }

        let origin = SIMD3<Float>(Float(cCur.x), Float(cCur.y), Float(cCur.z))
        var prim = CADPrimitive(
            name: "",
            kind: .sphere,
            origin: origin,
            axis: SIMD3<Float>(0, 0, 1),
            uAxis: SIMD3<Float>(1, 0, 0),
            radius1: Float(rCur),
            radius2: Float(rCur),
            length: Float(rCur * 2.0),
            rmsMM: 0,
            inlierCount: max(inliers.count, pts.count)
        )
        prim.rmsMM = computeRMSMM(pts: pts, prim: prim)
        return prim
    }

    static func fitCone(mesh: MeshData, mask: [Bool]) -> CADPrimitive? {
        let samples = extractSamples(mesh: mesh, mask: mask)
        let pts = samples.pts, norms = samples.norms
        guard pts.count >= 16 else { return nil }

        var rng: UInt64 = 0xFEED_FACE_8888_4444
        @inline(__always)
        func nextIdx(_ n: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(n))
        }

        // Step 1: Normal-difference cross-product RANSAC (on a cone, all surface normals make constant angle with axis)
        var bestAxis = SIMD3<Float>(0, 0, 1)
        var bestSpread = Float.greatestFiniteMagnitude
        var foundAxis = false

        for _ in 0..<250 {
            let i0 = nextIdx(norms.count), i1 = nextIdx(norms.count), i2 = nextIdx(norms.count)
            guard i0 != i1, i1 != i2, i0 != i2 else { continue }
            let cr = simd_cross(norms[i1] - norms[i0], norms[i2] - norms[i0])
            let cl = simd_length(cr)
            guard cl > 0.04 else { continue }
            let ax = cr / cl

            var sumAbs: Float = 0
            var sumSq: Float = 0
            var cnt: Float = 0
            for j in stride(from: 0, to: norms.count, by: 3) {
                let c = abs(simd_dot(norms[j], ax))
                sumAbs += c
                sumSq += c * c
                cnt += 1
            }
            guard cnt >= 4 else { continue }
            let mean = sumAbs / cnt
            let variance = max(0, sumSq / cnt - mean * mean)
            if mean < 0.92 && variance < bestSpread {
                bestSpread = variance
                bestAxis = ax
                foundAxis = true
            }
        }

        if !foundAxis, let cylFallback = fitCylinder(mesh: mesh, mask: mask) {
            bestAxis = cylFallback.axis
        }

        var basis = CADMath.orthonormalBasis(for: bestAxis)
        var meanP = SIMD3<Float>()
        for p in pts { meanP += p }
        meanP /= Float(pts.count)

        // Step 2: 2-slice circle centers to initialize axis line & slope
        var tAll = [Float](repeating: 0, count: pts.count)
        var tMin = Float.greatestFiniteMagnitude, tMax = -Float.greatestFiniteMagnitude
        for i in 0..<pts.count {
            let t = simd_dot(pts[i] - meanP, basis.w)
            tAll[i] = t
            if t < tMin { tMin = t }
            if t > tMax { tMax = t }
        }
        let span = max(0.006, tMax - tMin)
        let tLowCut = tMin + span * 0.35
        let tHighCut = tMax - span * 0.35
        var low2D: [SIMD2<Double>] = []
        var high2D: [SIMD2<Double>] = []
        for i in 0..<pts.count {
            let rel = pts[i] - meanP
            let q = SIMD2<Double>(Double(simd_dot(rel, basis.u)), Double(simd_dot(rel, basis.v)))
            if tAll[i] <= tLowCut { low2D.append(q) }
            if tAll[i] >= tHighCut { high2D.append(q) }
        }

        var originCur = meanP
        var axisCur = basis.w
        var r0Cur: Double = 0.025
        var slopeCur: Double = 0.0

        if let cLow = CADMath.kasaCircle2D(low2D), let cHigh = CADMath.kasaCircle2D(high2D) {
            let pLow = meanP + basis.u * Float(cLow.cx) + basis.v * Float(cLow.cy) + basis.w * (tMin + span * 0.175)
            let pHigh = meanP + basis.u * Float(cHigh.cx) + basis.v * Float(cHigh.cy) + basis.w * (tMax - span * 0.175)
            axisCur = CADMath.normalizedOrDefault(pHigh - pLow, fallback: basis.w)
            originCur = (pLow + pHigh) * 0.5
            r0Cur = max(0.002, (cLow.r + cHigh.r) * 0.5)
            let dLen = Double(max(0.004, simd_length(pHigh - pLow)))
            slopeCur = max(-1.5, min(1.5, (cHigh.r - cLow.r) / dLen))
        } else if let cyl = fitCylinder(mesh: mesh, mask: mask) {
            originCur = cyl.origin
            axisCur = cyl.axis
            r0Cur = Double(cyl.radius1)
            slopeCur = 0.0
        }

        // Step 3: 12-iteration Levenberg-Marquardt optimizing (cx, cy, dThetaU, dThetaV, r0, slope)
        var lambda = 1e-3
        func evalCone(_ org: SIMD3<Float>, _ ax: SIMD3<Float>, _ r0: Double, _ sl: Double) -> (cost: Double, res: [Double]) {
            var res = [Double](repeating: 0, count: pts.count)
            let cosA = 1.0 / sqrt(1.0 + sl * sl)
            var cost = 0.0
            for i in 0..<pts.count {
                let rel = pts[i] - org
                let t = simd_dot(rel, ax)
                let radial = rel - ax * t
                let rho = Double(simd_length(radial))
                let rPred = r0 + sl * Double(t)
                let d = (rho - rPred) * cosA
                res[i] = d
                cost += d * d
            }
            return (cost, res)
        }

        for _ in 0..<12 {
            basis = CADMath.orthonormalBasis(for: axisCur)
            let cur = evalCone(originCur, axisCur, r0Cur, slopeCur)
            let steps = [1e-4, 1e-4, 1e-4, 1e-4, 1e-4, 2e-4]
            var cols: [[Double]] = []
            cols.reserveCapacity(6)
            for pIdx in 0..<6 {
                let h = steps[pIdx]
                var nOrg = originCur, nAx = axisCur, nR0 = r0Cur, nSl = slopeCur
                switch pIdx {
                case 0: nOrg += basis.u * Float(h)
                case 1: nOrg += basis.v * Float(h)
                case 2: nAx = CADMath.normalizedOrDefault(axisCur + basis.u * Float(h))
                case 3: nAx = CADMath.normalizedOrDefault(axisCur + basis.v * Float(h))
                case 4: nR0 = max(0.0005, r0Cur + h)
                default: nSl = max(-2.0, min(2.0, slopeCur + h))
                }
                let ev = evalCone(nOrg, nAx, nR0, nSl)
                var col = [Double](repeating: 0, count: pts.count)
                for i in 0..<pts.count { col[i] = (ev.res[i] - cur.res[i]) / h }
                cols.append(col)
            }
            var jtj = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6)
            var jtr = [Double](repeating: 0, count: 6)
            for i in 0..<pts.count {
                let r = cur.res[i]
                for a in 0..<6 {
                    let ja = cols[a][i]
                    jtr[a] -= ja * r
                    for b in a..<6 { jtj[a][b] += ja * cols[b][i] }
                }
            }
            for a in 0..<6 {
                jtj[a][a] += lambda * max(1.0, jtj[a][a])
                for b in 0..<a { jtj[a][b] = jtj[b][a] }
            }
            guard let step = CADMath.solveLinearSystem(jtj, jtr) else { break }
            let nOrg = originCur + basis.u * Float(step[0]) + basis.v * Float(step[1])
            let nAx = CADMath.normalizedOrDefault(axisCur + basis.u * Float(step[2]) + basis.v * Float(step[3]))
            let nR0 = max(0.0005, min(2.0, r0Cur + step[4]))
            let nSl = max(-2.0, min(2.0, slopeCur + step[5]))
            let nextEv = evalCone(nOrg, nAx, nR0, nSl)
            if nextEv.cost < cur.cost {
                originCur = nOrg
                axisCur = nAx
                r0Cur = nR0
                slopeCur = nSl
                lambda = max(1e-6, lambda * 0.4)
            } else {
                lambda = min(1e2, lambda * 4.0)
            }
        }

        // Orient so radius1 <= radius2 along +axisCur
        var t0 = Float.greatestFiniteMagnitude, t1 = -Float.greatestFiniteMagnitude
        for p in pts {
            let t = simd_dot(p - originCur, axisCur)
            if t < t0 { t0 = t }
            if t > t1 { t1 = t }
        }
        let len = max(0.005, t1 - t0)
        var rStart = max(0.0005, r0Cur + slopeCur * Double(t0))
        var rEnd = max(0.0005, r0Cur + slopeCur * Double(t1))
        var midOrg = originCur + axisCur * ((t0 + t1) * 0.5)
        if rStart > rEnd {
            swap(&rStart, &rEnd)
            axisCur = -axisCur
        }
        let finalBasis = CADMath.orthonormalBasis(for: axisCur)
        var prim = CADPrimitive(
            name: "",
            kind: .cone,
            origin: midOrg,
            axis: finalBasis.w,
            uAxis: finalBasis.u,
            radius1: Float(rStart),
            radius2: Float(rEnd),
            length: len,
            rmsMM: 0,
            inlierCount: pts.count
        )
        prim.rmsMM = computeRMSMM(pts: pts, prim: prim)
        return prim
    }

    static func applyManualOverrides(base: CADPrimitive,
                                     mesh: MeshData,
                                     mask: [Bool],
                                     d1MM: Float?,
                                     d2MM: Float?,
                                     lengthMM: Float?,
                                     planeOffsetMM: Float,
                                     axisLock: CADAxisLock,
                                     planeRelation: CADPlaneRelation,
                                     refPlane: CADPrimitive?,
                                     parallelDistanceMM: Float?) -> CADPrimitive {
        var prim = base

        // Apply axis lock first
        func lockAxisVector(_ ax: SIMD3<Float>) -> SIMD3<Float> {
            switch axisLock {
            case .free: return ax
            case .alignZ: return simd_dot(ax, SIMD3<Float>(0, 0, 1)) >= 0 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 0, -1)
            case .alignX: return simd_dot(ax, SIMD3<Float>(1, 0, 0)) >= 0 ? SIMD3<Float>(1, 0, 0) : SIMD3<Float>(-1, 0, 0)
            case .alignY: return simd_dot(ax, SIMD3<Float>(0, 1, 0)) >= 0 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, -1, 0)
            }
        }

        switch prim.kind {
        case .plane:
            var newN = lockAxisVector(prim.axis)
            if let ref = refPlane, planeRelation != .none {
                let rn = CADMath.normalizedOrDefault(ref.axis)
                if planeRelation == .parallel {
                    newN = simd_dot(prim.axis, rn) >= 0 ? rn : -rn
                    if let distMM = parallelDistanceMM, distMM.isFinite {
                        let curDist = simd_dot(prim.origin - ref.origin, rn)
                        let sign: Float = curDist >= 0 ? 1.0 : -1.0
                        let targetDist = sign * abs(distMM) / 1000.0
                        prim.origin = prim.origin + rn * (targetDist - curDist)
                    }
                } else if planeRelation == .perpendicular {
                    let proj = newN - rn * simd_dot(newN, rn)
                    if simd_length(proj) > 1e-4 {
                        newN = simd_normalize(proj)
                    }
                }
            }
            if abs(planeOffsetMM) > 1e-4 && planeOffsetMM.isFinite {
                prim.origin += newN * (planeOffsetMM / 1000.0)
            }
            let samples = extractSamples(mesh: mesh, mask: mask)
            let ext = recomputePlaneExtents(origin: prim.origin, normal: newN, pts: samples.pts)
            prim.axis = newN
            prim.uAxis = ext.u
            prim.origin = ext.centeredOrigin
            prim.radius1 = ext.hu
            prim.radius2 = ext.hv

        case .cylinder:
            var newAx = lockAxisVector(prim.axis)
            if let ref = refPlane, planeRelation != .none {
                let rn = CADMath.normalizedOrDefault(ref.axis)
                if planeRelation == .perpendicular {
                    newAx = simd_dot(prim.axis, rn) >= 0 ? rn : -rn
                } else if planeRelation == .parallel {
                    let proj = newAx - rn * simd_dot(newAx, rn)
                    if simd_length(proj) > 1e-4 { newAx = simd_normalize(proj) }
                }
            }
            let b = CADMath.orthonormalBasis(for: newAx)
            prim.axis = b.w
            prim.uAxis = b.u
            if let d1 = d1MM, d1.isFinite, d1 > 0.2 {
                prim.radius1 = d1 / 2000.0
                prim.radius2 = prim.radius1
            }
            if let l = lengthMM, l.isFinite, l > 0.5 {
                prim.length = l / 1000.0
            }

        case .sphere:
            if let d1 = d1MM, d1.isFinite, d1 > 0.5 {
                prim.radius1 = d1 / 2000.0
                prim.radius2 = prim.radius1
                prim.length = prim.radius1 * 2.0
            }

        case .cone:
            var newAx = lockAxisVector(prim.axis)
            if let ref = refPlane, planeRelation != .none {
                let rn = CADMath.normalizedOrDefault(ref.axis)
                if planeRelation == .perpendicular {
                    newAx = simd_dot(prim.axis, rn) >= 0 ? rn : -rn
                } else if planeRelation == .parallel {
                    let proj = newAx - rn * simd_dot(newAx, rn)
                    if simd_length(proj) > 1e-4 { newAx = simd_normalize(proj) }
                }
            }
            let b = CADMath.orthonormalBasis(for: newAx)
            prim.axis = b.w
            prim.uAxis = b.u
            var r1 = prim.radius1
            var r2 = prim.radius2
            if let d1 = d1MM, d1.isFinite, d1 >= 0.1 { r1 = d1 / 2000.0 }
            if let d2 = d2MM, d2.isFinite, d2 >= 0.2 { r2 = d2 / 2000.0 }
            if r1 > r2 {
                swap(&r1, &r2)
                prim.axis = -prim.axis
                let nb = CADMath.orthonormalBasis(for: prim.axis)
                prim.uAxis = nb.u
            }
            prim.radius1 = r1
            prim.radius2 = r2
            if let l = lengthMM, l.isFinite, l > 0.5 {
                prim.length = l / 1000.0
            }
        }

        let samples = extractSamples(mesh: mesh, mask: mask)
        prim.rmsMM = computeRMSMM(pts: samples.pts, prim: prim)
        return prim
    }

    /// Trả về pháp tuyến lý thuyết và khoảng cách có dấu từ điểm p tới hình cơ bản prim.
    private static func theoreticalNormalAndSignedDist(_ p: SIMD3<Float>, prim: CADPrimitive) -> (normal: SIMD3<Float>, signedDist: Float) {
        let ax = CADMath.normalizedOrDefault(prim.axis)
        switch prim.kind {
        case .plane:
            return (ax, simd_dot(p - prim.origin, ax))
        case .cylinder:
            let rel = p - prim.origin
            let radial = rel - ax * simd_dot(rel, ax)
            let rLen = simd_length(radial)
            let rDir = rLen > 1e-6 ? (radial / rLen) : CADMath.orthonormalBasis(for: ax).u
            return (rDir, rLen - prim.radius1)
        case .sphere:
            let rel = p - prim.origin
            let len = simd_length(rel)
            let dir = len > 1e-6 ? (rel / len) : SIMD3<Float>(0, 0, 1)
            return (dir, len - prim.radius1)
        case .cone:
            let rel = p - prim.origin
            let t = simd_dot(rel, ax)
            let radial = rel - ax * t
            let rho = simd_length(radial)
            let rDir = rho > 1e-6 ? (radial / rho) : CADMath.orthonormalBasis(for: ax).u
            let slope = prim.length > 1e-5 ? (prim.radius2 - prim.radius1) / prim.length : 0
            let rAtT = prim.radius1 + slope * (t + prim.length * 0.5)
            let cosA = 1.0 / sqrt(1.0 + slope * slope)
            let sinA = slope * cosA
            let normal = CADMath.normalizedOrDefault(rDir * cosA - ax * sinA, fallback: rDir)
            return (normal, (rho - rAtT) * cosA)
        }
    }

    /// Cập nhật lại RMS trực tiếp theo vùng đỉnh đang chọn (dùng khi kéo dải băng chuyền).
    static func recomputeRMS(for prim: CADPrimitive, mesh: MeshData, mask: [Bool]) -> CADPrimitive {
        let samples = extractSamples(mesh: mesh, mask: mask)
        var out = prim
        out.rmsMM = computeRMSMM(pts: samples.pts, prim: out)
        return out
    }

    /// Fit kiểu ScanRuler: nhận diện hình cơ bản từ 1 hoặc nhiều điểm chạm (multi-seed),
    /// dùng multi-scale BFS patch + 2 vòng lan vùng theo mô hình toán học + gọt viền bo cạnh + lọc ngoại lai 2.5σ.
    static func fitFromSeeds(kind: CADPrimitiveKind,
                             mesh: MeshData,
                             neighbors: [[Int]],
                             seeds: [Int]) -> (primitive: CADPrimitive, mask: [Bool])? {
        let vCount = mesh.vertices.count
        let validSeeds = seeds.filter { $0 >= 0 && $0 < vCount && CADMath.isFiniteVec(mesh.vertices[$0]) }
        guard !validSeeds.isEmpty, neighbors.count == vCount, mesh.normals.count == vCount else { return nil }

        let minCount: Int
        let cosNormalAgree: Float
        switch kind {
        case .plane: minCount = 6; cosNormalAgree = cos(25.0 * Float.pi / 180.0)
        case .cylinder: minCount = 12; cosNormalAgree = cos(32.0 * Float.pi / 180.0)
        case .sphere: minCount = 10; cosNormalAgree = cos(38.0 * Float.pi / 180.0)
        case .cone: minCount = 16; cosNormalAgree = cos(32.0 * Float.pi / 180.0)
        }

        func fitByKind(_ mask: [Bool]) -> CADPrimitive? {
            switch kind {
            case .plane: return fitPlane(mesh: mesh, mask: mask)
            case .cylinder: return fitCylinder(mesh: mesh, mask: mask)
            case .sphere: return fitSphere(mesh: mesh, mask: mask)
            case .cone: return fitCone(mesh: mesh, mask: mask)
            }
        }

        func collectPatch(limit: Int) -> [Bool] {
            var mask = [Bool](repeating: false, count: vCount)
            var queue: [Int] = []
            queue.reserveCapacity(min(vCount, limit))
            for s in validSeeds where !mask[s] {
                mask[s] = true
                queue.append(s)
            }
            var head = 0
            while head < queue.count && queue.count < limit {
                let cur = queue[head]; head += 1
                for nb in neighbors[cur] where !mask[nb] {
                    guard CADMath.isFiniteVec(mesh.vertices[nb]) else { continue }
                    mask[nb] = true
                    queue.append(nb)
                    if queue.count >= limit { break }
                }
            }
            return mask
        }

        let patchLimits = [1200, 4500, 14000]
        var lastCount = -1

        for limit in patchLimits {
            let patchMask = collectPatch(limit: limit)
            let pCount = patchMask.reduce(0) { $0 + ($1 ? 1 : 0) }
            guard pCount >= minCount else { continue }
            if pCount == lastCount { break }
            lastCount = pCount

            guard var model = fitByKind(patchMask) else { continue }
            var sigma = max(Float(0.001), model.rmsMM / 1000.0)
            var grownMask = [Bool](repeating: false, count: vCount)
            var grownCount = 0

            // 2 vòng lan vùng có dẫn hướng theo mô hình (distance + normal agreement)
            for _ in 0..<2 {
                let distTol = max(3.5 * sigma, Float(0.0018))
                grownMask = [Bool](repeating: false, count: vCount)
                var queue: [Int] = []
                queue.reserveCapacity(min(vCount, 8192))
                for s in validSeeds where !grownMask[s] {
                    grownMask[s] = true
                    queue.append(s)
                }
                var head = 0
                while head < queue.count {
                    let cur = queue[head]; head += 1
                    for nb in neighbors[cur] where !grownMask[nb] {
                        let p = mesh.vertices[nb]
                        guard CADMath.isFiniteVec(p) else { continue }
                        let eval = theoreticalNormalAndSignedDist(p, prim: model)
                        guard abs(eval.signedDist) <= distTol else { continue }
                        let nv = CADMath.normalizedOrDefault(mesh.normals[nb])
                        if abs(simd_dot(nv, eval.normal)) >= cosNormalAgree {
                            grownMask[nb] = true
                            queue.append(nb)
                        }
                    }
                }
                grownCount = queue.count
                if grownCount < minCount { break }
                if let refit = fitByKind(grownMask) {
                    model = refit
                    sigma = max(Float(0.0008), model.rmsMM / 1000.0)
                }
            }

            guard grownCount >= minCount else { continue }

            // Gọt tối đa 4 vòng mép bo cạnh (rim edge peeling)
            var tilts: [Float] = []
            tilts.reserveCapacity(min(grownCount, 2000))
            let tiltStep = max(1, grownCount / 2000)
            var seenIdx = 0
            for i in 0..<vCount where grownMask[i] {
                if seenIdx % tiltStep == 0 {
                    let eval = theoreticalNormalAndSignedDist(mesh.vertices[i], prim: model)
                    let nv = CADMath.normalizedOrDefault(mesh.normals[i])
                    let d = min(Float(1.0), abs(simd_dot(nv, eval.normal)))
                    tilts.append(acos(d))
                }
                seenIdx += 1
            }
            if !tilts.isEmpty {
                tilts.sort()
                let medTilt = tilts[tilts.count / 2]
                let peelCutoff = max(2.0 * medTilt, 10.0 * Float.pi / 180.0)
                for _ in 0..<4 {
                    var toPeel: [Int] = []
                    for i in 0..<vCount where grownMask[i] {
                        let isBoundary = neighbors[i].contains { !grownMask[$0] }
                        guard isBoundary else { continue }
                        let eval = theoreticalNormalAndSignedDist(mesh.vertices[i], prim: model)
                        let nv = CADMath.normalizedOrDefault(mesh.normals[i])
                        let tilt = acos(min(Float(1.0), abs(simd_dot(nv, eval.normal))))
                        if tilt > peelCutoff {
                            toPeel.append(i)
                        }
                    }
                    if toPeel.isEmpty || (grownCount - toPeel.count) < minCount { break }
                    for idx in toPeel { grownMask[idx] = false }
                    grownCount -= toPeel.count
                }
            }

            // Lọc ngoại lai 2.5σ để fit lần cuối sắc nét nhất
            let clipTol = max(2.5 * sigma, Float(0.0015))
            var clippedMask = [Bool](repeating: false, count: vCount)
            var clippedCount = 0
            for i in 0..<vCount where grownMask[i] {
                let eval = theoreticalNormalAndSignedDist(mesh.vertices[i], prim: model)
                if abs(eval.signedDist) <= clipTol {
                    clippedMask[i] = true
                    clippedCount += 1
                }
            }
            let finalMask = clippedCount >= minCount ? clippedMask : grownMask
            guard let finalPrim = fitByKind(finalMask) else { continue }

            // Kiểm tra kích thước hợp lý
            if kind == .sphere || kind == .cylinder {
                if !finalPrim.radius1.isFinite || finalPrim.radius1 < 0.0015 || finalPrim.radius1 > 2.0 {
                    continue
                }
            }
            return (finalPrim, finalMask)
        }
        return nil
    }

    /// Giữ cứng đường kính đo thước kẹp (knownDiameter) rồi refit tâm / trục bằng Gauss-Newton.
    static func refitWithHeldDiameter(base: CADPrimitive,
                                      mesh: MeshData,
                                      mask: [Bool],
                                      diameterMM: Float) -> CADPrimitive {
        let heldR = max(0.001, Double(diameterMM) / 2000.0)
        var out = base
        let samples = extractSamples(mesh: mesh, mask: mask)
        let pts = samples.pts

        switch base.kind {
        case .sphere:
            out.radius1 = Float(heldR)
            out.radius2 = Float(heldR)
            out.length = Float(heldR * 2.0)
            guard pts.count >= 4 else { return out }
            var cCur = SIMD3<Double>(Double(base.origin.x), Double(base.origin.y), Double(base.origin.z))
            var lambda = 1e-3
            func costOf(_ c: SIMD3<Double>) -> Double {
                var sum = 0.0
                for p in pts {
                    let dp = SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)) - c
                    let e = simd_length(dp) - heldR
                    sum += e * e
                }
                return sum
            }
            var curCost = costOf(cCur)
            for _ in 0..<10 {
                var jtj = [[Double]](repeating: [Double](repeating: 0, count: 3), count: 3)
                var jtr = [Double](repeating: 0, count: 3)
                for p in pts {
                    let diff = SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)) - cCur
                    let dist = simd_length(diff)
                    guard dist > 1e-8 else { continue }
                    let inv = -1.0 / dist
                    let j = [diff.x * inv, diff.y * inv, diff.z * inv]
                    let err = dist - heldR
                    for a in 0..<3 {
                        jtr[a] -= j[a] * err
                        for b in a..<3 { jtj[a][b] += j[a] * j[b] }
                    }
                }
                for a in 0..<3 {
                    jtj[a][a] += lambda * max(1.0, jtj[a][a])
                    for b in 0..<a { jtj[a][b] = jtj[b][a] }
                }
                guard let step = CADMath.solveLinearSystem(jtj, jtr) else { break }
                let nextC = cCur + SIMD3<Double>(step[0], step[1], step[2])
                let nextCost = costOf(nextC)
                if nextCost < curCost {
                    cCur = nextC; curCost = nextCost; lambda = max(1e-6, lambda * 0.4)
                } else {
                    lambda = min(1e2, lambda * 4.0)
                }
            }
            out.origin = SIMD3<Float>(Float(cCur.x), Float(cCur.y), Float(cCur.z))
            out.rmsMM = computeRMSMM(pts: pts, prim: out)

        case .cylinder:
            out.radius1 = Float(heldR)
            out.radius2 = Float(heldR)
            guard pts.count >= 6 else { return out }
            var originCur = base.origin
            var axisCur = CADMath.normalizedOrDefault(base.axis)
            var lambda = 1e-3
            func evalCyl(_ org: SIMD3<Float>, _ ax: SIMD3<Float>) -> (cost: Double, res: [Double]) {
                var res = [Double](repeating: 0, count: pts.count)
                var cost = 0.0
                for i in 0..<pts.count {
                    let rel = pts[i] - org
                    let radial = rel - ax * simd_dot(rel, ax)
                    let e = Double(simd_length(radial)) - heldR
                    res[i] = e
                    cost += e * e
                }
                return (cost, res)
            }
            for _ in 0..<10 {
                let basis = CADMath.orthonormalBasis(for: axisCur)
                let cur = evalCyl(originCur, axisCur)
                let h: Double = 1e-4
                var cols: [[Double]] = []
                cols.reserveCapacity(4)
                for pIdx in 0..<4 {
                    var nOrg = originCur, nAx = axisCur
                    switch pIdx {
                    case 0: nOrg += basis.u * Float(h)
                    case 1: nOrg += basis.v * Float(h)
                    case 2: nAx = CADMath.normalizedOrDefault(axisCur + basis.u * Float(h))
                    default: nAx = CADMath.normalizedOrDefault(axisCur + basis.v * Float(h))
                    }
                    let ev = evalCyl(nOrg, nAx)
                    var col = [Double](repeating: 0, count: pts.count)
                    for i in 0..<pts.count { col[i] = (ev.res[i] - cur.res[i]) / h }
                    cols.append(col)
                }
                var jtj = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
                var jtr = [Double](repeating: 0, count: 4)
                for i in 0..<pts.count {
                    let r = cur.res[i]
                    for a in 0..<4 {
                        let ja = cols[a][i]
                        jtr[a] -= ja * r
                        for b in a..<4 { jtj[a][b] += ja * cols[b][i] }
                    }
                }
                for a in 0..<4 {
                    jtj[a][a] += lambda * max(1.0, jtj[a][a])
                    for b in 0..<a { jtj[a][b] = jtj[b][a] }
                }
                guard let step = CADMath.solveLinearSystem(jtj, jtr) else { break }
                let nOrg = originCur + basis.u * Float(step[0]) + basis.v * Float(step[1])
                let nAx = CADMath.normalizedOrDefault(axisCur + basis.u * Float(step[2]) + basis.v * Float(step[3]))
                let nextEv = evalCyl(nOrg, nAx)
                if nextEv.cost < cur.cost {
                    originCur = nOrg; axisCur = nAx; lambda = max(1e-6, lambda * 0.4)
                } else {
                    lambda = min(1e2, lambda * 4.0)
                }
            }
            let midShift = simd_dot(base.origin - originCur, axisCur)
            out.origin = originCur + axisCur * midShift
            let fb = CADMath.orthonormalBasis(for: axisCur)
            out.axis = fb.w
            out.uAxis = fb.u
            out.rmsMM = computeRMSMM(pts: pts, prim: out)

        default:
            break
        }
        return out
    }
}

// MARK: - Mesh Editing, Alignment & Feature-Preserving Smoothing

enum CADMeshEditor {
    static func recomputeNormals(_ mesh: inout MeshData) {
        let vCount = mesh.vertices.count
        var nSum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var k = 0
        while k + 2 < mesh.indices.count {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            if i0 >= 0 && i0 < vCount && i1 >= 0 && i1 < vCount && i2 >= 0 && i2 < vCount {
                let fn = simd_cross(mesh.vertices[i1] - mesh.vertices[i0], mesh.vertices[i2] - mesh.vertices[i0])
                if CADMath.isFiniteVec(fn) {
                    nSum[i0] += fn; nSum[i1] += fn; nSum[i2] += fn
                }
            }
            k += 3
        }
        var outN = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 1), count: vCount)
        for i in 0..<vCount {
            let fallback = i < mesh.normals.count ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            outN[i] = CADMath.normalizedOrDefault(nSum[i], fallback: CADMath.normalizedOrDefault(fallback))
        }
        mesh.normals = outN
    }

    private static func projectPoint(_ p: SIMD3<Float>, onto prim: CADPrimitive) -> SIMD3<Float> {
        let ax = CADMath.normalizedOrDefault(prim.axis)
        switch prim.kind {
        case .plane:
            let sd = simd_dot(p - prim.origin, ax)
            return p - ax * sd
        case .cylinder:
            let rel = p - prim.origin
            let t = simd_dot(rel, ax)
            let radial = rel - ax * t
            let rLen = simd_length(radial)
            let rDir = rLen > 1e-6 ? (radial / rLen) : CADMath.orthonormalBasis(for: ax).u
            return prim.origin + ax * t + rDir * prim.radius1
        case .sphere:
            let rel = p - prim.origin
            let len = simd_length(rel)
            let dir = len > 1e-6 ? (rel / len) : SIMD3<Float>(0, 0, 1)
            return prim.origin + dir * prim.radius1
        case .cone:
            let rel = p - prim.origin
            let t = simd_dot(rel, ax)
            let radial = rel - ax * t
            let rho = simd_length(radial)
            let rDir = rho > 1e-6 ? (radial / rho) : CADMath.orthonormalBasis(for: ax).u
            let slope = prim.length > 1e-5 ? (prim.radius2 - prim.radius1) / prim.length : 0
            let rAtT = max(0.0005, prim.radius1 + slope * (t + prim.length * 0.5))
            let cosA = 1.0 / sqrt(1.0 + slope * slope)
            let sinA = slope * cosA
            // Orthogonal surface normal direction on cone
            let normal = rDir * cosA - ax * sinA
            let signedDist = (rho - rAtT) * cosA
            return p - normal * signedDist
        }
    }

    static func snapMesh(mesh: MeshData,
                         mask: [Bool],
                         neighbors: [[Int]],
                         to primitive: CADPrimitive,
                         featherRings: Int = 2) -> MeshData {
        var out = mesh
        let vCount = out.vertices.count
        guard mask.count == vCount else { return out }

        var weights = [Float](repeating: 0, count: vCount)
        var frontier: [Int] = []
        for i in 0..<vCount where mask[i] {
            weights[i] = 1.0
            frontier.append(i)
        }

        if featherRings > 0 && neighbors.count == vCount {
            for ring in 1...featherRings {
                let w = Float(featherRings + 1 - ring) / Float(featherRings + 1)
                var nextFrontier: [Int] = []
                for v in frontier {
                    for nb in neighbors[v] where weights[nb] == 0 {
                        weights[nb] = w
                        nextFrontier.append(nb)
                    }
                }
                frontier = nextFrontier
                if frontier.isEmpty { break }
            }
        }

        for i in 0..<vCount {
            let w = weights[i]
            if w <= 0 { continue }
            let p = out.vertices[i]
            guard CADMath.isFiniteVec(p) else { continue }
            let projected = projectPoint(p, onto: primitive)
            if CADMath.isFiniteVec(projected) {
                out.vertices[i] = p + (projected - p) * w
            }
        }
        recomputeNormals(&out)
        return out
    }

    static func featurePreservingSmooth(mesh: MeshData,
                                        neighbors: [[Int]],
                                        iterations: Int = 2,
                                        sharpnessDeg: Float = 28.0) -> MeshData {
        var out = mesh
        let vCount = out.vertices.count
        guard vCount > 0, neighbors.count == vCount, out.normals.count == vCount else { return out }
        let cosSharp = cos(sharpnessDeg * Float.pi / 180.0)
        var updated = out.vertices

        for _ in 0..<max(1, iterations) {
            for i in 0..<vCount {
                let p = out.vertices[i]
                let n = CADMath.normalizedOrDefault(out.normals[i])
                let nbs = neighbors[i]
                guard !nbs.isEmpty else { continue }
                var sum = SIMD3<Float>()
                var wSum: Float = 0
                for j in nbs {
                    let nj = CADMath.normalizedOrDefault(out.normals[j])
                    let d = simd_dot(n, nj)
                    if d < cosSharp { continue }
                    let w = max(0.05, (d - cosSharp) / max(0.01, 1.0 - cosSharp))
                    sum += out.vertices[j] * w
                    wSum += w
                }
                if wSum > 1e-4 {
                    let avg = sum / wSum
                    // Smooth mostly along normal to suppress bumpiness while keeping silhouette edges crisp
                    let delta = simd_dot(avg - p, n) * n
                    updated[i] = p + delta * 0.65
                } else {
                    updated[i] = p
                }
            }
            out.vertices = updated
            recomputeNormals(&out)
        }
        return out
    }

    static func alignWorld(mesh: MeshData,
                           primitives: [CADPrimitive],
                           basePlane: CADPrimitive,
                           secondary: CADPrimitive?) -> (MeshData, [CADPrimitive]) {
        // Align basePlane normal -> +Z (SolidWorks Top Plane) and basePlane.origin -> z = 0
        let zAxis = CADMath.normalizedOrDefault(basePlane.axis)
        let b1 = CADMath.orthonormalBasis(for: zAxis)
        var rMat = simd_float3x3(rows: [b1.u, b1.v, b1.w])

        // Optional secondary alignment
        if let sec = secondary, sec.kind == .plane {
            let n2Rot = rMat * CADMath.normalizedOrDefault(sec.axis)
            let h = SIMD2<Float>(n2Rot.x, n2Rot.y)
            let hLen = simd_length(h)
            if hLen > 0.2 {
                let ang = -atan2(h.y, h.x)
                let c = cos(ang), s = sin(ang)
                let rz = simd_float3x3(rows: [
                    SIMD3<Float>(c, -s, 0),
                    SIMD3<Float>(s, c, 0),
                    SIMD3<Float>(0, 0, 1)
                ])
                rMat = rz * rMat
            }
        }

        let p0Rot = rMat * basePlane.origin
        var shift = SIMD3<Float>(0, 0, -p0Rot.z)
        if let sec = secondary, sec.kind != .plane {
            let secRot = rMat * sec.origin
            shift.x = -secRot.x
            shift.y = -secRot.y
        }

        var outMesh = mesh
        for i in 0..<outMesh.vertices.count {
            outMesh.vertices[i] = rMat * outMesh.vertices[i] + shift
        }
        for i in 0..<outMesh.normals.count {
            outMesh.normals[i] = CADMath.normalizedOrDefault(rMat * outMesh.normals[i])
        }

        var outPrims: [CADPrimitive] = []
        outPrims.reserveCapacity(primitives.count)
        for p in primitives {
            var q = p
            q.origin = rMat * p.origin + shift
            q.axis = CADMath.normalizedOrDefault(rMat * p.axis)
            let nb = CADMath.orthonormalBasis(for: q.axis)
            let uCand = rMat * p.uAxis
            let uProj = uCand - q.axis * simd_dot(uCand, q.axis)
            q.uAxis = simd_length(uProj) > 1e-4 ? simd_normalize(uProj) : nb.u
            outPrims.append(q)
        }
        return (outMesh, outPrims)
    }

    /// Chỉnh vị trí / kích thước theo ràng buộc riêng của hình (slideAxis, kéo từng đầu +, -),
    /// theo hệ trục riêng của khối (localDeltaMM / localRotDeg) hoặc hệ trục thế giới (worldDeltaMM / rotDeg).
    static func transformPrimitive(_ prim: CADPrimitive,
                                   slideAxisMM: Float = 0,
                                   topEndDeltaMM: Float = 0,
                                   bottomEndDeltaMM: Float = 0,
                                   radius1DeltaMM: Float = 0,
                                   radius2DeltaMM: Float = 0,
                                   worldDeltaMM: SIMD3<Float> = SIMD3<Float>(),
                                   rotDeg: SIMD3<Float> = SIMD3<Float>(),
                                   localDeltaMM: SIMD3<Float> = SIMD3<Float>(),
                                   localRotDeg: SIMD3<Float> = SIMD3<Float>()) -> CADPrimitive {
        var out = prim
        let w = CADMath.normalizedOrDefault(out.axis)
        let uProjInit = out.uAxis - w * simd_dot(out.uAxis, w)
        let u = simd_length(uProjInit) > 1e-4 ? simd_normalize(uProjInit) : CADMath.orthonormalBasis(for: w).u
        let v = CADMath.normalizedOrDefault(simd_cross(w, u))

        // 1. Trượt dọc đúng trục/pháp tuyến riêng của hình
        if slideAxisMM != 0 {
            out.origin += w * (slideAxisMM / 1000.0)
        }

        // 2. Kéo riêng đầu + (top) hoặc đầu - (bottom) dọc trục, giữ nguyên đầu đối diện
        if (topEndDeltaMM != 0 || bottomEndDeltaMM != 0) && (out.kind == .cylinder || out.kind == .cone) {
            let newLen = max(0.003, out.length + (topEndDeltaMM + bottomEndDeltaMM) / 1000.0)
            let actualShift = (topEndDeltaMM - bottomEndDeltaMM) * 0.5 / 1000.0
            out.origin += w * actualShift
            out.length = newLen
        }

        // 3. Thay đổi bán kính / kích thước mặt phẳng
        if radius1DeltaMM != 0 {
            let nextR1 = max(0.001, out.radius1 + radius1DeltaMM / 1000.0)
            out.radius1 = nextR1
            if out.kind == .cylinder || out.kind == .sphere {
                out.radius2 = nextR1
            }
            if out.kind == .sphere {
                out.length = nextR1 * 2.0
            }
        }
        if radius2DeltaMM != 0 {
            if out.kind == .plane || out.kind == .cone {
                out.radius2 = max(0.001, out.radius2 + radius2DeltaMM / 1000.0)
            }
        }

        // 4. Dịch theo hệ trục riêng của khối (X=u, Y=v, Z=trục hình w)
        if localDeltaMM.x != 0 || localDeltaMM.y != 0 || localDeltaMM.z != 0 {
            out.origin += (u * localDeltaMM.x + v * localDeltaMM.y + w * localDeltaMM.z) / 1000.0
        }

        // 5. Dịch tự do theo hệ trục thế giới XYZ
        if worldDeltaMM.x != 0 || worldDeltaMM.y != 0 || worldDeltaMM.z != 0 {
            out.origin += worldDeltaMM / 1000.0
        }

        // 6. Xoay quanh trục riêng của khối (RX=u, RY=v, RZ=w)
        if localRotDeg.x != 0 || localRotDeg.y != 0 || localRotDeg.z != 0 {
            var q = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            if localRotDeg.x != 0 { q = simd_quatf(angle: localRotDeg.x * .pi / 180.0, axis: u) * q }
            if localRotDeg.y != 0 { q = simd_quatf(angle: localRotDeg.y * .pi / 180.0, axis: v) * q }
            if localRotDeg.z != 0 { q = simd_quatf(angle: localRotDeg.z * .pi / 180.0, axis: w) * q }
            let newAx = CADMath.normalizedOrDefault(q.act(out.axis))
            let uCand = q.act(out.uAxis)
            let uProj = uCand - newAx * simd_dot(uCand, newAx)
            out.axis = newAx
            out.uAxis = simd_length(uProj) > 1e-4 ? simd_normalize(uProj) : CADMath.orthonormalBasis(for: newAx).u
        }

        // 7. Xoay tự do quanh trục thế giới X / Y / Z
        if rotDeg.x != 0 || rotDeg.y != 0 || rotDeg.z != 0 {
            var q = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            if rotDeg.x != 0 { q = simd_quatf(angle: rotDeg.x * .pi / 180.0, axis: SIMD3<Float>(1, 0, 0)) * q }
            if rotDeg.y != 0 { q = simd_quatf(angle: rotDeg.y * .pi / 180.0, axis: SIMD3<Float>(0, 1, 0)) * q }
            if rotDeg.z != 0 { q = simd_quatf(angle: rotDeg.z * .pi / 180.0, axis: SIMD3<Float>(0, 0, 1)) * q }
            let newAx = CADMath.normalizedOrDefault(q.act(out.axis))
            let uCand = q.act(out.uAxis)
            let uProj = uCand - newAx * simd_dot(uCand, newAx)
            out.axis = newAx
            out.uAxis = simd_length(uProj) > 1e-4 ? simd_normalize(uProj) : CADMath.orthonormalBasis(for: newAx).u
        }
        return out
    }

    /// Đổi nhanh trục 90° quanh uAxis khi thuật toán tự động nhận nhầm hướng ngang/dọc.
    static func flipPrimitiveAxis90(_ prim: CADPrimitive) -> CADPrimitive {
        var out = prim
        let q = simd_quatf(angle: Float.pi * 0.5, axis: CADMath.normalizedOrDefault(out.uAxis, fallback: SIMD3<Float>(1, 0, 0)))
        let newAx = CADMath.normalizedOrDefault(q.act(out.axis))
        let basis = CADMath.orthonormalBasis(for: newAx)
        out.axis = basis.w
        out.uAxis = basis.u
        return out
    }

    /// Phóng/thu đều toàn bộ mesh + tất cả hình CAD đã lưu + candidate quanh điểm neo pivot.
    static func scaleGlobalModel(mesh: MeshData,
                                 primitives: [CADPrimitive],
                                 candidate: CADPrimitive?,
                                 pivot: SIMD3<Float>,
                                 factor: Float) -> (mesh: MeshData, primitives: [CADPrimitive], candidate: CADPrimitive?) {
        let f = max(0.05, min(20.0, factor))
        var outMesh = mesh
        for i in 0..<outMesh.vertices.count {
            outMesh.vertices[i] = pivot + (outMesh.vertices[i] - pivot) * f
        }

        func scalePrim(_ p: CADPrimitive) -> CADPrimitive {
            var q = p
            q.origin = pivot + (p.origin - pivot) * f
            q.radius1 *= f
            q.radius2 *= f
            q.length *= f
            q.rmsMM *= f
            return q
        }

        let outPrims = primitives.map(scalePrim)
        let outCand = candidate.map(scalePrim)
        return (outMesh, outPrims, outCand)
    }
}

// MARK: - Geometric Measurement Engine

enum CADMeasureEngine {
    static func measure(_ a: CADPrimitive, _ b: CADPrimitive) -> CADMeasurement {
        let axA = CADMath.normalizedOrDefault(a.axis)
        let axB = CADMath.normalizedOrDefault(b.axis)
        let dotAB = max(-1.0, min(1.0, simd_dot(axA, axB)))
        let angleDeg = acos(abs(dotAB)) * 180.0 / Float.pi
        var lines: [String] = []
        var segStart: SIMD3<Float>? = a.origin
        var segEnd: SIMD3<Float>? = b.origin

        switch (a.kind, b.kind) {
        case (.plane, .plane):
            lines.append(String(format: "Góc giữa 2 mặt: %.2f°", angleDeg))
            if angleDeg < 5.0 {
                let distMM = abs(simd_dot(b.origin - a.origin, axA)) * 1000.0
                lines.append(String(format: "Khoảng cách song song: %.2f mm", distMM))
                segStart = b.origin - axA * simd_dot(b.origin - a.origin, axA)
                segEnd = b.origin
            } else {
                lines.append(String(format: "Khoảng cách tâm: %.2f mm", simd_length(b.origin - a.origin) * 1000.0))
            }

        case (.cylinder, .cylinder), (.cone, .cone), (.cylinder, .cone), (.cone, .cylinder):
            lines.append(String(format: "Góc lệch 2 trục: %.2f°", angleDeg))
            let cr = simd_cross(axA, axB)
            let crLen = simd_length(cr)
            if crLen < 0.08 {
                let rel = b.origin - a.origin
                let perp = rel - axA * simd_dot(rel, axA)
                let distMM = simd_length(perp) * 1000.0
                lines.append(String(format: "Khoảng cách tâm-tâm: %.2f mm", distMM))
                if distMM < 0.25 { lines.append("Gần như đồng tâm") }
                segStart = a.origin
                segEnd = a.origin + perp
            } else {
                let n = cr / crLen
                let minDistMM = abs(simd_dot(b.origin - a.origin, n)) * 1000.0
                lines.append(String(format: "Khoảng cách chéo 2 trục: %.2f mm", minDistMM))
            }

        case (.plane, _), (_, .plane):
            let pl = a.kind == .plane ? a : b
            let ot = a.kind == .plane ? b : a
            let n = CADMath.normalizedOrDefault(pl.axis)
            let signedD = simd_dot(ot.origin - pl.origin, n)
            let distMM = abs(signedD) * 1000.0
            lines.append(String(format: "Tâm → mặt phẳng: %.2f mm", distMM))
            if ot.kind != .sphere {
                let axisToPlaneDeg = asin(min(1.0, abs(simd_dot(n, CADMath.normalizedOrDefault(ot.axis))))) * 180.0 / Float.pi
                lines.append(String(format: "Góc trục ↔ mặt: %.2f°", axisToPlaneDeg))
            }
            segStart = ot.origin
            segEnd = ot.origin - n * signedD

        default:
            let distMM = simd_length(b.origin - a.origin) * 1000.0
            lines.append(String(format: "Khoảng cách tâm-tâm: %.2f mm", distMM))
        }

        return CADMeasurement(title: "\(a.name) ↔ \(b.name)", lines: lines, segmentStart: segStart, segmentEnd: segEnd)
    }
}

// MARK: - SceneKit Overlay Builder

enum CADOverlayBuilder {
    private static func orientationNode(originScn: SIMD3<Float>, dirScn: SIMD3<Float>) -> SCNNode {
        let holder = SCNNode()
        holder.position = SCNVector3(originScn.x, originScn.y, originScn.z)
        let targetY = CADMath.normalizedOrDefault(dirScn, fallback: SIMD3<Float>(0, 1, 0))
        let up = SIMD3<Float>(0, 1, 0)
        let d = simd_dot(up, targetY)
        if d < -0.9995 {
            holder.simdOrientation = simd_quatf(angle: .pi, axis: SIMD3<Float>(1, 0, 0))
        } else if d < 0.9995 {
            holder.simdOrientation = simd_quatf(from: up, to: targetY)
        }
        return holder
    }

    static func makePrimitiveOverlayNode(_ prim: CADPrimitive,
                                         centerScn: SIMD3<Float>,
                                         isPreview: Bool,
                                         isSelected: Bool) -> SCNNode {
        let orgScn = meshFlip(prim.origin) - centerScn
        let axScn = CADMath.normalizedOrDefault(meshFlip(prim.axis), fallback: SIMD3<Float>(0, 1, 0))
        let holder = orientationNode(originScn: orgScn, dirScn: axScn)

        let baseColor: UIColor
        if isPreview {
            baseColor = UIColor(red: 0.15, green: 0.90, blue: 0.98, alpha: 0.42)
        } else if isSelected {
            baseColor = UIColor(red: 1.0, green: 0.82, blue: 0.18, alpha: 0.46)
        } else {
            baseColor = UIColor(red: 0.30, green: 0.65, blue: 1.0, alpha: 0.28)
        }

        let mat = SCNMaterial()
        mat.lightingModel = .blinn
        mat.diffuse.contents = baseColor
        mat.specular.contents = UIColor(white: 0.3, alpha: 1.0)
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false

        let geom: SCNGeometry
        switch prim.kind {
        case .plane:
            let f = prim.frame
            holder.simdOrientation = simd_quatf(simd_float3x3(columns: (meshFlip(f.u), meshFlip(f.w), -meshFlip(f.v))))
            let box = SCNBox(
                width: CGFloat(prim.radius1 * 2.0),
                height: 0.0008,
                length: CGFloat(prim.radius2 * 2.0),
                chamferRadius: 0
            )
            geom = box
        case .cylinder:
            geom = SCNCylinder(
                radius: CGFloat(max(0.001, prim.radius1)),
                height: CGFloat(max(0.004, prim.length))
            )
        case .sphere:
            geom = SCNSphere(radius: CGFloat(max(0.0015, prim.radius1)))
        case .cone:
            geom = SCNCone(
                topRadius: CGFloat(max(0.0005, prim.radius2)),
                bottomRadius: CGFloat(max(0.0005, prim.radius1)),
                height: CGFloat(max(0.004, prim.length))
            )
        }
        geom.materials = [mat]
        let meshChild = SCNNode(geometry: geom)
        holder.addChildNode(meshChild)

        // Yellow center axis rod (Plane normal / Cylinder & Cone axis)
        let rodMat = SCNMaterial()
        rodMat.lightingModel = .constant
        rodMat.diffuse.contents = isSelected ? UIColor.systemYellow : (isPreview ? UIColor.cyan : UIColor(red: 1.0, green: 0.85, blue: 0.25, alpha: 0.9))
        if prim.kind != .sphere {
            let rodLen: CGFloat = prim.kind == .plane
                ? CGFloat(max(0.025, min(0.12, max(prim.radius1, prim.radius2) * 0.9)))
                : CGFloat(max(0.02, prim.length * 1.28))
            let rod = SCNCylinder(radius: 0.0007, height: rodLen)
            rod.materials = [rodMat]
            let rodNode = SCNNode(geometry: rod)
            if prim.kind == .plane {
                rodNode.position = SCNVector3(0, Float(rodLen * 0.5), 0)
            }
            holder.addChildNode(rodNode)
        }

        // Center dot
        let dotR: CGFloat = CGFloat(max(0.0016, min(0.0045, max(prim.radius1, 0.01) * 0.08)))
        let dot = SCNSphere(radius: dotR)
        dot.materials = [rodMat]
        holder.addChildNode(SCNNode(geometry: dot))

        return holder
    }

    static func makeMeasurementLineNode(start: SIMD3<Float>, end: SIMD3<Float>, centerScn: SIMD3<Float>) -> SCNNode? {
        let p0 = meshFlip(start) - centerScn
        let p1 = meshFlip(end) - centerScn
        let diff = p1 - p0
        let len = simd_length(diff)
        guard len.isFinite && len > 0.0005 else { return nil }
        let mid = (p0 + p1) * 0.5
        let holder = orientationNode(originScn: mid, dirScn: diff / len)
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = UIColor.systemYellow
        let line = SCNCylinder(radius: 0.0011, height: CGFloat(len))
        line.materials = [mat]
        holder.addChildNode(SCNNode(geometry: line))
        return holder
    }

    /// Gizmo 3 trục màu RGB (X Đỏ, Y Xanh lá, Z Xanh dương) vẽ đè lên mesh (readsFromDepthBuffer = false).
    static func makeAxisGizmoNode(at origin: SIMD3<Float>,
                                  xAxis: SIMD3<Float>,
                                  yAxis: SIMD3<Float>,
                                  zAxis: SIMD3<Float>,
                                  centerScn: SIMD3<Float>,
                                  armLength: Float) -> SCNNode {
        let root = SCNNode()
        root.renderingOrder = 60
        let oScn = meshFlip(origin) - centerScn
        root.position = SCNVector3(oScn.x, oScn.y, oScn.z)
        let len = max(0.028, min(0.18, armLength))
        let shaftR = CGFloat(len * 0.026)
        let tipR = CGFloat(len * 0.078)
        let tipH = CGFloat(len * 0.24)

        let axes: [(SIMD3<Float>, UIColor)] = [
            (xAxis, .systemRed),
            (yAxis, .systemGreen),
            (zAxis, .systemBlue)
        ]

        for (dirWorld, color) in axes {
            let dirScn = CADMath.normalizedOrDefault(meshFlip(dirWorld), fallback: SIMD3<Float>(0, 1, 0))
            let holder = orientationNode(originScn: SIMD3<Float>(), dirScn: dirScn)
            holder.renderingOrder = 60
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = color
            mat.readsFromDepthBuffer = false
            mat.writesToDepthBuffer = false

            let shaft = SCNCylinder(radius: shaftR, height: CGFloat(len))
            shaft.materials = [mat]
            let shaftNode = SCNNode(geometry: shaft)
            shaftNode.position = SCNVector3(0, len * 0.5, 0)
            shaftNode.renderingOrder = 60
            holder.addChildNode(shaftNode)

            let tip = SCNCone(topRadius: 0, bottomRadius: tipR, height: tipH)
            tip.materials = [mat]
            let tipNode = SCNNode(geometry: tip)
            tipNode.position = SCNVector3(0, len + Float(tipH) * 0.45, 0)
            tipNode.renderingOrder = 60
            holder.addChildNode(tipNode)

            root.addChildNode(holder)
        }
        return root
    }

    /// Mũi tên 2 đầu dọc trục riêng của khối (hiển thị rõ hướng khi trượt dọc trục).
    static func makeSingleAxisArrowNode(at origin: SIMD3<Float>,
                                        axis: SIMD3<Float>,
                                        length: Float,
                                        centerScn: SIMD3<Float>,
                                        color: UIColor) -> SCNNode {
        let oScn = meshFlip(origin) - centerScn
        let axScn = CADMath.normalizedOrDefault(meshFlip(axis), fallback: SIMD3<Float>(0, 1, 0))
        let holder = orientationNode(originScn: oScn, dirScn: axScn)
        holder.renderingOrder = 55

        let len = max(0.05, min(0.45, length))
        let shaftR = CGFloat(max(0.0011, min(0.0024, len * 0.014)))
        let tipR = shaftR * 3.1
        let tipH = tipR * 2.8

        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = color
        mat.readsFromDepthBuffer = false
        mat.writesToDepthBuffer = false

        let shaft = SCNCylinder(radius: shaftR, height: CGFloat(len))
        shaft.materials = [mat]
        let shaftNode = SCNNode(geometry: shaft)
        shaftNode.renderingOrder = 55
        holder.addChildNode(shaftNode)

        let topTip = SCNCone(topRadius: 0, bottomRadius: tipR, height: tipH)
        topTip.materials = [mat]
        let topNode = SCNNode(geometry: topTip)
        topNode.position = SCNVector3(0, len * 0.5 + Float(tipH) * 0.4, 0)
        topNode.renderingOrder = 55
        holder.addChildNode(topNode)

        let botTip = SCNCone(topRadius: tipR, bottomRadius: 0, height: tipH)
        botTip.materials = [mat]
        let botNode = SCNNode(geometry: botTip)
        botNode.position = SCNVector3(0, -len * 0.5 - Float(tipH) * 0.4, 0)
        botNode.renderingOrder = 55
        holder.addChildNode(botNode)

        return holder
    }
}

// MARK: - SolidWorks STEP AP214 Exporter (mm)

enum CADStepExportError: LocalizedError {
    case emptyPrimitives

    var errorDescription: String? {
        "Chưa có hình CAD nào để xuất .STEP"
    }
}

private final class STEPBuilder {
    private var nextID = 10
    private var lines: [String] = []

    @discardableResult
    func add(_ expr: String) -> Int {
        let id = nextID
        nextID += 1
        lines.append("#\(id)=\(expr);")
        return id
    }

    static func fmt(_ v: Double) -> String {
        if abs(v) < 1e-9 { return "0.0" }
        return String(format: "%.6f", v)
    }

    func cartesianPoint(_ p: SIMD3<Double>) -> Int {
        add("CARTESIAN_POINT('',(\(Self.fmt(p.x)),\(Self.fmt(p.y)),\(Self.fmt(p.z))))")
    }

    func direction(_ d: SIMD3<Double>) -> Int {
        let len = simd_length(d)
        let n = len > 1e-12 ? (d / len) : SIMD3<Double>(0, 0, 1)
        return add("DIRECTION('',(\(Self.fmt(n.x)),\(Self.fmt(n.y)),\(Self.fmt(n.z))))")
    }

    func axis2(_ origin: SIMD3<Double>, _ zDir: SIMD3<Double>, _ xDir: SIMD3<Double>) -> Int {
        let p = cartesianPoint(origin)
        let z = direction(zDir)
        let x = direction(xDir)
        return add("AXIS2_PLACEMENT_3D('',#\(p),#\(z),#\(x))")
    }

    func vertex(_ p: SIMD3<Double>) -> Int {
        let cp = cartesianPoint(p)
        return add("VERTEX_POINT('',#\(cp))")
    }

    func lineEdge(vStart: Int, vEnd: Int, pStart: SIMD3<Double>, pEnd: SIMD3<Double>) -> Int {
        let cp = cartesianPoint(pStart)
        let dir = direction(pEnd - pStart)
        let vec = add("VECTOR('',#\(dir),1.0)")
        let ln = add("LINE('',#\(cp),#\(vec))")
        return add("EDGE_CURVE('',#\(vStart),#\(vEnd),#\(ln),.T.)")
    }

    func circleEdge(vStart: Int, vEnd: Int, center: SIMD3<Double>, zDir: SIMD3<Double>, xDir: SIMD3<Double>, radius: Double) -> Int {
        let ax = axis2(center, zDir, xDir)
        let circ = add("CIRCLE('',#\(ax),\(Self.fmt(radius)))")
        return add("EDGE_CURVE('',#\(vStart),#\(vEnd),#\(circ),.T.)")
    }

    func faceLoop(_ orientedPairs: [(Int, Bool)]) -> Int {
        let oeIDs = orientedPairs.map { pair -> String in
            let sense = pair.1 ? ".T." : ".F."
            let oe = add("ORIENTED_EDGE('',*,*,#\(pair.0),\(sense))")
            return "#\(oe)"
        }
        let loop = add("EDGE_LOOP('',(\(oeIDs.joined(separator: ","))))")
        return add("FACE_OUTER_BOUND('',#\(loop),.T.)")
    }

    func safeName(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
        return cleaned.isEmpty ? fallback : cleaned
    }

    func buildDocument(modelName: String, representationItems: [Int]) -> String {
        let appCtx = add("APPLICATION_CONTEXT('core data for automotive mechanical design processes')")
        _ = add("APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#\(appCtx))")
        let prodCtx = add("PRODUCT_CONTEXT('',#\(appCtx),'mechanical')")
        let safeModel = safeName(modelName, fallback: "Scan3D_CAD")
        let product = add("PRODUCT('\(safeModel)','\(safeModel)','',(#\(prodCtx)))")
        let pdf = add("PRODUCT_DEFINITION_FORMATION('','',#\(product))")
        let pdc = add("PRODUCT_DEFINITION_CONTEXT('part definition',#\(appCtx),'design')")
        let pd = add("PRODUCT_DEFINITION('design','',#\(pdf),#\(pdc))")
        let pds = add("PRODUCT_DEFINITION_SHAPE('','',#\(pd))")

        let uLen = add("(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.))")
        let uAng = add("(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.))")
        let uSol = add("(NAMED_UNIT(*)SI_UNIT($,.STERADIAN.)SOLID_ANGLE_UNIT())")
        let uncert = add("UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.0E-05),#\(uLen),'distance_accuracy_value','confusion accuracy')")
        let geomCtx = add("(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#\(uncert)))GLOBAL_UNIT_ASSIGNED_CONTEXT((#\(uLen),#\(uAng),#\(uSol)))REPRESENTATION_CONTEXT('Context #1','3D Context with UNIT and UNCERTAINTY'))")

        let itemList = representationItems.map { "#\($0)" }.joined(separator: ",")
        let shapeRep = add("SHAPE_REPRESENTATION('',(\(itemList)),#\(geomCtx))")
        _ = add("SHAPE_DEFINITION_REPRESENTATION(#\(pds),#\(shapeRep))")

        let stamp = ISO8601DateFormatter().string(from: Date())
        let header = """
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION(('Scan3D CAD Primitives for SolidWorks'),'2;1');
        FILE_NAME('\(safeModel).step','\(stamp)',('Scan3D'),('Scan3D'),'Scan3D STEP AP214','Scan3D','');
        FILE_SCHEMA(('AUTOMOTIVE_DESIGN'));
        ENDSEC;
        DATA;
        """
        let body = lines.joined(separator: "\n")
        return "\(header)\n\(body)\nENDSEC;\nEND-ISO-10303-21;\n"
    }
}

enum CADStepExporter {
    static func exportSTEP(primitives: [CADPrimitive], baseName: String) throws -> URL {
        guard !primitives.isEmpty else { throw CADStepExportError.emptyPrimitives }

        let sb = STEPBuilder()
        var topItems: [Int] = []
        topItems.reserveCapacity(primitives.count)

        let globalAx = sb.axis2(SIMD3<Double>(0, 0, 0), SIMD3<Double>(0, 0, 1), SIMD3<Double>(1, 0, 0))
        topItems.append(globalAx)

        for (idx, prim) in primitives.enumerated() {
            guard prim.radius1 > 0,
                  prim.kind != .plane || prim.radius2 > 0,
                  prim.kind != .cone || prim.radius2 > prim.radius1,
                  (prim.kind != .cylinder && prim.kind != .cone) || prim.length > 0 else {
                throw NSError(domain: "Scan3D", code: 1, userInfo: [NSLocalizedDescriptionKey: "Kiểm tra kích thước của " + prim.name])
            }
            let label = sb.safeName(prim.name, fallback: "\(prim.kind.defaultPrefix)_\(idx + 1)")
            let o = SIMD3<Double>(Double(prim.origin.x), Double(prim.origin.y), Double(prim.origin.z)) * 1000.0
            let basisF = prim.frame
            let z = SIMD3<Double>(Double(basisF.w.x), Double(basisF.w.y), Double(basisF.w.z))
            let x = SIMD3<Double>(Double(basisF.u.x), Double(basisF.u.y), Double(basisF.u.z))
            let y = SIMD3<Double>(Double(basisF.v.x), Double(basisF.v.y), Double(basisF.v.z))

            switch prim.kind {
            case .plane:
                let hx = Double(prim.radius1) * 1000.0
                let hy = Double(prim.radius2) * 1000.0
                let p0 = o - x * hx - y * hy
                let p1 = o + x * hx - y * hy
                let p2 = o + x * hx + y * hy
                let p3 = o - x * hx + y * hy
                let v0 = sb.vertex(p0), v1 = sb.vertex(p1), v2 = sb.vertex(p2), v3 = sb.vertex(p3)
                let e0 = sb.lineEdge(vStart: v0, vEnd: v1, pStart: p0, pEnd: p1)
                let e1 = sb.lineEdge(vStart: v1, vEnd: v2, pStart: p1, pEnd: p2)
                let e2 = sb.lineEdge(vStart: v2, vEnd: v3, pStart: p2, pEnd: p3)
                let e3 = sb.lineEdge(vStart: v3, vEnd: v0, pStart: p3, pEnd: p0)
                let bound = sb.faceLoop([(e0, true), (e1, true), (e2, true), (e3, true)])
                let plAx = sb.axis2(o, z, x)
                let surf = sb.add("PLANE('',#\(plAx))")
                let face = sb.add("ADVANCED_FACE('\(label)',(#\(bound)),#\(surf),.T.)")
                let shell = sb.add("OPEN_SHELL('\(label)_Shell',(#\(face)))")
                let model = sb.add("SHELL_BASED_SURFACE_MODEL('\(label)',(#\(shell)))")
                topItems.append(model)

            case .cylinder:
                let r = Double(prim.radius1) * 1000.0
                let halfL = Double(prim.length) * 500.0
                let cBot = o - z * halfL
                let cTop = o + z * halfL
                let b0 = cBot + x * r
                let b1 = cBot - x * r
                let t0 = cTop + x * r
                let t1 = cTop - x * r

                let vb0 = sb.vertex(b0), vb1 = sb.vertex(b1)
                let vt0 = sb.vertex(t0), vt1 = sb.vertex(t1)

                let eB0 = sb.circleEdge(vStart: vb0, vEnd: vb1, center: cBot, zDir: z, xDir: x, radius: r)
                let eB1 = sb.circleEdge(vStart: vb1, vEnd: vb0, center: cBot, zDir: z, xDir: -x, radius: r)
                let eT0 = sb.circleEdge(vStart: vt0, vEnd: vt1, center: cTop, zDir: z, xDir: x, radius: r)
                let eT1 = sb.circleEdge(vStart: vt1, vEnd: vt0, center: cTop, zDir: z, xDir: -x, radius: r)
                let eS0 = sb.lineEdge(vStart: vb0, vEnd: vt0, pStart: b0, pEnd: t0)
                let eS1 = sb.lineEdge(vStart: vb1, vEnd: vt1, pStart: b1, pEnd: t1)

                let cylAx = sb.axis2(cBot, z, x)
                let cylSurf = sb.add("CYLINDRICAL_SURFACE('',#\(cylAx),\(STEPBuilder.fmt(r)))")
                let botSurf = sb.add("PLANE('',#\(sb.axis2(cBot, -z, x)))")
                let topSurf = sb.add("PLANE('',#\(sb.axis2(cTop, z, x)))")

                let fSide1 = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eB0, true), (eS1, true), (eT0, false), (eS0, false)]))),#\(cylSurf),.T.)")
                let fSide2 = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eB1, true), (eS0, true), (eT1, false), (eS1, false)]))),#\(cylSurf),.T.)")
                let fBot = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eB1, false), (eB0, false)]))),#\(botSurf),.T.)")
                let fTop = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eT0, true), (eT1, true)]))),#\(topSurf),.T.)")

                let shell = sb.add("CLOSED_SHELL('',(#\(fSide1),#\(fSide2),#\(fBot),#\(fTop)))")
                let solid = sb.add("MANIFOLD_SOLID_BREP('\(label)',#\(shell))")
                topItems.append(solid)

            case .cone:
                let r1 = Double(prim.radius1) * 1000.0
                let r2 = Double(prim.radius2) * 1000.0
                let len = Double(prim.length) * 1000.0
                let halfL = len * 0.5
                let semiAngle = atan2(r2 - r1, len)
                let cBot = o - z * halfL
                let cTop = o + z * halfL
                let b0 = cBot + x * r1
                let b1 = cBot - x * r1
                let t0 = cTop + x * r2
                let t1 = cTop - x * r2

                let vb0 = sb.vertex(b0), vb1 = sb.vertex(b1)
                let vt0 = sb.vertex(t0), vt1 = sb.vertex(t1)

                let eB0 = sb.circleEdge(vStart: vb0, vEnd: vb1, center: cBot, zDir: z, xDir: x, radius: r1)
                let eB1 = sb.circleEdge(vStart: vb1, vEnd: vb0, center: cBot, zDir: z, xDir: -x, radius: r1)
                let eT0 = sb.circleEdge(vStart: vt0, vEnd: vt1, center: cTop, zDir: z, xDir: x, radius: r2)
                let eT1 = sb.circleEdge(vStart: vt1, vEnd: vt0, center: cTop, zDir: z, xDir: -x, radius: r2)
                let eS0 = sb.lineEdge(vStart: vb0, vEnd: vt0, pStart: b0, pEnd: t0)
                let eS1 = sb.lineEdge(vStart: vb1, vEnd: vt1, pStart: b1, pEnd: t1)

                let coneAx = sb.axis2(cBot, z, x)
                let coneSurf = sb.add("CONICAL_SURFACE('',#\(coneAx),\(STEPBuilder.fmt(r1)),\(STEPBuilder.fmt(semiAngle)))")
                let botSurf = sb.add("PLANE('',#\(sb.axis2(cBot, -z, x)))")
                let topSurf = sb.add("PLANE('',#\(sb.axis2(cTop, z, x)))")

                let fSide1 = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eB0, true), (eS1, true), (eT0, false), (eS0, false)]))),#\(coneSurf),.T.)")
                let fSide2 = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eB1, true), (eS0, true), (eT1, false), (eS1, false)]))),#\(coneSurf),.T.)")
                let fBot = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eB1, false), (eB0, false)]))),#\(botSurf),.T.)")
                let fTop = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eT0, true), (eT1, true)]))),#\(topSurf),.T.)")

                let shell = sb.add("CLOSED_SHELL('',(#\(fSide1),#\(fSide2),#\(fBot),#\(fTop)))")
                let solid = sb.add("MANIFOLD_SOLID_BREP('\(label)',#\(shell))")
                topItems.append(solid)

            case .sphere:
                let r = Double(prim.radius1) * 1000.0
                let e0 = o + x * r
                let e1 = o - x * r
                let ve0 = sb.vertex(e0)
                let ve1 = sb.vertex(e1)
                let eEq0 = sb.circleEdge(vStart: ve0, vEnd: ve1, center: o, zDir: z, xDir: x, radius: r)
                let eEq1 = sb.circleEdge(vStart: ve1, vEnd: ve0, center: o, zDir: z, xDir: -x, radius: r)
                let sphAx = sb.axis2(o, z, x)
                let sphSurf = sb.add("SPHERICAL_SURFACE('',#\(sphAx),\(STEPBuilder.fmt(r)))")

                let fTop = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eEq0, true), (eEq1, true)]))),#\(sphSurf),.T.)")
                let fBot = sb.add("ADVANCED_FACE('',(#\(sb.faceLoop([(eEq1, false), (eEq0, false)]))),#\(sphSurf),.T.)")
                let shell = sb.add("CLOSED_SHELL('',(#\(fTop),#\(fBot)))")
                let solid = sb.add("MANIFOLD_SOLID_BREP('\(label)',#\(shell))")
                topItems.append(solid)
            }
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let safeBase = ScanExportHelper.sanitizeFileName(baseName)
        let stamp = Int(Date().timeIntervalSince1970)
        let url = outDir.appendingPathComponent("\(safeBase)_CAD_\(stamp).step")
        let content = sb.buildDocument(modelName: safeBase, representationItems: topItems)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
