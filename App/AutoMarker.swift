import Foundation
import simd

struct VirtualMarker {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
    var curvMm: Float
    var spread: Float
    var score: Float
    var hits: Int
    var locked: Bool
}

// Trình tự tạo marker 3D ảo màu vàng (Point-Pair Feature 4D) giúp tự bám lại từ mọi góc xoay ngẫu nhiên
final class AutoMarkerTracker {
    let maxMarkers = 220
    let minSpacing: Float = 0.010   // tối thiểu 10 mm giữa 2 marker để rải đều khắp vật
    let minPairDist: Float = 0.018  // >= 18 mm
    let maxPairDist: Float = 0.220  // <= 220 mm

    private(set) var markers: [VirtualMarker] = []
    private var grid: [SIMD3<Int32>: Int] = [:]
    private var ppfTable: [UInt32: [(UInt16, UInt16)]] = [:]
    private(set) var lockedCount = 0

    func reset() {
        markers.removeAll(keepingCapacity: true)
        grid.removeAll(keepingCapacity: true)
        ppfTable.removeAll(keepingCapacity: true)
        lockedCount = 0
    }

    func worldPositions() -> [SIMD3<Float>] {
        var pts: [SIMD3<Float>] = []
        pts.reserveCapacity(markers.count)
        for m in markers where m.hits >= 2 {
            pts.append(m.p)
        }
        return pts
    }

    // Trích xuất đặc trưng hình học 3D (góc, gờ, đỉnh cong, hốc lõm) trên bản đồ độ sâu; tự loại bỏ mặt bàn phẳng
    static func extractLiveKeypoints(base: UnsafeMutableRawPointer, row: Int, w: Int, h: Int,
                                     fx: Float, fy: Float, cx: Float, cy: Float,
                                     lo: Float, hi: Float, xyMax: Float) -> [VirtualMarker] {
        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        @inline(__always)
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }
        @inline(__always)
        func normalAt(_ x: Int, _ y: Int, viewDir: SIMD3<Float>) -> SIMD3<Float>? {
            let l = depthAt(x - 2, y), r = depthAt(x + 2, y)
            let u = depthAt(x, y - 2), d = depthAt(x, y + 2)
            let z0 = depthAt(x, y)
            guard abs(l - z0) < 0.008, abs(r - z0) < 0.008,
                  abs(u - z0) < 0.008, abs(d - z0) < 0.008 else { return nil }
            let cross = simd_cross(point(x + 2, y, r) - point(x - 2, y, l),
                                   point(x, y + 2, d) - point(x, y - 2, u))
            let len = simd_length(cross)
            guard len > 1e-7 else { return nil }
            var n = cross / len
            if simd_dot(n, viewDir) > 0 { n = -n }
            return n
        }

        var nmsCells: [SIMD3<Int32>: VirtualMarker] = [:]
        nmsCells.reserveCapacity(64)

