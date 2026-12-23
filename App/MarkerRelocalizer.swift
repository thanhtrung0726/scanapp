import Foundation
import simd

struct VisualDepthFrame {
    let width: Int
    let height: Int
    let gray: [UInt8]
    let pts3D: [SIMD3<Float>] // z == 0 khi không hợp lệ hoặc ngoài vùng Crop
}

struct VisualFeature {
    var p: SIMD3<Float>       // Tọa độ thế giới (keyframe) hoặc tọa độ camera (live frame)
    var d0: UInt64
    var d1: UInt64
    var d2: UInt64
    var d3: UInt64
}

struct VisualKeyframe {
    let pose: simd_float4x4
    let attitude: simd_quatf?
    let features: [VisualFeature]
}

/// Tạo Visual-3D Marker từ ảnh xám thực tế (FAST-9 + Harris + rBRIEF xoay bất biến) và định vị lại 6-DoF
/// bằng 3-Point Rigid-Triangle Kabsch RANSAC + tinh chỉnh SE(3) có lọc ưu tiên theo Gyro khi mất bám.
final class MarkerRelocalizer {
    let maxKeyframes = 350
    let maxFeaturesPerFrame = 120
    let maxDisplayedMarkers = 300

    private(set) var lockedCount = 0
    private(set) var keyframeCount = 0

    private var keyframes: [VisualKeyframe] = []
    private var displayedMarkers: [SIMD3<Float>] = []
    private var markerGrid = Set<SIMD3<Int32>>()
    private var lastEmittedCount = 0

    private let pattern: [(x1: Float, y1: Float, x2: Float, y2: Float)]

    // 16 điểm vòng tròn bán kính 3 cho thuật toán FAST-9
    private static let fastCircle: [(Int, Int)] = [
        (0, -3), (1, -3), (2, -2), (3, -1),
        (3, 0),  (3, 1),  (2, 2),  (1, 3),
        (0, 3),  (-1, 3), (-2, 2), (-3, 1),
        (-3, 0), (-3, -1), (-2, -2), (-1, -3)
    ]

