import Foundation
import simd

struct AutoAnchor {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
    var salience: Float
    var hits: Int
    var locked: Bool
    var rotToX: simd_float3x3
}

/// Tạo marker 3D ảo tự động (ưu tiên gờ/góc/đỉnh cong + phủ đều) và định vị lại 6-DoF
/// bất biến góc xoay bằng bỏ phiếu Hough Drost 4D PPF + kiểm chứng đồng thuận bề mặt.
final class MarkerRelocalizer {
    let maxAnchors = 220
    let alphaBins = 24
    let minPairDist: Float = 0.018   // 18 mm
    let maxPairDist: Float = 0.360   // 360 mm

    private(set) var anchors: [AutoAnchor] = []
    private(set) var lockedCount = 0

    private var anchorGrid: [SIMD3<Int32>: Int] = [:]
    private var ppfTable: [[UInt32]]
    private var relocGrid: [SIMD3<Int32>: SIMD3<Float>] = [:]
    private var votes: [UInt16]

    private let maxRelocCells = 15000
    private let maxBucketEntries = 48

    init() {
        ppfTable = [[UInt32]](repeating: [], count: 32768)
        votes = [UInt16](repeating: 0, count: 220 * 24)
        anchorGrid.reserveCapacity(512)
        relocGrid.reserveCapacity(maxRelocCells)
    }

    func reset() {
        anchors.removeAll(keepingCapacity: true)
        anchorGrid.removeAll(keepingCapacity: true)
        for i in 0..<ppfTable.count where !ppfTable[i].isEmpty {
            ppfTable[i].removeAll(keepingCapacity: true)
        }
        relocGrid.removeAll(keepingCapacity: true)
        lockedCount = 0
    }

    func lockedPositions() -> [SIMD3<Float>] {
        var pts: [SIMD3<Float>] = []
        pts.reserveCapacity(lockedCount)
        for a in anchors where a.locked {
            pts.append(a.p)
        }
        return pts
    }

    /// Ma trận xoay đưa vector pháp tuyến đơn vị `n` về trục `+X (1, 0, 0)`.
    static func rotationToX(_ n: SIMD3<Float>) -> simd_float3x3 {
        if n.x > 0.99999 {
            return matrix_identity_float3x3
        }
        if n.x < -0.99999 {
            return simd_float3x3(diagonal: SIMD3<Float>(-1, -1, 1))
        }
        let rawAxis = SIMD3<Float>(0, n.z, -n.y)
        let len = simd_length(rawAxis)
        guard len > 1e-6 else { return matrix_identity_float3x3 }
        let axis = rawAxis / len
        let angle = acos(max(Float(-1), min(Float(1), n.x)))
        return simd_float3x3(simd_quatf(angle: angle, axis: axis))
    }

    /// Ma trận xoay quanh trục `+X` một góc `angle` (radian).
    static func rotX(_ angle: Float) -> simd_float3x3 {
        let c = cos(angle)
        let s = sin(angle)
        return simd_float3x3(columns: (
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(0, c, s),
            SIMD3<Float>(0, -s, c)
        ))
    }

    @inline(__always)
    private static func quantizeAngle(_ dotVal: Float) -> (bin: Int, near: Int) {
        let clamped = max(Float(-1), min(Float(1), dotVal))
        let scaled = acos(clamped) / (Float.pi / 8.0)
        let bin = min(7, max(0, Int(scaled)))
        let frac = scaled - Float(bin)
        var near = bin
        if frac < 0.25 && bin > 0 { near = bin - 1 }
        else if frac > 0.75 && bin < 7 { near = bin + 1 }
        return (bin, near)
    }

    @inline(__always)
    private func packPPF(p1: SIMD3<Float>, n1: SIMD3<Float>,
                         p2: SIMD3<Float>, n2: SIMD3<Float>)
        -> (dBin: Int, a1: Int, a2: Int, a3: Int, a1Near: Int, a2Near: Int, a3Near: Int)? {
        let d = p2 - p1
        let len = simd_length(d)
        guard len >= minPairDist, len <= maxPairDist else { return nil }
        let u = d / len
        let dBin = min(63, max(0, Int((len / 0.006).rounded())))
        let (a1, a1Near) = Self.quantizeAngle(simd_dot(n1, u))
        let (a2, a2Near) = Self.quantizeAngle(simd_dot(n2, u))
        let (a3, a3Near) = Self.quantizeAngle(simd_dot(n1, n2))
        return (dBin, a1, a2, a3, a1Near, a2Near, a3Near)
    }

