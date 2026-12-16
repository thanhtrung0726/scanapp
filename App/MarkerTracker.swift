import Foundation
import AVFoundation
import CoreVideo
import simd

struct LensRectifier {
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let dcx: Float
    let dcy: Float
    let radiusMax: Float
    let lut: [Float]

    init(cal: AVCameraCalibrationData, width: Int, height: Int) {
        let refW = max(Float(cal.intrinsicMatrixReferenceDimensions.width), 1)
        let refH = max(Float(cal.intrinsicMatrixReferenceDimensions.height), 1)
        let sx = Float(width) / refW
        let sy = Float(height) / refH

        let k = cal.intrinsicMatrix
        fx = k[0][0] * sx
        fy = k[1][1] * sy
        cx = k[2][0] * sx
        cy = k[2][1] * sy

        dcx = Float(cal.lensDistortionCenter.x) * sx
        dcy = Float(cal.lensDistortionCenter.y) * sy

        let maxX = max(dcx, Float(width) - dcx)
        let maxY = max(dcy, Float(height) - dcy)
        radiusMax = (maxX * maxX + maxY * maxY).squareRoot()

        if let data = cal.inverseLensDistortionLookupTable, !data.isEmpty {
            let count = data.count / MemoryLayout<Float>.stride
            var table = [Float](repeating: 0, count: count)
            _ = table.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            lut = table
        } else {
            lut = []
        }
    }

    @inline(__always)
    func undistort(_ x: Float, _ y: Float) -> SIMD2<Float> {
        guard !lut.isEmpty, radiusMax > 0 else { return SIMD2(x, y) }
        let dx = x - dcx
        let dy = y - dcy
        let r = (dx * dx + dy * dy).squareRoot()
        let mag: Float
        if r < radiusMax {
            let val = r * Float(lut.count - 1) / radiusMax
            let idx = Int(val)
            let frac = val - Float(idx)
            if idx < lut.count - 1 {
                mag = (1.0 - frac) * lut[idx] + frac * lut[idx + 1]
            } else {
                mag = lut[lut.count - 1]
            }
        } else {
            mag = lut[lut.count - 1]
        }
        return SIMD2(dcx + dx * (1.0 + mag), dcy + dy * (1.0 + mag))
    }

    @inline(__always)
    func unproject(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> {
        let u = undistort(x, y)
        return SIMD3((u.x - cx) * z / fx, (u.y - cy) * z / fy, z)
    }
}

final class MarkerTracker {
    struct GlobalMarker {
        var sumP: SIMD3<Float>
        var count: Float
        var pos: SIMD3<Float> { sumP / count }
    }

    private(set) var globalMarkers: [GlobalMarker] = []
    private(set) var tableNormal: SIMD3<Float>?
    private(set) var tablePoint = SIMD3<Float>()
    private var visited: [UInt8] = []

    private static let ringDirs: [(Float, Float)] = [
        (1, 0), (-1, 0), (0, 1), (0, -1),
        (0.7071, 0.7071), (-0.7071, 0.7071), (0.7071, -0.7071), (-0.7071, -0.7071)
    ]

    func reset() {
        globalMarkers.removeAll(keepingCapacity: false)
        tableNormal = nil
        tablePoint = SIMD3<Float>()
    }

    func detectMarkers(videoBuffer: CVPixelBuffer,
                       depthBase: UnsafeMutableRawPointer,
                       dw: Int, dh: Int, dRow: Int,
                       rectifier: LensRectifier,
                       lo: Float, hi: Float) -> [SIMD3<Float>] {
        guard CVPixelBufferIsPlanar(videoBuffer) else { return [] }
        CVPixelBufferLockBaseAddress(videoBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(videoBuffer, .readOnly) }

        guard let lumaPtr = CVPixelBufferGetBaseAddressOfPlane(videoBuffer, 0) else { return [] }
        let vw = CVPixelBufferGetWidthOfPlane(videoBuffer, 0)
        let vh = CVPixelBufferGetHeightOfPlane(videoBuffer, 0)
        let vRow = CVPixelBufferGetBytesPerRowOfPlane(videoBuffer, 0)
        let luma = lumaPtr.assumingMemoryBound(to: UInt8.self)

        if visited.count != vw * vh {
            visited = [UInt8](repeating: 0, count: vw * vh)
        } else {
            for i in visited.indices { visited[i] = 0 }
        }

        @inline(__always)
        func lum(_ x: Int, _ y: Int) -> Int {
            Int(luma[y * vRow + x])
        }

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            depthBase.advanced(by: y * dRow).assumingMemoryBound(to: Float32.self)[x]
        }