    init() {
        var state: UInt64 = 0x5EED_CAFE_BABE_1234
        @inline(__always)
        func nextCoord() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float((state >> 33) & 0xFFFF) / 65535.0
            return (u * 2.0 - 1.0) * 8.5
        }
        var pat: [(Float, Float, Float, Float)] = []
        pat.reserveCapacity(256)
        for _ in 0..<256 {
            let x1 = nextCoord(), y1 = nextCoord()
            var x2 = nextCoord(), y2 = nextCoord()
            if abs(x1 - x2) + abs(y1 - y2) < 1.5 {
                x2 = -x1
                y2 = -y1
            }
            pat.append((x1, y1, x2, y2))
        }
        pattern = pat
        keyframes.reserveCapacity(maxKeyframes)
        displayedMarkers.reserveCapacity(maxDisplayedMarkers)
        markerGrid.reserveCapacity(maxDisplayedMarkers * 2)
    }

    func reset() {
        keyframes.removeAll(keepingCapacity: true)
        displayedMarkers.removeAll(keepingCapacity: true)
        markerGrid.removeAll(keepingCapacity: true)
        lockedCount = 0
        keyframeCount = 0
        lastEmittedCount = 0
    }

    func consumeMarkerPositionsIfChanged() -> [SIMD3<Float>]? {
        guard lockedCount != lastEmittedCount else { return nil }
        lastEmittedCount = lockedCount
        return displayedMarkers
    }

    func updateKeyframe(frame: VisualDepthFrame, pose: simd_float4x4, attitude: simd_quatf? = nil) {
        if !keyframes.isEmpty {
            if keyframes.count >= maxKeyframes { return }
            let tNow = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
            for kf in keyframes {
                let ang = Self.rotationAngle(kf.pose, pose)
                let dist = simd_distance(
                    SIMD3<Float>(kf.pose.columns.3.x, kf.pose.columns.3.y, kf.pose.columns.3.z),
                    tNow
                )
                if ang < 0.22 && dist < 0.055 {
                    return
                }
            }
        }

        let camFeats = extractFeatures(from: frame)
        guard camFeats.count >= 12 else { return }

        var worldFeats: [VisualFeature] = []
        worldFeats.reserveCapacity(camFeats.count)
        var addedThisKF = 0
        for f in camFeats {
            let pw4 = pose * SIMD4<Float>(f.p, 1.0)
            let pw = SIMD3<Float>(pw4.x, pw4.y, pw4.z)
            worldFeats.append(VisualFeature(p: pw, d0: f.d0, d1: f.d1, d2: f.d2, d3: f.d3))

            if addedThisKF < 8 && displayedMarkers.count < maxDisplayedMarkers {
                let gk = SIMD3<Int32>(Int32(floor(pw.x * 33.3)), Int32(floor(pw.y * 33.3)), Int32(floor(pw.z * 33.3)))
                if markerGrid.insert(gk).inserted {
                    displayedMarkers.append(pw)
                    addedThisKF += 1
                }
            }
        }

        keyframes.append(VisualKeyframe(pose: pose, attitude: attitude, features: worldFeats))
        keyframeCount = keyframes.count
        lockedCount = displayedMarkers.count
    }

    func estimatePoses(from frame: VisualDepthFrame, currentAttitude: simd_quatf? = nil) -> [simd_float4x4] {
        guard !keyframes.isEmpty else { return [] }
        let liveFeats = extractFeatures(from: frame)
        guard liveFeats.count >= 8 else { return [] }

        struct Match {
            var cam: SIMD3<Float>
            var world: SIMD3<Float>
            var dist: Int
        }

        var orderedIndices = Array(0..<keyframes.count)
        if let curAtt = currentAttitude, orderedIndices.count > 1 {
            orderedIndices.sort {
                Self.gyroAngle(keyframes[$0].attitude, curAtt) < Self.gyroAngle(keyframes[$1].attitude, curAtt)
            }
        }

        func matchSubset(_ subset: [Int]) -> [(idx: Int, matches: [Match])] {
            var perKF: [(idx: Int, matches: [Match])] = []
            perKF.reserveCapacity(subset.count)
            for kIdx in subset {
                let wFeats = keyframes[kIdx].features
                guard wFeats.count >= 4 else { continue }
                var matches: [Match] = []
                matches.reserveCapacity(min(liveFeats.count, wFeats.count))

                for lf in liveFeats {
                    var best1 = Int.max
                    var best2 = Int.max
                    var bestWIdx = -1
                    for (wi, wf) in wFeats.enumerated() {
                        let hd = (lf.d0 ^ wf.d0).nonzeroBitCount
                            + (lf.d1 ^ wf.d1).nonzeroBitCount
                            + (lf.d2 ^ wf.d2).nonzeroBitCount
                            + (lf.d3 ^ wf.d3).nonzeroBitCount
                        if hd < best1 {
                            best2 = best1
                            best1 = hd
                            bestWIdx = wi
                        } else if hd < best2 {
                            best2 = hd
                        }
                    }
                    if bestWIdx >= 0 && best1 <= 58 && (best1 * 100 < best2 * 84) {
                        matches.append(Match(cam: lf.p, world: wFeats[bestWIdx].p, dist: best1))
                    }
                }
                if matches.count >= 6 {
                    matches.sort { $0.dist < $1.dist }
                    perKF.append((kIdx, matches))
                }
            }
            perKF.sort { $0.matches.count > $1.matches.count }
            return perKF
        }

        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        @inline(__always)
        func nextIndex(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1
            return Int((rng >> 33) % UInt64(bound))
        }

        func solveRigidTriplet(c0: SIMD3<Float>, c1: SIMD3<Float>, c2: SIMD3<Float>,
                               w0: SIMD3<Float>, w1: SIMD3<Float>, w2: SIMD3<Float>) -> simd_float4x4? {
            let dc01 = simd_distance(c0, c1)
            let dc12 = simd_distance(c1, c2)
            let dc02 = simd_distance(c0, c2)
            if dc01 < 0.015 || dc12 < 0.015 || dc02 < 0.015 { return nil }

            let dw01 = simd_distance(w0, w1)
            let dw12 = simd_distance(w1, w2)
            let dw02 = simd_distance(w0, w2)
            if abs(dc01 - dw01) > 0.008 || abs(dc12 - dw12) > 0.008 || abs(dc02 - dw02) > 0.008 {
                return nil
            }

            let cvx = (c1 - c0) / dc01
            let cvzRaw = simd_cross(cvx, c2 - c0)
            let cvzLen = simd_length(cvzRaw)
            guard cvzLen > 1e-4 else { return nil }
            let cvz = cvzRaw / cvzLen
            let cvy = simd_cross(cvz, cvx)

            let wvx = (w1 - w0) / dw01
            let wvzRaw = simd_cross(wvx, w2 - w0)
            let wvzLen = simd_length(wvzRaw)
            guard wvzLen > 1e-4 else { return nil }
            let wvz = wvzRaw / wvzLen
            let wvy = simd_cross(wvz, wvx)

            let rc = simd_float3x3(columns: (cvx, cvy, cvz))
            let rw = simd_float3x3(columns: (wvx, wvy, wvz))
            let r = rw * rc.transpose
            let cMean = (c0 + c1 + c2) / 3.0
            let wMean = (w0 + w1 + w2) / 3.0
            let t = wMean - r * cMean
            return simd_float4x4(columns: (
                SIMD4<Float>(r.columns.0, 0),
                SIMD4<Float>(r.columns.1, 0),
                SIMD4<Float>(r.columns.2, 0),
                SIMD4<Float>(t, 1)
            ))
        }

        func refineSE3(initPose: simd_float4x4, inliers: [Match]) -> (pose: simd_float4x4, inliers: Int, meanErr: Float)? {
            var t = initPose
            var A = [Double](repeating: 0, count: 42)
            for _ in 0..<4 {
                for i in 0..<42 { A[i] = 0 }
                for m in inliers {
                    let q4 = t * SIMD4<Float>(m.cam, 1.0)
                    let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                    let err = q - m.world

                    // 3 phương trình (x, y, z): q + dRot x q + dTrans = m.world
                    let rows: [(SIMD3<Double>, SIMD3<Double>, Double)] = [
                        (SIMD3(0.0, Double(q.z), Double(-q.y)), SIMD3(1.0, 0.0, 0.0), Double(err.x)),
                        (SIMD3(Double(-q.z), 0.0, Double(q.x)), SIMD3(0.0, 1.0, 0.0), Double(err.y)),
                        (SIMD3(Double(q.y), Double(-q.x), 0.0), SIMD3(0.0, 0.0, 1.0), Double(err.z))
                    ]
                    for (jRot, jTr, r) in rows {
                        let J = [jRot.x, jRot.y, jRot.z, jTr.x, jTr.y, jTr.z]
                        for a in 0..<6 {
                            let Ja = J[a]
                            let rowA = a * 7
                            for b in a..<6 { A[rowA + b] += Ja * J[b] }
                            A[rowA + 6] -= Ja * r
                        }
                    }
                }
                for a in 0..<6 {
                    for b in 0..<a { A[a * 7 + b] = A[b * 7 + a] }
                }
                for i in 0..<6 {
                    A[i * 7 + i] += 1e-6
                    let pivot = A[i * 7 + i]
                    for r in 0..<6 where r != i {
                        let f = A[r * 7 + i] / pivot
                        for c in i..<7 { A[r * 7 + c] -= f * A[i * 7 + c] }
                    }
                }
                let rx = Float(A[6] / A[0]), ry = Float(A[13] / A[8]), rz = Float(A[20] / A[16])
                let tx = Float(A[27] / A[24]), ty = Float(A[34] / A[32]), tz = Float(A[41] / A[40])
                let rot = SIMD3<Float>(rx, ry, rz)
                let ang = simd_length(rot)
                if ang > 0.6 || simd_length(SIMD3(tx, ty, tz)) > 0.25 { break }
                let dq = ang > 1e-7 ? simd_quatf(angle: ang, axis: rot / ang) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
                var dMat = simd_float4x4(dq)
                dMat.columns.3 = SIMD4<Float>(tx, ty, tz, 1)
                t = dMat * t
            }

            var errSum: Float = 0
            var finalHits = 0
            for m in inliers {
                let q4 = t * SIMD4<Float>(m.cam, 1.0)
                let dist = simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), m.world)
                if dist < 0.008 {
                    finalHits += 1
                    errSum += dist
                }
            }
            guard finalHits >= 5 else { return nil }
            return (t, finalHits, errSum / Float(finalHits))
        }

        func runRansac(on matches: [Match]) -> (pose: simd_float4x4, inliers: Int, meanErr: Float)? {
            let n = matches.count
            guard n >= 6 else { return nil }

            var bestCount = 0
            var bestPose: simd_float4x4?
            let thresh: Float = 0.010 // 10 mm

            for _ in 0..<220 {
                let i0 = nextIndex(n)
                var i1 = nextIndex(n)
                var i2 = nextIndex(n)
                if i1 == i0 { i1 = (i0 + 1) % n }
                if i2 == i0 || i2 == i1 { i2 = (i1 + 1) % n }
                if i0 == i2 { continue }

                let m0 = matches[i0], m1 = matches[i1], m2 = matches[i2]
                guard let hyp = solveRigidTriplet(c0: m0.cam, c1: m1.cam, c2: m2.cam,
                                                  w0: m0.world, w1: m1.world, w2: m2.world) else { continue }

                var hits = 0
                for m in matches {
                    let q4 = hyp * SIMD4<Float>(m.cam, 1.0)
                    if simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), m.world) < thresh {
                        hits += 1
                    }
                }
                if hits > bestCount {
                    bestCount = hits
                    bestPose = hyp
                }
            }

            guard bestCount >= 6, let winPose = bestPose else { return nil }
            var inliers: [Match] = []
            inliers.reserveCapacity(bestCount)
            for m in matches {
                let q4 = winPose * SIMD4<Float>(m.cam, 1.0)
                if simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), m.world) < thresh {
                    inliers.append(m)
                }
            }
            guard inliers.count >= 6 else { return nil }
            return refineSE3(initPose: winPose, inliers: inliers)
        }

        func solveFromPerKF(_ perKF: [(idx: Int, matches: [Match])]) -> [simd_float4x4] {
            guard !perKF.isEmpty else { return [] }
            var results: [(pose: simd_float4x4, inliers: Int, meanErr: Float)] = []
            let topLimit = min(4, perKF.count)
            for idx in 0..<topLimit {
                if let r = runRansac(on: perKF[idx].matches) {
                    results.append(r)
                }
            }

            if perKF.count >= 2 {
                var pooled: [Match] = []
                for idx in 0..<min(3, perKF.count) {
                    pooled.append(contentsOf: perKF[idx].matches.prefix(40))
                }
                if pooled.count >= 8, let r = runRansac(on: pooled) {
                    results.append(r)
                }
            }

            guard !results.isEmpty else { return [] }
            results.sort {
                if $0.inliers != $1.inliers { return $0.inliers > $1.inliers }
                return $0.meanErr < $1.meanErr
            }

            var unique: [simd_float4x4] = []
            unique.reserveCapacity(3)
            for cand in results {
                let p = cand.pose
                var isDup = false
                for u in unique {
                    let ang = Self.rotationAngle(p, u)
                    let dist = simd_distance(
                        SIMD3<Float>(p.columns.3.x, p.columns.3.y, p.columns.3.z),
                        SIMD3<Float>(u.columns.3.x, u.columns.3.y, u.columns.3.z)
                    )
                    if ang < 0.15 && dist < 0.02 {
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

        // Pass 1: Ưu tiên 24 keyframe có góc Gyro gần nhất (cực nhanh)
        let firstBatch = Array(orderedIndices.prefix(24))
        let fastCands = solveFromPerKF(matchSubset(firstBatch))
        if !fastCands.isEmpty { return fastCands }

        // Pass 2: Fallback mở rộng tối đa 48 keyframe còn lại (giãn đều)
        if orderedIndices.count > 24 {
            let remCount = orderedIndices.count - 24
            let step = max(1, (remCount + 47) / 48)
            var fallbackBatch: [Int] = []
            fallbackBatch.reserveCapacity(min(48, remCount))
            for i in stride(from: 24, to: orderedIndices.count, by: step) {
                fallbackBatch.append(orderedIndices[i])
                if fallbackBatch.count >= 48 { break }
            }
            return solveFromPerKF(matchSubset(fallbackBatch))
        }
        return []
    }

    private func extractFeatures(from frame: VisualDepthFrame) -> [VisualFeature] {
        let w = frame.width, h = frame.height
        guard w >= 32, h >= 32, frame.gray.count == w * h, frame.pts3D.count == w * h else { return [] }

        // Làm mượt nhẹ 3×3 trước khi trích rBRIEF để ổn định với nhiễu cảm biến
        var smooth = [UInt8](repeating: 0, count: w * h)
        for y in 1..<(h - 1) {
            let rPrev = (y - 1) * w, rCur = y * w, rNext = (y + 1) * w
            for x in 1..<(w - 1) {
                let s = Int(frame.gray[rPrev + x - 1]) + Int(frame.gray[rPrev + x]) + Int(frame.gray[rPrev + x + 1])
                    + Int(frame.gray[rCur + x - 1]) + Int(frame.gray[rCur + x]) + Int(frame.gray[rCur + x + 1])
                    + Int(frame.gray[rNext + x - 1]) + Int(frame.gray[rNext + x]) + Int(frame.gray[rNext + x + 1])
                smooth[rCur + x] = UInt8(s / 9)
            }
        }

        struct Candidate {
            var x: Int
            var y: Int
            var p: SIMD3<Float>
            var score: Float
        }

        var cands: [Candidate] = []
        cands.reserveCapacity(512)
        let fastThresh = 14

        for y in 12..<(h - 12) {
            let r = y * w
            for x in 12..<(w - 12) {
                let idx = r + x
                let pt = frame.pts3D[idx]
                let z = pt.z
                guard z > 0.14 else { continue }

                // Đảm bảo nằm hẳn trên bề mặt vật thể, không dính biên nền
                let za = frame.pts3D[idx - 2].z
                let zb = frame.pts3D[idx + 2].z
                let zc = frame.pts3D[(y - 2) * w + x].z
                let zd = frame.pts3D[(y + 2) * w + x].z
                guard za > 0.14, zb > 0.14, zc > 0.14, zd > 0.14,
                      abs(za - z) < 0.006, abs(zb - z) < 0.006,
                      abs(zc - z) < 0.006, abs(zd - z) < 0.006 else { continue }

                let center = Int(frame.gray[idx])
                let hi = center + fastThresh
                let lo = center - fastThresh

                // Kiểm nhanh 4 hướng chính
                let t = Int(frame.gray[(y - 3) * w + x])
                let b = Int(frame.gray[(y + 3) * w + x])
                let l = Int(frame.gray[r + x - 3])
                let rt = Int(frame.gray[r + x + 3])

                var brightCompass = 0
                if t > hi { brightCompass += 1 }
                if b > hi { brightCompass += 1 }
                if l > hi { brightCompass += 1 }
                if rt > hi { brightCompass += 1 }

                var darkCompass = 0
                if t < lo { darkCompass += 1 }
                if b < lo { darkCompass += 1 }
                if l < lo { darkCompass += 1 }
                if rt < lo { darkCompass += 1 }

                guard brightCompass >= 3 || darkCompass >= 3 else { continue }

                // Kiểm vòng tròn FAST-9 (16 điểm, cần >= 9 điểm liên tiếp)
                var maxBrightRun = 0, curBright = 0
                var maxDarkRun = 0, curDark = 0
                for step in 0..<24 {
                    let off = Self.fastCircle[step & 15]
                    let v = Int(frame.gray[(y + off.1) * w + (x + off.0)])
                    if v > hi {
                        curBright += 1
                        if curBright > maxBrightRun { maxBrightRun = curBright }
                    } else {
                        curBright = 0
                    }
                    if v < lo {
                        curDark += 1
                        if curDark > maxDarkRun { maxDarkRun = curDark }
                    } else {
                        curDark = 0
                    }
                    if maxBrightRun >= 9 || maxDarkRun >= 9 { break }
                }
                guard maxBrightRun >= 9 || maxDarkRun >= 9 else { continue }

                // Điểm góc Harris 3×3
                var sxx: Float = 0, syy: Float = 0, sxy: Float = 0
                for dy in -1...1 {
                    let rr = (y + dy) * w
                    for dx in -1...1 {
                        let gx = Float(Int(smooth[rr + x + dx + 1]) - Int(smooth[rr + x + dx - 1]))
                        let gy = Float(Int(smooth[(y + dy + 1) * w + x + dx]) - Int(smooth[(y + dy - 1) * w + x + dx]))
                        sxx += gx * gx
                        syy += gy * gy
                        sxy += gx * gy
                    }
                }
                let det = sxx * syy - sxy * sxy
                let trace = sxx + syy
                let response = det / (trace + 1.0)
                if response > 80.0 {
                    cands.append(Candidate(x: x, y: y, p: pt, score: response))
                }
            }
        }

        guard !cands.isEmpty else { return [] }
        cands.sort { $0.score > $1.score }

        var selected: [Candidate] = []
        selected.reserveCapacity(maxFeaturesPerFrame)
        for c in cands {
            var tooClose = false
            for s in selected {
                let dx = c.x - s.x
                let dy = c.y - s.y
                if dx * dx + dy * dy < 49 { // >= 7 px
                    tooClose = true; break
                }
            }
            if !tooClose {
                selected.append(c)
                if selected.count >= maxFeaturesPerFrame { break }
            }
        }

        var features: [VisualFeature] = []
        features.reserveCapacity(selected.count)
        for s in selected {
            var m10: Float = 0
            var m01: Float = 0
            for dy in -6...6 {
                let row = (s.y + dy) * w
                let fy = Float(dy)
                for dx in -6...6 where dx * dx + dy * dy <= 36 {
                    let val = Float(smooth[row + s.x + dx])
                    m10 += Float(dx) * val
                    m01 += fy * val
                }
            }
            let theta = atan2(m01, m10)
            let cosT = cos(theta)
            let sinT = sin(theta)

            var d0: UInt64 = 0, d1: UInt64 = 0, d2: UInt64 = 0, d3: UInt64 = 0
            for k in 0..<256 {
                let pat = pattern[k]
                let rx1 = s.x + Int(round(pat.x1 * cosT - pat.y1 * sinT))
                let ry1 = s.y + Int(round(pat.x1 * sinT + pat.y1 * cosT))
                let rx2 = s.x + Int(round(pat.x2 * cosT - pat.y2 * sinT))
                let ry2 = s.y + Int(round(pat.x2 * sinT + pat.y2 * cosT))
                let g1 = smooth[ry1 * w + rx1]
                let g2 = smooth[ry2 * w + rx2]
                if g1 < g2 {
                    let bit = UInt64(1) << (k & 63)
                    switch k >> 6 {
                    case 0: d0 |= bit
                    case 1: d1 |= bit
                    case 2: d2 |= bit
                    default: d3 |= bit
                    }
                }
            }
            features.append(VisualFeature(p: s.p, d0: d0, d1: d1, d2: d2, d3: d3))
        }
        return features
    }

    private static func gyroAngle(_ a: simd_quatf?, _ b: simd_quatf) -> Float {
        guard let a else { return .pi }
        let d = min(Float(1.0), max(Float(0.0), abs(simd_dot(a.vector, b.vector))))
        return 2.0 * acos(d)
    }

    private static func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let t0: Float = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
        let t1: Float = a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
        let t2: Float = a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        return acos(max(Float(-1), min(Float(1), ((t0 + t1 + t2) - 1.0) * 0.5)))
    }
}