        for y in stride(from: 6, to: h - 6, by: 4) {
            for x in stride(from: 6, to: w - 6, by: 4) {
                let z = depthAt(x, y)
                guard z > lo, z <= hi else { continue }
                let pC = point(x, y, z)
                guard abs(pC.x) < xyMax, abs(pC.y) < xyMax else { continue }

                let zl2 = depthAt(x - 2, y), zr2 = depthAt(x + 2, y)
                let zu2 = depthAt(x, y - 2), zd2 = depthAt(x, y + 2)
                guard abs(zl2 - z) < 0.006, abs(zr2 - z) < 0.006,
                      abs(zu2 - z) < 0.006, abs(zd2 - z) < 0.006 else { continue }

                let zl4 = depthAt(x - 4, y), zr4 = depthAt(x + 4, y)
                let zu4 = depthAt(x, y - 4), zd4 = depthAt(x, y + 4)
                let zul3 = depthAt(x - 3, y - 3), zur3 = depthAt(x + 3, y - 3)
                let zdl3 = depthAt(x - 3, y + 3), zdr3 = depthAt(x + 3, y + 3)
                guard abs(zl4 - z) < 0.012, abs(zr4 - z) < 0.012,
                      abs(zu4 - z) < 0.012, abs(zd4 - z) < 0.012,
                      abs(zul3 - z) < 0.012, abs(zur3 - z) < 0.012,
                      abs(zdl3 - z) < 0.012, abs(zdr3 - z) < 0.012 else { continue }

                let crossC = simd_cross(point(x + 2, y, zr2) - point(x - 2, y, zl2),
                                        point(x, y + 2, zd2) - point(x, y - 2, zu2))
                let lenC = simd_length(crossC)
                guard lenC > 1e-7 else { continue }
                var nC = crossC / lenC
                if simd_dot(nC, pC) > 0 { nC = -nC }
                guard -simd_dot(nC, simd_normalize(pC)) > 0.38 else { continue }

                guard let nL = normalAt(x - 2, y, viewDir: pC),
                      let nR = normalAt(x + 2, y, viewDir: pC),
                      let nU = normalAt(x, y - 2, viewDir: pC),
                      let nD = normalAt(x, y + 2, viewDir: pC) else { continue }

                let ringHV: SIMD3<Float> = point(x - 4, y, zl4) + point(x + 4, y, zr4)
                                         + point(x, y - 4, zu4) + point(x, y + 4, zd4)
                let ringDiag: SIMD3<Float> = point(x - 3, y - 3, zul3) + point(x + 3, y - 3, zur3)
                                           + point(x - 3, y + 3, zdl3) + point(x + 3, y + 3, zdr3)
                let meanRing: SIMD3<Float> = (ringHV + ringDiag) * 0.125

                let curvMm = simd_dot(meanRing - pC, nC) * 1000.0
                let dotSum = simd_dot(nC, nL) + simd_dot(nC, nR) + simd_dot(nC, nU) + simd_dot(nC, nD)
                let spread = max(Float(0), 4.0 - dotSum)
                guard abs(curvMm) >= 0.30 || spread >= 0.038 else { continue }

                let score = abs(curvMm) * 1.4 + spread * 9.0
                let cell = SIMD3<Int32>(Int32(floor(pC.x * 90)), Int32(floor(pC.y * 90)), Int32(floor(pC.z * 90)))
                let cand = VirtualMarker(p: pC, n: nC, curvMm: curvMm, spread: spread, score: score, hits: 1, locked: false)
                if let prev = nmsCells[cell] {
                    if score > prev.score { nmsCells[cell] = cand }
                } else {
                    nmsCells[cell] = cand
                }
            }
        }