    @inline(__always)
    private static func ppfIndex(dBin: Int, a1: Int, a2: Int, a3: Int) -> Int {
        ((dBin & 63) << 9) | ((a1 & 7) << 6) | ((a2 & 7) << 3) | (a3 & 7)
    }

    @inline(__always)
    private func anchorCellKey(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        SIMD3<Int32>(Int32(floor(p.x * 83.3333)), Int32(floor(p.y * 83.3333)), Int32(floor(p.z * 83.3333)))
    }

    private func findNearestAnchor(to p: SIMD3<Float>, maxDist: Float) -> Int? {
        let base = anchorCellKey(p)
        let maxD2 = maxDist * maxDist
        var bestIdx: Int?
        var bestD2 = maxD2
        for dz: Int32 in -1...1 {
            for dy: Int32 in -1...1 {
                for dx: Int32 in -1...1 {
                    let k = SIMD3<Int32>(base.x + dx, base.y + dy, base.z + dz)
                    if let idx = anchorGrid[k] {
                        let d2 = simd_length_squared(anchors[idx].p - p)
                        if d2 < bestD2 {
                            bestD2 = d2
                            bestIdx = idx
                        }
                    }
                }
            }
        }
        return bestIdx
    }

    private func hasAnchorWithin(_ p: SIMD3<Float>, dist: Float) -> Bool {
        let base = anchorCellKey(p)
        let maxD2 = dist * dist
        for dz: Int32 in -2...2 {
            for dy: Int32 in -2...2 {
                for dx: Int32 in -2...2 {
                    let k = SIMD3<Int32>(base.x + dx, base.y + dy, base.z + dz)
                    if let idx = anchorGrid[k], simd_length_squared(anchors[idx].p - p) < maxD2 {
                        return true
                    }
                }
            }
        }
        return false
    }

    @inline(__always)
    private func alphaBinFor(rotToX: simd_float3x3, delta: SIMD3<Float>) -> Int {
        let v = rotToX * delta
        let phi = atan2(v.z, v.y)
        let wrapped = phi < 0 ? (phi + 2.0 * Float.pi) : phi
        let step = (2.0 * Float.pi) / Float(alphaBins)
        return Int((wrapped / step).rounded()) % alphaBins
    }

    private func registerLockedAnchorInPPF(_ idx: Int) {
        let m = anchors[idx]
        for i in 0..<anchors.count where i != idx && anchors[i].locked {
            let mi = anchors[i]
            if let p1 = packPPF(p1: mi.p, n1: mi.n, p2: m.p, n2: m.n) {
                let k1 = Self.ppfIndex(dBin: p1.dBin, a1: p1.a1, a2: p1.a2, a3: p1.a3)
                if ppfTable[k1].count < maxBucketEntries {
                    let aBin1 = alphaBinFor(rotToX: mi.rotToX, delta: m.p - mi.p)
                    ppfTable[k1].append(UInt32(i << 8) | UInt32(aBin1))
                }
            }
            if let p2 = packPPF(p1: m.p, n1: m.n, p2: mi.p, n2: mi.n) {
                let k2 = Self.ppfIndex(dBin: p2.dBin, a1: p2.a1, a2: p2.a2, a3: p2.a3)
                if ppfTable[k2].count < maxBucketEntries {
                    let aBin2 = alphaBinFor(rotToX: m.rotToX, delta: mi.p - m.p)
                    ppfTable[k2].append(UInt32(idx << 8) | UInt32(aBin2))
                }
            }
        }
    }

    private struct CellAccum {
        var sumP = SIMD3<Float>()
        var sumN = SIMD3<Float>()
        var count: Int = 0
    }

    private struct CompactPoint {
        var p: SIMD3<Float>
        var n: SIMD3<Float>
        var salience: Float
    }