        var detected: [SIMD3<Float>] = []
        var queueX = [Int](repeating: 0, count: 400)
        var queueY = [Int](repeating: 0, count: 400)
        var zNeighbors: [Float] = []
        zNeighbors.reserveCapacity(9)

        let scaleX = Float(dw) / Float(vw)
        let scaleY = Float(dh) / Float(vh)

        for y in stride(from: 16, to: vh - 16, by: 4) {
            for x in stride(from: 16, to: vw - 16, by: 4) {
                if visited[y * vw + x] != 0 { continue }
                let peak = lum(x, y)
                if peak < 130 { continue }

                // 1. 8-direction dark surround ring check (radius 5 and 9)
                var bestMeanRing = -1
                for r in [5, 9] {
                    var darkCount = 0
                    var sumRing = 0
                    var maxRing = 0
                    for (dx, dy) in Self.ringDirs {
                        let rx = x + Int(dx * Float(r))
                        let ry = y + Int(dy * Float(r))
                        if rx < 0 || rx >= vw || ry < 0 || ry >= vh {
                            darkCount = 0; break
                        }
                        let v = lum(rx, ry)
                        sumRing += v
                        if v > maxRing { maxRing = v }
                        if peak - v >= 32 { darkCount += 1 }
                    }
                    let meanRing = sumRing / 8
                    if darkCount >= 7 && (peak - meanRing) >= 42 && (peak - maxRing) >= 18 {
                        bestMeanRing = meanRing
                        break
                    }
                }
                if bestMeanRing < 0 { continue }

                // 2. Bounded BFS blob + 2nd-moment ellipse shape
                let thresh = max(bestMeanRing + (peak - bestMeanRing) * 45 / 100, 110)
                let minX = max(0, x - 16), maxX = min(vw - 1, x + 16)
                let minY = max(0, y - 16), maxY = min(vh - 1, y + 16)

                var head = 0, tail = 0
                queueX[tail] = x; queueY[tail] = y; tail += 1
                visited[y * vw + x] = 1

                var area = 0
                var hitBorder = false
                var sumW: Float = 0
                var sumX: Float = 0, sumY: Float = 0
                var sumXX: Float = 0, sumYY: Float = 0, sumXY: Float = 0

                while head < tail {
                    let px = queueX[head], py = queueY[head]
                    head += 1
                    area += 1
                    if area > 320 { break }
                    if px == minX || px == maxX || py == minY || py == maxY { hitBorder = true }

                    let w = Float(max(1, lum(px, py) - bestMeanRing))
                    let fx = Float(px), fy = Float(py)
                    sumW += w
                    sumX += w * fx; sumY += w * fy
                    sumXX += w * fx * fx; sumYY += w * fy * fy; sumXY += w * fx * fy

                    let nbs = [(px - 1, py), (px + 1, py), (px, py - 1), (px, py + 1)]
                    for (nx, ny) in nbs {
                        if nx >= minX && nx <= maxX && ny >= minY && ny <= maxY {
                            let ni = ny * vw + nx
                            if visited[ni] == 0 && lum(nx, ny) >= thresh {
                                visited[ni] = 1
                                if tail < queueX.count {
                                    queueX[tail] = nx; queueY[tail] = ny; tail += 1
                                }
                            }
                        }
                    }
                }

                if hitBorder || area < 5 || area > 320 || sumW <= 0 { continue }

                let cxPx = sumX / sumW
                let cyPx = sumY / sumW
                let mu20 = sumXX / sumW - cxPx * cxPx
                let mu02 = sumYY / sumW - cyPx * cyPx
                let mu11 = sumXY / sumW - cxPx * cyPx
                let tr = mu20 + mu02
                let det = mu20 * mu02 - mu11 * mu11
                let disc = max(Float(0), tr * tr - 4 * det).squareRoot()
                let lam1 = (tr + disc) * 0.5
                let lam2 = (tr - disc) * 0.5
                guard lam1 > 0.2, lam2 > 0.1 else { continue }

                let aspect = (lam2 / lam1).squareRoot()
                guard aspect >= 0.33 else { continue }
                let solidity = Float(area) / (4.0 * Float.pi * (lam1 * lam2).squareRoot())
                guard solidity >= 0.55 && solidity <= 1.45 else { continue }

                // 3. Local 3x3 depth consistency
                let dx = Int(round(cxPx * scaleX))
                let dy = Int(round(cyPx * scaleY))
                guard dx >= 1 && dx < dw - 1 && dy >= 1 && dy < dh - 1 else { continue }

                zNeighbors.removeAll(keepingCapacity: true)
                for oy in -1...1 {
                    for ox in -1...1 {
                        let z = depthAt(dx + ox, dy + oy)
                        if z > lo && z < hi { zNeighbors.append(z) }
                    }
                }
                guard zNeighbors.count >= 5 else { continue }
                zNeighbors.sort()
                let zMed = zNeighbors[zNeighbors.count / 2]
                let consistent = zNeighbors.filter { abs($0 - zMed) < 0.004 }.count
                guard consistent >= 5 else { continue }

                // 4. Physical 3D diameter check (2.5 mm - 15.0 mm)
                let majorPxDepth = 4.0 * lam1.squareRoot() * scaleX
                let diamMM = majorPxDepth * zMed / rectifier.fx * 1000.0
                guard diamMM >= 2.5 && diamMM <= 15.0 else { continue }

                let p3D = rectifier.unproject(cxPx * scaleX, cyPx * scaleY, zMed)
                guard abs(p3D.x) < 0.17 && abs(p3D.y) < 0.17 else { continue }

                // Deduplicate markers closer than 8 mm
                var duplicate = false
                for existing in detected {
                    if simd_distance(existing, p3D) < 0.008 {
                        duplicate = true; break
                    }
                }
                if !duplicate {
                    detected.append(p3D)
                }
            }
        }
        return detected
    }