        var sorted = Array(nmsCells.values)
        sorted.sort { $0.score > $1.score }
        if sorted.count > 28 {
            return Array(sorted.prefix(28))
        }
        return sorted
    }

    @inline(__always)
    private func cellKey(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        SIMD3<Int32>(Int32(floor(p.x * 100.0)), Int32(floor(p.y * 100.0)), Int32(floor(p.z * 100.0)))
    }

    private func findNearestIndex(to p: SIMD3<Float>, maxDist: Float) -> Int? {
        let baseCell = cellKey(p)
        let maxDist2 = maxDist * maxDist
        var bestIdx: Int?
        var bestDist2 = maxDist2
        for dz: Int32 in -1...1 {
            for dy: Int32 in -1...1 {
                for dx: Int32 in -1...1 {
                    let k = SIMD3<Int32>(baseCell.x + dx, baseCell.y + dy, baseCell.z + dz)
                    if let idx = grid[k] {
                        let d2 = simd_length_squared(markers[idx].p - p)
                        if d2 < bestDist2 {
                            bestDist2 = d2
                            bestIdx = idx
                        }
                    }
                }
            }
        }
        return bestIdx
    }

    func integrate(live: [VirtualMarker], pose: simd_float4x4) {
        for kp in live {
            let p4 = pose * SIMD4(kp.p, 1)
            let n4 = pose * SIMD4(kp.n, 0)
            let pw = SIMD3(p4.x, p4.y, p4.z)
            let nw = simd_normalize(SIMD3(n4.x, n4.y, n4.z))

            if let idx = findNearestIndex(to: pw, maxDist: minSpacing) {
                var m = markers[idx]
                if !m.locked && simd_dot(m.n, nw) > 0.72 {
                    let hOld = Float(m.hits)
                    let hNew = hOld + 1.0
                    m.p = (m.p * hOld + pw) / hNew
                    let nn = m.n * hOld + nw
                    let nl = simd_length(nn)
                    if nl > 1e-6 { m.n = nn / nl }
                    m.curvMm = (m.curvMm * hOld + kp.curvMm) / hNew
                    m.spread = (m.spread * hOld + kp.spread) / hNew
                    m.score = (m.score * hOld + kp.score) / hNew
                    m.hits += 1
                    if m.hits >= 3 {
                        m.locked = true
                        lockedCount += 1
                    }
                    markers[idx] = m
                    if m.locked {
                        addMarkerToPPF(idx)
                    }
                }
            } else if markers.count < maxMarkers && kp.score >= 0.70 {
                let newIdx = markers.count
                let vm = VirtualMarker(p: pw, n: nw, curvMm: kp.curvMm, spread: kp.spread,
                                       score: kp.score, hits: 1, locked: false)
                markers.append(vm)
                grid[cellKey(pw)] = newIdx
            }
        }
    }

    @inline(__always)
    private func packPPF(p1: SIMD3<Float>, n1: SIMD3<Float>, p2: SIMD3<Float>, n2: SIMD3<Float>) -> (UInt32, Int)? {
        let d = p2 - p1
        let len = simd_length(d)
        guard len >= minPairDist, len <= maxPairDist else { return nil }
        let u = d / len
        let dBin = min(63, max(0, Int((len / 0.0045).rounded())))
        let a1 = min(15, max(0, Int(((simd_dot(n1, u) + 1.0) * 5.0).rounded())))
        let a2 = min(15, max(0, Int(((simd_dot(n2, u) + 1.0) * 5.0).rounded())))
        let a3 = min(15, max(0, Int(((simd_dot(n1, n2) + 1.0) * 5.0).rounded())))
        let key = UInt32((dBin << 12) | (a1 << 8) | (a2 << 4) | a3)
        return (key, dBin)
    }

    private func addMarkerToPPF(_ idx: Int) {
        let m = markers[idx]
        let idx16 = UInt16(idx)
        for i in 0..<markers.count where i != idx && markers[i].locked {
            let mi = markers[i]
            let i16 = UInt16(i)
            if let (k1, _) = packPPF(p1: mi.p, n1: mi.n, p2: m.p, n2: m.n) {
                ppfTable[k1, default: []].append((i16, idx16))
            }
            if let (k2, _) = packPPF(p1: m.p, n1: m.n, p2: mi.p, n2: mi.n) {
                ppfTable[k2, default: []].append((idx16, i16))
            }
        }
    }

    private func solvePairPose(ca: VirtualMarker, cb: VirtualMarker,
                               ma: VirtualMarker, mb: VirtualMarker) -> (simd_float3x3, SIMD3<Float>)? {
        let dc = cb.p - ca.p
        let dw = mb.p - ma.p
        let lenc = simd_length(dc)
        let lenw = simd_length(dw)
        guard lenc > minPairDist * 0.8, lenw > minPairDist * 0.8 else { return nil }
        let uc = dc / lenc
        let uw = dw / lenw

        let sumC = ca.n + cb.n
        let sumW = ma.n + mb.n
        var vcRaw = sumC - uc * simd_dot(sumC, uc)
        var vwRaw = sumW - uw * simd_dot(sumW, uw)
        if simd_length_squared(vcRaw) < 0.04 || simd_length_squared(vwRaw) < 0.04 {
            vcRaw = ca.n - uc * simd_dot(ca.n, uc)
            vwRaw = ma.n - uw * simd_dot(ma.n, uw)
        }
        guard simd_length_squared(vcRaw) >= 0.02, simd_length_squared(vwRaw) >= 0.02 else { return nil }

        let vc = simd_normalize(vcRaw)
        let vw = simd_normalize(vwRaw)
        let Fc = simd_float3x3(columns: (uc, vc, simd_cross(uc, vc)))
        let Fw = simd_float3x3(columns: (uw, vw, simd_cross(uw, vw)))
        let R = Fw * Fc.transpose

        guard simd_dot(R * ca.n, ma.n) > 0.65, simd_dot(R * cb.n, mb.n) > 0.65 else { return nil }
        let t = (ma.p + mb.p) * 0.5 - R * ((ca.p + cb.p) * 0.5)
        return (R, t)
    }

    // Định vị 6-DoF toàn cục từ cặp marker vàng (chỉ cần thấy 3-4 điểm vàng là tự khớp mọi góc xoay)
    func estimatePoses(from live: [VirtualMarker]) -> [simd_float4x4] {
        guard lockedCount >= 4, live.count >= 4 else { return [] }

        let limitA = min(live.count, 20)
        let limitB = min(live.count, 24)
        var evaluated = 0
        var matches: [(pose: simd_float4x4, score: Float)] = []
        matches.reserveCapacity(16)

        outer: for a in 0..<limitA {
            for b in (a + 1)..<limitB {
                guard let (baseKey, dBin) = packPPF(p1: live[a].p, n1: live[a].n, p2: live[b].p, n2: live[b].n) else {
                    continue
                }
                let angBits = baseKey & 0xFFF
                for dd in -1...1 {
                    let db = dBin + dd
                    guard db >= 0 && db <= 63 else { continue }
                    let qKey = UInt32(db << 12) | angBits
                    guard let bucket = ppfTable[qKey] else { continue }

                    for (i16, j16) in bucket {
                        let ma = markers[Int(i16)], mb = markers[Int(j16)]
                        guard abs(live[a].curvMm - ma.curvMm) < 1.4,
                              abs(live[b].curvMm - mb.curvMm) < 1.4 else { continue }
                        guard let (R, t) = solvePairPose(ca: live[a], cb: live[b], ma: ma, mb: mb) else { continue }

                        evaluated += 1
                        var inliers = 0
                        var scoreSum: Float = 0
                        for kp in live {
                            let pw = R * kp.p + t
                            if let mIdx = findNearestIndex(to: pw, maxDist: 0.015) {
                                let m = markers[mIdx]
                                if simd_dot(R * kp.n, m.n) > 0.65 {
                                    inliers += 1
                                    scoreSum += max(0.5, m.score)
                                }
                            }
                        }

                        if inliers >= 3 {
                            let mat = simd_float4x4(columns: (
                                SIMD4(R.columns.0, 0),
                                SIMD4(R.columns.1, 0),
                                SIMD4(R.columns.2, 0),
                                SIMD4(t, 1)
                            ))
                            matches.append((mat, Float(inliers) * 10.0 + scoreSum))
                        }

                        if evaluated >= 90 { break outer }
                    }
                }
            }
        }

        guard !matches.isEmpty else { return [] }
        matches.sort { $0.score > $1.score }

        var unique: [simd_float4x4] = []
        unique.reserveCapacity(4)
        for cand in matches {
            let p = cand.pose
            var isDup = false
            for u in unique {
                let t0: Float = p.columns.0.x * u.columns.0.x + p.columns.0.y * u.columns.0.y + p.columns.0.z * u.columns.0.z
                let t1: Float = p.columns.1.x * u.columns.1.x + p.columns.1.y * u.columns.1.y + p.columns.1.z * u.columns.1.z
                let t2: Float = p.columns.2.x * u.columns.2.x + p.columns.2.y * u.columns.2.y + p.columns.2.z * u.columns.2.z
                let ang = acos(max(Float(-1.0), min(Float(1.0), ((t0 + t1 + t2) - 1.0) * 0.5)))
                let dist = simd_distance(SIMD3(p.columns.3.x, p.columns.3.y, p.columns.3.z),
                                         SIMD3(u.columns.3.x, u.columns.3.y, u.columns.3.z))
                if ang < 0.15 && dist < 0.02 {
                    isDup = true
                    break
                }
            }
            if !isDup {
                unique.append(p)
                if unique.count >= 4 { break }
            }
        }
        return unique
    }
}