    /// Cập nhật lưới đồng thuận bề mặt (8 mm) và các marker 3D ảo trên bề mặt đã bám chuẩn.
    func updateSurfaceAndAnchors(samples: [Sample], pose: simd_float4x4) {
        guard !samples.isEmpty else { return }

        // 1. Nạp lưới kiểm chứng bề mặt 8 mm (mỗi 4 điểm)
        for j in stride(from: 0, to: samples.count, by: 4) {
            let p4 = pose * SIMD4(samples[j].p, 1)
            let n4 = pose * SIMD4(samples[j].n, 0)
            let pw = SIMD3(p4.x, p4.y, p4.z)
            let nw = simd_normalize(SIMD3(n4.x, n4.y, n4.z))
            let rk = SIMD3<Int32>(Int32(floor(pw.x * 125)), Int32(floor(pw.y * 125)), Int32(floor(pw.z * 125)))
            if relocGrid[rk] != nil {
                relocGrid[rk] = nw
            } else if relocGrid.count < maxRelocCells {
                relocGrid[rk] = nw
            }
        }

        // 2. Gom cụm thành ô 10 mm trong không gian thế giới để tính độ nổi bật bất biến khoảng cách
        var cells: [SIMD3<Int32>: CellAccum] = [:]
        cells.reserveCapacity(samples.count / 12 + 32)
        for j in stride(from: 0, to: samples.count, by: 3) {
            let p4 = pose * SIMD4(samples[j].p, 1)
            let n4 = pose * SIMD4(samples[j].n, 0)
            let pw = SIMD3(p4.x, p4.y, p4.z)
            let nw = SIMD3(n4.x, n4.y, n4.z)
            let k = SIMD3<Int32>(Int32(floor(pw.x * 100)), Int32(floor(pw.y * 100)), Int32(floor(pw.z * 100)))
            var acc = cells[k] ?? CellAccum()
            acc.sumP += pw
            acc.sumN += nw
            acc.count += 1
            cells[k] = acc
        }

        var meanCells: [SIMD3<Int32>: (p: SIMD3<Float>, n: SIMD3<Float>)] = [:]
        meanCells.reserveCapacity(cells.count)
        for (k, acc) in cells where acc.count >= 3 {
            let lenN = simd_length(acc.sumN)
            guard lenN > 1e-4 else { continue }
            meanCells[k] = (acc.sumP / Float(acc.count), acc.sumN / lenN)
        }

        var salientPts: [CompactPoint] = []
        var fillPts: [CompactPoint] = []
        salientPts.reserveCapacity(32)
        fillPts.reserveCapacity(32)

        for (k, val) in meanCells {
            var diffSum: Float = 0
            var nbCount = 0
            for dz: Int32 in -1...1 {
                for dy: Int32 in -1...1 {
                    for dx: Int32 in -1...1 where (dx != 0 || dy != 0 || dz != 0) {
                        let nk = SIMD3<Int32>(k.x + dx, k.y + dy, k.z + dz)
                        if let nb = meanCells[nk] {
                            diffSum += max(Float(0), 1.0 - simd_dot(val.n, nb.n))
                            nbCount += 1
                        }
                    }
                }
            }
            guard nbCount >= 2 else { continue }
            let sal = diffSum / Float(nbCount)
            let cp = CompactPoint(p: val.p, n: val.n, salience: sal)
            if sal >= 0.08 {
                salientPts.append(cp)
            } else {
                fillPts.append(cp)
            }
        }

        salientPts.sort { $0.salience > $1.salience }

        // Ưu tiên nạp điểm nổi bật (cách 12 mm), sau đó phủ đều bề mặt (cách 18 mm)
        for cp in salientPts {
            integrateWorldAnchor(p: cp.p, n: cp.n, salience: cp.salience, minNewDist: 0.012)
        }
        for cp in fillPts {
            integrateWorldAnchor(p: cp.p, n: cp.n, salience: cp.salience, minNewDist: 0.018)
        }
    }