    // Exact 3D rigid alignment via Horn's 4x4 quaternion eigensolver
    static func solveKabsch(src: [SIMD3<Float>], dst: [SIMD3<Float>]) -> simd_float4x4? {
        let count = src.count
        guard count >= 3, count == dst.count else { return nil }

        var srcMean = SIMD3<Float>(), dstMean = SIMD3<Float>()
        for i in 0..<count {
            srcMean += src[i]; dstMean += dst[i]
        }
        srcMean /= Float(count)
        dstMean /= Float(count)

        var sxx = 0.0, sxy = 0.0, sxz = 0.0
        var syx = 0.0, syy = 0.0, syz = 0.0
        var szx = 0.0, szy = 0.0, szz = 0.0

        for i in 0..<count {
            let p = src[i] - srcMean
            let q = dst[i] - dstMean
            let px = Double(p.x), py = Double(p.y), pz = Double(p.z)
            let qx = Double(q.x), qy = Double(q.y), qz = Double(q.z)
            sxx += px * qx; sxy += px * qy; sxz += px * qz
            syx += py * qx; syy += py * qy; syz += py * qz
            szx += pz * qx; szy += pz * qy; szz += pz * qz
        }

        var n = [
            [sxx + syy + szz, syz - szy,       szx - sxz,       sxy - syx],
            [syz - szy,       sxx - syy - szz, sxy + syx,       szx + sxz],
            [szx - sxz,       sxy + syx,      -sxx + syy - szz, syz + szy],
            [sxy - syx,       szx + sxz,       syz + szy,      -sxx - syy + szz]
        ]

        var v = [
            [1.0, 0.0, 0.0, 0.0],
            [0.0, 1.0, 0.0, 0.0],
            [0.0, 0.0, 1.0, 0.0],
            [0.0, 0.0, 0.0, 1.0]
        ]

        for _ in 0..<15 {
            for p in 0..<3 {
                for q in (p + 1)..<4 {
                    let apq = n[p][q]
                    if abs(apq) < 1e-12 { continue }
                    let tau = (n[q][q] - n[p][p]) / (2.0 * apq)
                    let t = tau >= 0 ? 1.0 / (tau + (1.0 + tau * tau).squareRoot())
                                     : -1.0 / (-tau + (1.0 + tau * tau).squareRoot())
                    let c = 1.0 / (1.0 + t * t).squareRoot()
                    let s = t * c

                    n[p][p] -= t * apq
                    n[q][q] += t * apq
                    n[p][q] = 0.0; n[q][p] = 0.0

                    for r in 0..<4 where r != p && r != q {
                        let nrp = n[r][p], nrq = n[r][q]
                        n[r][p] = c * nrp - s * nrq; n[p][r] = n[r][p]
                        n[r][q] = s * nrp + c * nrq; n[q][r] = n[r][q]
                    }
                    for r in 0..<4 {
                        let vrp = v[r][p], vrq = v[r][q]
                        v[r][p] = c * vrp - s * vrq
                        v[r][q] = s * vrp + c * vrq
                    }
                }
            }
        }

        var bestCol = 0
        for i in 1..<4 where n[i][i] > n[bestCol][bestCol] { bestCol = i }
        let quat = simd_normalize(simd_quatf(
            ix: Float(v[1][bestCol]),
            iy: Float(v[2][bestCol]),
            iz: Float(v[3][bestCol]),
            r: Float(v[0][bestCol])
        ))
        let rot = simd_float3x3(quat)
        let trans = dstMean - rot * srcMean
        return simd_float4x4(
            SIMD4(rot.columns.0, 0),
            SIMD4(rot.columns.1, 0),
            SIMD4(rot.columns.2, 0),
            SIMD4(trans, 1)
        )
    }