    private func integrateWorldAnchor(p: SIMD3<Float>, n: SIMD3<Float>, salience: Float, minNewDist: Float) {
        if let idx = findNearestAnchor(to: p, maxDist: 0.012) {
            var m = anchors[idx]
            if !m.locked && simd_dot(m.n, n) > 0.72 {
                let hOld = Float(m.hits)
                let hNew = hOld + 1.0
                m.p = (m.p * hOld + p) / hNew
                let nn = m.n * hOld + n
                let len = simd_length(nn)
                if len > 1e-6 { m.n = nn / len }
                m.salience = max(m.salience, salience)
                m.hits += 1
                if m.hits >= 3 {
                    m.locked = true
                    m.rotToX = Self.rotationToX(m.n)
                    lockedCount += 1
                }
                anchors[idx] = m
                if m.locked {
                    registerLockedAnchorInPPF(idx)
                }
            }
        } else if anchors.count < maxAnchors && !hasAnchorWithin(p, dist: minNewDist) {
            let newIdx = anchors.count
            let a = AutoAnchor(p: p, n: n, salience: salience, hits: 1, locked: false, rotToX: matrix_identity_float3x3)
            anchors.append(a)
            anchorGrid[anchorCellKey(p)] = newIdx
        }
    }

    /// Kiểm chứng nhanh tỷ lệ đồng thuận bề mặt của một pose ứng viên trên `relocGrid`.
    func surfaceConsensus(pose: simd_float4x4, samples: [Sample]) -> (hits: Int, total: Int, ratio: Float) {
        guard !samples.isEmpty else { return (0, 0, 0) }
        let step = max(1, samples.count / 120)
        var hits = 0
        var total = 0
        for j in stride(from: 0, to: samples.count, by: step) {
            total += 1
            let p4 = pose * SIMD4(samples[j].p, 1)
            let n4 = pose * SIMD4(samples[j].n, 0)
            let pw = SIMD3(p4.x, p4.y, p4.z)
            let nw = simd_normalize(SIMD3(n4.x, n4.y, n4.z))
            let rk = SIMD3<Int32>(Int32(floor(pw.x * 125)), Int32(floor(pw.y * 125)), Int32(floor(pw.z * 125)))
            var matched = false
            outer: for dz: Int32 in -1...1 {
                for dy: Int32 in -1...1 {
                    for dx: Int32 in -1...1 {
                        if let rn = relocGrid[SIMD3<Int32>(rk.x + dx, rk.y + dy, rk.z + dz)],
                           simd_dot(nw, rn) > 0.50 {
                            matched = true
                            break outer
                        }
                    }
                }
            }
            if matched { hits += 1 }
        }
        let ratio = total > 0 ? Float(hits) / Float(total) : 0
        return (hits, total, ratio)
    }

    /// Định vị toàn cục 6-DoF bằng Drost 4D PPF Hough Voting (bất biến góc xoay & khoảng cách).
    func estimatePoses(from samples: [Sample]) -> [simd_float4x4] {
        guard lockedCount >= 6, samples.count >= 120 else { return [] }

        // 1. Gom samples camera vào lưới 12 mm để khử nhiễu và tính độ nổi bật
        var cells: [SIMD3<Int32>: CellAccum] = [:]
        cells.reserveCapacity(samples.count / 8 + 32)
        for j in stride(from: 0, to: samples.count, by: 2) {
            let s = samples[j]
            let k = SIMD3<Int32>(Int32(floor(s.p.x * 83.3333)), Int32(floor(s.p.y * 83.3333)), Int32(floor(s.p.z * 83.3333)))
            var acc = cells[k] ?? CellAccum()
            acc.sumP += s.p
            acc.sumN += s.n
            acc.count += 1
            cells[k] = acc
        }

        var meanCells: [SIMD3<Int32>: (p: SIMD3<Float>, n: SIMD3<Float>)] = [:]
        meanCells.reserveCapacity(cells.count)
        for (k, acc) in cells where acc.count >= 3 {
            let lenN = simd_length(acc.sumN)
            guard lenN > 1e-4 else { continue }
            meanCells[k] = (acc.sumP / Float(acc.count), acc.sumN / lenN)
        }

        var allPts: [CompactPoint] = []
        allPts.reserveCapacity(meanCells.count)
        for (k, val) in meanCells {
            var diffSum: Float = 0
            var nbCount = 0
            for dz: Int32 in -1...1 {
                for dy: Int32 in -1...1 {
                    for dx: Int32 in -1...1 where (dx != 0 || dy != 0 || dz != 0) {
                        if let nb = meanCells[SIMD3<Int32>(k.x + dx, k.y + dy, k.z + dz)] {
                            diffSum += max(Float(0), 1.0 - simd_dot(val.n, nb.n))
                            nbCount += 1
                        }
                    }
                }
            }
            let sal = nbCount > 0 ? diffSum / Float(nbCount) : 0
            allPts.append(CompactPoint(p: val.p, n: val.n, salience: sal))
        }
        guard allPts.count >= 6 else { return [] }

        // 2. Chọn tối đa 36 điểm đại diện: 18 điểm nổi bật + 18 điểm trải đều (farthest point)
        allPts.sort { $0.salience > $1.salience }
        var scenePts: [CompactPoint] = []
        scenePts.reserveCapacity(36)
        for pt in allPts where scenePts.count < 18 {
            var tooClose = false
            for chosen in scenePts where simd_length_squared(chosen.p - pt.p) < 0.000144 { // 12 mm
                tooClose = true; break
            }
            if !tooClose { scenePts.append(pt) }
        }
        if scenePts.isEmpty { scenePts.append(allPts[0]) }

        var minDist2 = [Float](repeating: Float.greatestFiniteMagnitude, count: allPts.count)
        for chosen in scenePts {
            for i in 0..<allPts.count {
                let d2 = simd_length_squared(allPts[i].p - chosen.p)
                if d2 < minDist2[i] { minDist2[i] = d2 }
            }
        }
        while scenePts.count < 36 {
            var bestIdx = -1
            var bestD2: Float = 0.000196 // >= 14 mm
            for i in 0..<allPts.count where minDist2[i] > bestD2 {
                bestD2 = minDist2[i]
                bestIdx = i
            }
            guard bestIdx >= 0 else { break }
            let picked = allPts[bestIdx]
            scenePts.append(picked)
            for i in 0..<allPts.count {
                let d2 = simd_length_squared(allPts[i].p - picked.p)
                if d2 < minDist2[i] { minDist2[i] = d2 }
            }
        }
        guard scenePts.count >= 6 else { return [] }

        // 3. Chọn tối đa 12 điểm chuẩn s_r trải đều trong scenePts
        var refIndices: [Int] = [0]
        var refMinD2 = [Float](repeating: Float.greatestFiniteMagnitude, count: scenePts.count)
        for i in 0..<scenePts.count {
            refMinD2[i] = simd_length_squared(scenePts[i].p - scenePts[0].p)
        }
        let targetRefs = min(12, scenePts.count)
        while refIndices.count < targetRefs {
            var bestIdx = -1
            var bestD2: Float = 0
            for i in 0..<scenePts.count where refMinD2[i] > bestD2 {
                bestD2 = refMinD2[i]
                bestIdx = i
            }
            guard bestIdx >= 0 else { break }
            refIndices.append(bestIdx)
            for i in 0..<scenePts.count {
                let d2 = simd_length_squared(scenePts[i].p - scenePts[bestIdx].p)
                if d2 < refMinD2[i] { refMinD2[i] = d2 }
            }
        }

        // 4. Hough voting 2D (m_r, alpha) cho từng s_r
        let activeSlots = anchors.count * alphaBins
        let angleStep = (2.0 * Float.pi) / Float(alphaBins)
        var candidates: [(pose: simd_float4x4, hits: Int)] = []
        candidates.reserveCapacity(24)

        @inline(__always)
        func voteBucket(_ bucketIdx: Int, alphaSBin: Int) {
            let bucket = ppfTable[bucketIdx]
            if bucket.isEmpty { return }
            let limit = min(bucket.count, 32)
            for k in 0..<limit {
                let entry = bucket[k]
                let mIdx = Int(entry >> 8)
                let alphaMBin = Int(entry & 0xFF)
                let diff = (alphaMBin - alphaSBin + alphaBins) % alphaBins
                let base = mIdx * alphaBins
                votes[base + diff] &+= 2
                votes[base + ((diff + 1) % alphaBins)] &+= 1
                votes[base + ((diff + alphaBins - 1) % alphaBins)] &+= 1
            }
        }

        for rIdx in refIndices {
            let sr = scenePts[rIdx]
            for i in 0..<activeSlots { votes[i] = 0 }
            let rs = Self.rotationToX(sr.n)

            for jIdx in 0..<scenePts.count where jIdx != rIdx {
                let sj = scenePts[jIdx]
                guard let ppf = packPPF(p1: sr.p, n1: sr.n, p2: sj.p, n2: sj.n) else { continue }
                let aSBin = alphaBinFor(rotToX: rs, delta: sj.p - sr.p)

                for dd in -1...1 {
                    let db = ppf.dBin + dd
                    if db >= 0 && db <= 63 {
                        voteBucket(Self.ppfIndex(dBin: db, a1: ppf.a1, a2: ppf.a2, a3: ppf.a3), alphaSBin: aSBin)
                    }
                }
                if ppf.a1Near != ppf.a1 {
                    voteBucket(Self.ppfIndex(dBin: ppf.dBin, a1: ppf.a1Near, a2: ppf.a2, a3: ppf.a3), alphaSBin: aSBin)
                }
                if ppf.a2Near != ppf.a2 {
                    voteBucket(Self.ppfIndex(dBin: ppf.dBin, a1: ppf.a1, a2: ppf.a2Near, a3: ppf.a3), alphaSBin: aSBin)
                }
                if ppf.a3Near != ppf.a3 {
                    voteBucket(Self.ppfIndex(dBin: ppf.dBin, a1: ppf.a1, a2: ppf.a2, a3: ppf.a3Near), alphaSBin: aSBin)
                }
            }

            // Lấy top 2 đỉnh (m_r, alpha) cho s_r hiện tại
            var top1V: UInt16 = 5, top1M = -1, top1B = 0
            var top2V: UInt16 = 5, top2M = -1, top2B = 0

            for mIdx in 0..<anchors.count where anchors[mIdx].locked {
                let base = mIdx * alphaBins
                var bestM: UInt16 = 0
                var bestB = 0
                for b in 0..<alphaBins {
                    let v = votes[base + b]
                    if v > bestM { bestM = v; bestB = b }
                }
                if bestM > top1V {
                    top2V = top1V; top2M = top1M; top2B = top1B
                    top1V = bestM; top1M = mIdx; top1B = bestB
                } else if bestM > top2V {
                    top2V = bestM; top2M = mIdx; top2B = bestB
                }
            }

            for (mIdx, bIdx) in [(top1M, top1B), (top2M, top2B)] where mIdx >= 0 {
                let m = anchors[mIdx]
                let alpha = Float(bIdx) * angleStep
                let r = m.rotToX.transpose * Self.rotX(alpha) * rs
                let t = m.p - r * sr.p
                let mat = simd_float4x4(columns: (
                    SIMD4(r.columns.0, 0),
                    SIMD4(r.columns.1, 0),
                    SIMD4(r.columns.2, 0),
                    SIMD4(t, 1)
                ))
                let cons = surfaceConsensus(pose: mat, samples: samples)
                if cons.ratio >= 0.22 {
                    candidates.append((mat, cons.hits))
                }
            }
        }

        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.hits > $1.hits }

        var unique: [simd_float4x4] = []
        unique.reserveCapacity(3)
        for cand in candidates {
            let p = cand.pose
            var isDup = false
            for u in unique {
                let t0: Float = p.columns.0.x * u.columns.0.x + p.columns.0.y * u.columns.0.y + p.columns.0.z * u.columns.0.z
                let t1: Float = p.columns.1.x * u.columns.1.x + p.columns.1.y * u.columns.1.y + p.columns.1.z * u.columns.1.z
                let t2: Float = p.columns.2.x * u.columns.2.x + p.columns.2.y * u.columns.2.y + p.columns.2.z * u.columns.2.z
                let ang = acos(max(Float(-1), min(Float(1), ((t0 + t1 + t2) - 1.0) * 0.5)))
                let dist = simd_distance(SIMD3(p.columns.3.x, p.columns.3.y, p.columns.3.z),
                                         SIMD3(u.columns.3.x, u.columns.3.y, u.columns.3.z))
                if ang < 0.18 && dist < 0.025 {
                    isDup = true; break
                }
            }
            if !isDup {
                unique.append(p)
                if unique.count >= 3 { break }
            }
        }
        return unique
    }
}