    private static func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let trace = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
                  + a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
                  + a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        let cosA = max(-1.0, min(1.0, (trace - 1.0) * 0.5))
        return acos(cosA)
    }

    func estimatePose(frameMarkers: [SIMD3<Float>],
                      prevPose: simd_float4x4) -> (pose: simd_float4x4, pairs: [(SIMD3<Float>, SIMD3<Float>)])? {
        guard frameMarkers.count >= 3, globalMarkers.count >= 3 else { return nil }
        let gPos = globalMarkers.map { $0.pos }

        func collectInliers(_ t: simd_float4x4, maxDist: Float) -> (src: [SIMD3<Float>], dst: [SIMD3<Float>], rms: Float) {
            var src: [SIMD3<Float>] = []
            var dst: [SIMD3<Float>] = []
            var usedGlobal = Set<Int>()
            var errSum: Float = 0

            for fm in frameMarkers {
                let p4 = t * SIMD4(fm, 1)
                let pw = SIMD3(p4.x, p4.y, p4.z)
                var bestIdx = -1
                var bestD = maxDist
                for (gi, gp) in gPos.enumerated() where !usedGlobal.contains(gi) {
                    let d = simd_distance(pw, gp)
                    if d < bestD { bestD = d; bestIdx = gi }
                }
                if bestIdx >= 0 {
                    usedGlobal.insert(bestIdx)
                    src.append(fm)
                    dst.append(gPos[bestIdx])
                    errSum += bestD * bestD
                }
            }
            let rms = src.isEmpty ? Float.greatestFiniteMagnitude : (errSum / Float(src.count)).squareRoot()
            return (src, dst, rms)
        }

        // Stage 1: Fast nearest-neighbor match from prevPose
        let stage1 = collectInliers(prevPose, maxDist: 0.018)
        if stage1.src.count >= 3, let t1 = Self.solveKabsch(src: stage1.src, dst: stage1.dst) {
            let ref1 = collectInliers(t1, maxDist: 0.005)
            if ref1.src.count >= 3, ref1.rms < 0.0035,
               let tFinal = Self.solveKabsch(src: ref1.src, dst: ref1.dst) {
                let pairs = zip(ref1.src, ref1.dst).map { ($0, $1) }
                return (tFinal, pairs)
            }
        }

        // Stage 2: Full 3D triangle constellation matching (handles fast turns & loop closure)
        let fCount = min(frameMarkers.count, 14)
        let gCount = gPos.count

        var fDist = [[Float]](repeating: [Float](repeating: 0, count: fCount), count: fCount)
        for i in 0..<fCount {
            for j in (i + 1)..<fCount {
                let d = simd_distance(frameMarkers[i], frameMarkers[j])
                fDist[i][j] = d; fDist[j][i] = d
            }
        }

        var gDist = [[Float]](repeating: [Float](repeating: 0, count: gCount), count: gCount)
        for i in 0..<gCount {
            for j in (i + 1)..<gCount {
                let d = simd_distance(gPos[i], gPos[j])
                gDist[i][j] = d; gDist[j][i] = d
            }
        }

        var bestHypothesis: simd_float4x4?
        var bestScore = -1
        var bestRms = Float.greatestFiniteMagnitude
        let edgeTol: Float = 0.004

        outer: for fa in 0..<(fCount - 2) {
            for fb in (fa + 1)..<(fCount - 1) {
                let dab = fDist[fa][fb]
                guard dab > 0.015 else { continue }
                for fc in (fb + 1)..<fCount {
                    let dac = fDist[fa][fc], dbc = fDist[fb][fc]
                    guard dac > 0.015, dbc > 0.015 else { continue }

                    for gi in 0..<gCount {
                        for gj in 0..<gCount where gj != gi && abs(gDist[gi][gj] - dab) < edgeTol {
                            for gk in 0..<gCount where gk != gi && gk != gj {
                                guard abs(gDist[gi][gk] - dac) < edgeTol &&
                                      abs(gDist[gj][gk] - dbc) < edgeTol else { continue }

                                guard let cand = Self.solveKabsch(
                                    src: [frameMarkers[fa], frameMarkers[fb], frameMarkers[fc]],
                                    dst: [gPos[gi], gPos[gj], gPos[gk]]
                                ) else { continue }

                                if Self.rotationAngle(prevPose, cand) > 0.70 { continue }

                                let check = collectInliers(cand, maxDist: 0.006)
                                if check.src.count > bestScore || (check.src.count == bestScore && check.rms < bestRms) {
                                    bestScore = check.src.count
                                    bestRms = check.rms
                                    bestHypothesis = cand
                                    if bestScore >= min(fCount, 7) && bestRms < 0.002 {
                                        break outer
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard let hyp = bestHypothesis, bestScore >= 3 else { return nil }
        let refined = collectInliers(hyp, maxDist: 0.005)
        guard refined.src.count >= 3, refined.rms < 0.0035,
              let finalPose = Self.solveKabsch(src: refined.src, dst: refined.dst) else { return nil }

        let finalCheck = collectInliers(finalPose, maxDist: 0.005)
        guard finalCheck.src.count >= 3, finalCheck.rms < 0.0035 else { return nil }
        return (finalPose, zip(finalCheck.src, finalCheck.dst).map { ($0, $1) })
    }

    func integrateMarkers(frameMarkers: [SIMD3<Float>], pose: simd_float4x4, samples: [Sample]) {
        for fm in frameMarkers {
            let p4 = pose * SIMD4(fm, 1)
            let pw = SIMD3(p4.x, p4.y, p4.z)

            var bestIdx = -1
            var bestD: Float = 0.007
            for i in 0..<globalMarkers.count {
                let d = simd_distance(pw, globalMarkers[i].pos)
                if d < bestD { bestD = d; bestIdx = i }
            }

            if bestIdx >= 0 {
                if globalMarkers[bestIdx].count < 30 {
                    globalMarkers[bestIdx].sumP += pw
                    globalMarkers[bestIdx].count += 1
                }
            } else if globalMarkers.count < 120 {
                var tooClose = false
                for gm in globalMarkers {
                    if simd_distance(pw, gm.pos) < 0.014 { tooClose = true; break }
                }
                if !tooClose {
                    globalMarkers.append(GlobalMarker(sumP: pw, count: 1))
                }
            }
        }

        if globalMarkers.count >= 4 {
            fitTurntablePlane(pose: pose, samples: samples)
        }
    }

    private func fitTurntablePlane(pose: simd_float4x4, samples: [Sample]) {
        let mCount = min(globalMarkers.count, 28)
        guard mCount >= 4, !samples.isEmpty else { return }
        let pts = (0..<mCount).map { globalMarkers[$0].pos }

        var bestInliers: [SIMD3<Float>] = []
        for i in 0..<(mCount - 2) {
            for j in (i + 1)..<(mCount - 1) {
                for k in (j + 1)..<mCount {
                    let e1 = pts[j] - pts[i], e2 = pts[k] - pts[i]
                    let c = simd_cross(e1, e2)
                    let len = simd_length(c)
                    guard len > 0.0005 else { continue }
                    let n = c / len
                    var inliers: [SIMD3<Float>] = []
                    for p in pts {
                        if abs(simd_dot(n, p - pts[i])) < 0.003 {
                            inliers.append(p)
                        }
                    }
                    if inliers.count > bestInliers.count {
                        bestInliers = inliers
                    }
                }
            }
        }

        guard bestInliers.count >= 4 else { return }

        // Refine plane normal using centroid + Jacobi 3x3 smallest eigenvector
        var mean = SIMD3<Float>()
        for p in bestInliers { mean += p }
        mean /= Float(bestInliers.count)

        var cov = [[Double]](repeating: [Double](repeating: 0, count: 3), count: 3)
        for p in bestInliers {
            let d = p - mean
            let dx = Double(d.x), dy = Double(d.y), dz = Double(d.z)
            cov[0][0] += dx * dx; cov[0][1] += dx * dy; cov[0][2] += dx * dz
            cov[1][0] += dy * dx; cov[1][1] += dy * dy; cov[1][2] += dy * dz
            cov[2][0] += dz * dx; cov[2][1] += dz * dy; cov[2][2] += dz * dz
        }

        var v = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
        for _ in 0..<10 {
            for p in 0..<2 {
                for q in (p + 1)..<3 {
                    let apq = cov[p][q]
                    if abs(apq) < 1e-12 { continue }
                    let tau = (cov[q][q] - cov[p][p]) / (2.0 * apq)
                    let t = tau >= 0 ? 1.0 / (tau + (1.0 + tau * tau).squareRoot())
                                     : -1.0 / (-tau + (1.0 + tau * tau).squareRoot())
                    let c = 1.0 / (1.0 + t * t).squareRoot()
                    let s = t * c
                    cov[p][p] -= t * apq; cov[q][q] += t * apq
                    cov[p][q] = 0; cov[q][p] = 0
                    for r in 0..<3 where r != p && r != q {
                        let crp = cov[r][p], crq = cov[r][q]
                        cov[r][p] = c * crp - s * crq; cov[p][r] = cov[r][p]
                        cov[r][q] = s * crp + c * crq; cov[q][r] = cov[r][q]
                    }
                    for r in 0..<3 {
                        let vrp = v[r][p], vrq = v[r][q]
                        v[r][p] = c * vrp - s * vrq
                        v[r][q] = s * vrp + c * vrq
                    }
                }
            }
        }

        var minCol = 0
        for i in 1..<3 where cov[i][i] < cov[minCol][minCol] { minCol = i }
        var n = simd_normalize(SIMD3<Float>(Float(v[0][minCol]), Float(v[1][minCol]), Float(v[2][minCol])))
        // Orient normal toward camera origin (0,0,0) in world space
        if simd_dot(n, -mean) < 0 { n = -n }

        // Verify this is the base turntable platter (almost nothing below, object sits above)
        var below = 0, above = 0, checked = 0
        for idx in stride(from: 0, to: samples.count, by: 3) {
            let p4 = pose * SIMD4(samples[idx].p, 1)
            let h = simd_dot(n, SIMD3(p4.x, p4.y, p4.z) - mean)
            checked += 1
            if h < -0.008 { below += 1 }
            else if h > 0.005 { above += 1 }
        }
        guard checked > 0, Float(below) / Float(checked) < 0.10, Float(above) / Float(checked) >= 0.20 else {
            return
        }

        tableNormal = n
        tablePoint = mean
    }

    func filterTurntableSamples(_ samples: [Sample], pose: simd_float4x4) -> [Sample] {
        guard let n = tableNormal else { return samples }
        var out: [Sample] = []
        out.reserveCapacity(samples.count)
        for s in samples {
            let p4 = pose * SIMD4(s.p, 1)
            let pw = SIMD3(p4.x, p4.y, p4.z)
            if simd_dot(n, pw - tablePoint) > 0.0025 {
                out.append(s)
            }
        }
        return out
    }
}
