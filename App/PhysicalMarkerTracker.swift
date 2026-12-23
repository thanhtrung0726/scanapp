import Foundation
import CoreGraphics
import AVFoundation
import simd

struct OverlayMarkerDot: Equatable {
    let id: Int      // -1 nếu chưa gán ID cố định, >= 1 nếu đã ghi nhớ vào bản đồ 3D
    let x: CGFloat   // [0, 1] theo chiều ngang ảnh dọc (portrait)
    let y: CGFloat   // [0, 1] theo chiều dọc ảnh dọc (portrait)
    let radius: CGFloat
    let confirmed: Bool
}

struct DetectedPhysicalMarker {
    var screenNorm: SIMD2<Float>
    var radiusNorm: Float
    var pCam: SIMD3<Float>
    var isDark: Bool
    var physRadius: Float
    var score: Float
    var matchedID: Int
}

struct GlobalPhysicalMarker {
    var id: Int
    var pWorld: SIMD3<Float>
    var obsCount: Int
    var isDark: Bool
    var physRadius: Float
    var lastSeenFrame: Int
}

struct MarkerPoseEstimate {
    var pose: simd_float4x4
    var inliers: Int
    var meanErr: Float
    var isGlobalMatch: Bool
}

/// Bộ nhận diện & ghi nhớ tọa độ 3D thực của các chấm tròn marker (đen/trắng tương phản cao)
/// trên vật thể hoặc bàn xoay, tự động highlight chấm đỏ và bám chòm sao 3D bất biến xoay.
final class PhysicalMarkerTracker {
    private(set) var globalMarkers: [GlobalPhysicalMarker] = []

    var confirmedCount: Int {
        var c = 0
        for m in globalMarkers where m.obsCount >= 2 { c += 1 }
        return c
    }

    private var nextID = 1
    private var mapVersion = 0
    private var lastEmittedVersion = -1

    // Bộ đệm tái sử dụng mỗi frame để tránh cấp phát heap liên tục
    private var grayHalf: [UInt8] = []
    private var integral: [Int32] = []
    private var visited: [UInt8] = []
    private var bfsQueue: [Int] = []
    private var hwCached = 0
    private var hhCached = 0

    // Cache tam giác chòm sao marker toàn cục để tìm lại góc mất bám trong O(log M)
    private struct GlobalTriangle {
        var i0: Int
        var i1: Int
        var i2: Int
        var d1: Float // ngắn nhất
        var d2: Float // trung bình
        var d3: Float // dài nhất
        var darkBits: UInt8
    }

    private var triCache: [GlobalTriangle] = []
    private var triCacheDirty = true

    func reset() {
        globalMarkers.removeAll(keepingCapacity: true)
        triCache.removeAll(keepingCapacity: true)
        nextID = 1
        mapVersion = 0
        lastEmittedVersion = -1
        triCacheDirty = true
    }

    func consumeConfirmedWorldPositionsIfChanged() -> [SIMD3<Float>]? {
        guard mapVersion != lastEmittedVersion else { return nil }
        lastEmittedVersion = mapVersion
        var pts: [SIMD3<Float>] = []
        pts.reserveCapacity(globalMarkers.count)
        for m in globalMarkers where m.obsCount >= 2 {
            pts.append(m.pWorld)
        }
        return pts
    }

    func detect(videoBuffer: CVPixelBuffer?,
                filtPtr: UnsafePointer<Float>?,
                depthBase: UnsafeMutableRawPointer,
                depthRow: Int,
                w: Int, h: Int,
                lo: Float, hi: Float,
                rayLUTX: [Float], rayLUTY: [Float],
                markerPriorityMode: Bool = false) -> [DetectedPhysicalMarker] {
        guard w >= 32, h >= 32,
              rayLUTX.count == w * h,
              rayLUTY.count == w * h,
              let vb = videoBuffer,
              CVPixelBufferGetPlaneCount(vb) > 0 else {
            return []
        }

        CVPixelBufferLockBaseAddress(vb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(vb, .readOnly) }
        guard let rawY = CVPixelBufferGetBaseAddressOfPlane(vb, 0) else { return [] }
        let yPtr = UnsafePointer(rawY.assumingMemoryBound(to: UInt8.self))
        let vw = CVPixelBufferGetWidthOfPlane(vb, 0)
        let vh = CVPixelBufferGetHeightOfPlane(vb, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(vb, 0)
        guard vw >= 32, vh >= 32 else { return [] }

        let hw = w / 2
        let hh = h / 2
        let halfCount = hw * hh
        let intStride = hw + 1
        let intCount = intStride * (hh + 1)

        if hwCached != hw || hhCached != hh || grayHalf.count != halfCount {
            hwCached = hw
            hhCached = hh
            grayHalf = [UInt8](repeating: 0, count: halfCount)
            integral = [Int32](repeating: 0, count: intCount)
            visited = [UInt8](repeating: 0, count: halfCount)
            bfsQueue.reserveCapacity(512)
        } else {
            visited.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress { memset(base, 0, halfCount) }
            }
            for i in 0..<intStride { integral[i] = 0 }
        }

        // 1. Lấy mẫu Y-plane 2x và dựng bảng tổng tích phân 2D (Integral Image)
        for hy in 0..<hh {
            let y = hy * 2
            let vy = min(vh - 1, y * vh / h)
            let srcLine = yPtr.advanced(by: vy * yRow)
            let gBase = hy * hw
            let iCur = (hy + 1) * intStride
            let iPrev = hy * intStride
            integral[iCur] = 0
            var rowSum: Int32 = 0
            for hx in 0..<hw {
                let x = hx * 2
                let vx = min(vw - 1, x * vw / w)
                let val = srcLine[vx]
                grayHalf[gBase + hx] = val
                rowSum += Int32(val)
                integral[iCur + hx + 1] = integral[iPrev + hx + 1] + rowSum
            }
        }

        @inline(__always)
        func localMean19(_ x: Int, _ y: Int) -> Int {
            let x0 = x - 9
            let y0 = y - 9
            let x1 = x + 10
            let y1 = y + 10
            let sum = integral[y1 * intStride + x1]
                    - integral[y0 * intStride + x1]
                    - integral[y1 * intStride + x0]
                    + integral[y0 * intStride + x0]
            return Int(sum) / 361
        }

        @inline(__always)
        func localMean11(_ x: Int, _ y: Int) -> Int {
            let x0 = x - 5
            let y0 = y - 5
            let x1 = x + 6
            let y1 = y + 6
            let sum = integral[y1 * intStride + x1]
                    - integral[y0 * intStride + x1]
                    - integral[y1 * intStride + x0]
                    + integral[y0 * intStride + x0]
            return Int(sum) / 121
        }

        @inline(__always)
        func sampleFullDepth(_ px: Int, _ py: Int) -> Float {
            let cx = max(0, min(w - 1, px))
            let cy = max(0, min(h - 1, py))
            if let fp = filtPtr {
                let fz = fp[cy * w + cx]
                if fz > lo && fz < hi { return fz }
            }
            return depthBase.advanced(by: cy * depthRow).assumingMemoryBound(to: Float32.self)[cx]
        }

        @inline(__always)
        func sampleFullGray(_ px: Int, _ py: Int) -> Int {
            let cx = max(0, min(w - 1, px))
            let cy = max(0, min(h - 1, py))
            let vx = min(vw - 1, cx * vw / w)
            let vy = min(vh - 1, cy * vh / h)
            return Int(yPtr.advanced(by: vy * yRow)[vx])
        }

        let margin = 10
        var results: [DetectedPhysicalMarker] = []
        results.reserveCapacity(48)

        // Quét cả chấm tối (dark = true) lẫn chấm sáng phản quang (dark = false)
        let darkPasses = [true, false]
        let ringAngles: [(Float, Float)] = [
            (1.0, 0.0), (0.7071, 0.7071), (0.0, 1.0), (-0.7071, 0.7071),
            (-1.0, 0.0), (-0.7071, -0.7071), (0.0, -1.0), (0.7071, -0.7071)
        ]

        for isDark in darkPasses {
            let visitTag: UInt8 = isDark ? 1 : 2
            let threshDelta = markerPriorityMode ? (isDark ? 24 : 22) : (isDark ? 34 : 36)
            let bfsMinDiff = markerPriorityMode ? (isDark ? 14 : 12) : 22
            let minArea = markerPriorityMode ? 4 : 8
            let minPeakDiff = markerPriorityMode ? (isDark ? 26 : 24) : 38
            let maxAspect: Float = markerPriorityMode ? 2.35 : 2.2
            let minFill: Float = markerPriorityMode ? (isDark ? 0.34 : 0.44) : 0.46
            let maxFill: Float = markerPriorityMode ? 0.97 : 0.96
            let maxAxisRatio: Double = markerPriorityMode ? 2.35 : 2.25

            for sy in margin..<(hh - margin) {
                let rowOff = sy * hw
                for sx in margin..<(hw - margin) {
                    let sIdx = rowOff + sx
                    if (visited[sIdx] & visitTag) != 0 { continue }

                    let g0 = Int(grayHalf[sIdx])
                    let lm0 = markerPriorityMode
                        ? (isDark ? max(localMean19(sx, sy), localMean11(sx, sy))
                                  : min(localMean19(sx, sy), localMean11(sx, sy)))
                        : localMean19(sx, sy)
                    let diff0 = isDark ? (lm0 - g0) : (g0 - lm0)
                    guard diff0 >= threshDelta else { continue }

                    // 2. Flood fill 4 hướng gom cụm điểm marker
                    visited[sIdx] |= visitTag
                    bfsQueue.removeAll(keepingCapacity: true)
                    bfsQueue.append(sIdx)

                    var head = 0
                    var minX = sx, maxX = sx, minY = sy, maxY = sy
                    var sumX: Double = 0, sumY: Double = 0
                    var sumXX: Double = 0, sumYY: Double = 0, sumXY: Double = 0
                    var blobSum = 0
                    var blobPeakDiff = diff0
                    var touchedBorder = false

                    while head < bfsQueue.count {
                        let cur = bfsQueue[head]
                        head += 1
                        let cx = cur % hw
                        let cy = cur / hw

                        if cx <= margin || cx >= hw - margin - 1 || cy <= margin || cy >= hh - margin - 1 {
                            touchedBorder = true
                        }
                        if cx < minX { minX = cx }
                        if cx > maxX { maxX = cx }
                        if cy < minY { minY = cy }
                        if cy > maxY { maxY = cy }

                        let fx = Double(cx)
                        let fy = Double(cy)
                        sumX += fx
                        sumY += fy
                        sumXX += fx * fx
                        sumYY += fy * fy
                        sumXY += fx * fy
                        blobSum += Int(grayHalf[cur])

                        if bfsQueue.count >= 460 { continue }

                        let neighbors = [cur - 1, cur + 1, cur - hw, cur + hw]
                        for nb in neighbors {
                            let nx = nb % hw
                            let ny = nb / hw
                            if nx < margin || nx >= hw - margin || ny < margin || ny >= hh - margin { continue }
                            if (visited[nb] & visitTag) != 0 { continue }
                            let gn = Int(grayHalf[nb])
                            let lmn = markerPriorityMode
                                ? (isDark ? max(localMean19(nx, ny), localMean11(nx, ny))
                                          : min(localMean19(nx, ny), localMean11(nx, ny)))
                                : localMean19(nx, ny)
                            let dn = isDark ? (lmn - gn) : (gn - lmn)
                            if dn >= bfsMinDiff {
                                visited[nb] |= visitTag
                                bfsQueue.append(nb)
                                if dn > blobPeakDiff { blobPeakDiff = dn }
                            }
                        }
                    }

                    let area = bfsQueue.count
                    guard !touchedBorder, area >= minArea, area <= 450, blobPeakDiff >= minPeakDiff else { continue }

                    let bw = maxX - minX + 1
                    let bh = maxY - minY + 1
                    let minSide = max(1, min(bw, bh))
                    let maxSide = max(bw, bh)
                    guard Float(maxSide) / Float(minSide) <= maxAspect else { continue }

                    let fillRatio = Float(area) / Float(bw * bh)
                    guard fillRatio >= minFill && fillRatio <= maxFill else { continue }

                    // 3. Kiểm tra độ tròn / ellipse qua moment trung tâm cấp 2
                    let nF = Double(area)
                    let meanX = sumX / nF
                    let meanY = sumY / nF
                    let mu20 = max(0.05, sumXX / nF - meanX * meanX)
                    let mu02 = max(0.05, sumYY / nF - meanY * meanY)
                    let mu11 = sumXY / nF - meanX * meanY
                    let diffM = mu20 - mu02
                    let disc = sqrt(diffM * diffM + 4.0 * mu11 * mu11)
                    let eig1 = (mu20 + mu02 + disc) * 0.5
                    let eig2 = max(0.05, (mu20 + mu02 - disc) * 0.5)
                    let axisRatio = sqrt(eig1 / eig2)
                    guard axisRatio <= maxAxisRatio else { continue }

                    // 4. Kiểm tra vành nền bao quanh (dual-radius cho chấm sáng trong vòng đen mỏng)
                    let blobMean = Float(blobSum) / Float(area)
                    let rHalf = max(2.2, sqrt(Float(area) / .pi))
                    let r1 = max(rHalf + 1.0, rHalf * 1.32 + 0.3)
                    let r2 = rHalf * 1.70 + 0.8
                    let candidateRadii = (markerPriorityMode || !isDark) ? [r1, r2] : [r2]
                    let ringDiffMin: Float = markerPriorityMode ? 18.0 : (isDark ? 28.0 : 30.0)

                    var bestRingCount = 0
                    var bestRingPass = -1
                    var bestRMean: Float = 0
                    var bestRStd: Float = 0
                    var bestContrast: Float = -1

                    for ringRadiusH in candidateRadii {
                        var ringPass = 0
                        var ringVals = [Float](repeating: 0, count: 8)
                        var ringCount = 0

                        for (ax, ay) in ringAngles {
                            let rx = Int(round(Float(meanX) + ax * ringRadiusH))
                            let ry = Int(round(Float(meanY) + ay * ringRadiusH))
                            guard rx >= 1 && rx < hw - 1 && ry >= 1 && ry < hh - 1 else { continue }
                            let rv = Float(grayHalf[ry * hw + rx])
                            ringVals[ringCount] = rv
                            ringCount += 1
                            if isDark {
                                if rv - blobMean >= ringDiffMin { ringPass += 1 }
                            } else {
                                if blobMean - rv >= ringDiffMin { ringPass += 1 }
                            }
                        }
                        guard ringCount == 8 else { continue }

                        var rMean: Float = 0
                        for i in 0..<8 { rMean += ringVals[i] }
                        rMean /= 8.0
                        var rVar: Float = 0
                        for i in 0..<8 {
                            let d = ringVals[i] - rMean
                            rVar += d * d
                        }
                        let rStd = sqrt(rVar / 8.0)
                        let contrastStrength = abs(rMean - blobMean)
                        if ringPass > bestRingPass || (ringPass == bestRingPass && contrastStrength > bestContrast) {
                            bestRingCount = ringCount
                            bestRingPass = ringPass
                            bestRMean = rMean
                            bestRStd = rStd
                            bestContrast = contrastStrength
                        }
                    }

                    let minRingPass = markerPriorityMode ? 6 : 7
                    let minContrast: Float = markerPriorityMode ? (isDark ? 22.0 : 20.0) : 34.0
                    let stdFactor: Float = markerPriorityMode ? 0.82 : 0.72
                    guard bestRingCount == 8,
                          bestRingPass >= minRingPass,
                          bestContrast >= minContrast,
                          bestRStd < max(26.0, bestContrast * stdFactor) else { continue }
                    let rMean = bestRMean
                    let contrastStrength = bestContrast

                    // 5. Tinh chỉnh tâm sub-pixel trên ảnh xám gốc độ phân giải full (w × h)
                    let cxFullInit = Int(round(meanX * 2.0))
                    let cyFullInit = Int(round(meanY * 2.0))
                    let winR = min(22, max(4, Int(ceil(rHalf * 2.0)) + 2))
                    var wSum: Float = 0
                    var wxSum: Float = 0
                    var wySum: Float = 0
                    let xStart = max(1, cxFullInit - winR)
                    let xEnd = min(w - 2, cxFullInit + winR)
                    let yStart = max(1, cyFullInit - winR)
                    let yEnd = min(h - 2, cyFullInit + winR)
                    let baseline = 0.5 * (blobMean + rMean)

                    for fy in yStart...yEnd {
                        for fx in xStart...xEnd {
                            let gv = Float(sampleFullGray(fx, fy))
                            let cw = isDark ? (baseline - gv) : (gv - baseline)
                            if cw > 4.0 {
                                wSum += cw
                                wxSum += cw * Float(fx)
                                wySum += cw * Float(fy)
                            }
                        }
                    }
                    let ux = wSum > 10.0 ? (wxSum / wSum) : Float(meanX * 2.0)
                    let uy = wSum > 10.0 ? (wySum / wSum) : Float(meanY * 2.0)
                    guard ux >= 1.0 && ux < Float(w - 2) && uy >= 1.0 && uy < Float(h - 2) else { continue }

                    // 6. Chiếu sang tọa độ 3D TrueDepth + loại bỏ lỗ sâu (lỗ mũi/hốc tối) & nội suy nếu hụt depth
                    let ix = Int(round(ux))
                    let iy = Int(round(uy))
                    let zCenter = sampleFullDepth(ix, iy)

                    let rFull = max(4.0, rHalf * 2.0)
                    let ringDist = rFull + 3.5
                    var ringDepths: [Float] = []
                    ringDepths.reserveCapacity(16)
                    for step in 0..<16 {
                        let ang = Float(step) * (.pi / 8.0)
                        let rx = Int(round(ux + cos(ang) * ringDist))
                        let ry = Int(round(uy + sin(ang) * ringDist))
                        let zr = sampleFullDepth(rx, ry)
                        if zr > lo && zr < hi {
                            ringDepths.append(zr)
                        }
                    }

                    let zFinal: Float
                    if ringDepths.count >= 6 {
                        ringDepths.sort()
                        let mid = ringDepths.count / 2
                        let zMedian = ringDepths[mid]
                        let q25 = ringDepths[ringDepths.count / 4]
                        let q75 = ringDepths[(ringDepths.count * 3) / 4]
                        // Mặt vành quanh marker phải tương đối liên tục
                        let maxRingSpread: Float = markerPriorityMode ? 0.014 : 0.012
                        guard (q75 - q25) < maxRingSpread else { continue }

                        if zCenter > lo && zCenter < hi {
                            // Nếu tâm tụt/lồi quá ngưỡng so với vành -> đây là hốc/cạnh vật, không phải sticker phẳng
                            let maxCenterOffset: Float = markerPriorityMode ? 0.006 : 0.005
                            guard abs(zCenter - zMedian) <= maxCenterOffset else { continue }
                            zFinal = 0.5 * (zCenter + zMedian)
                        } else {
                            // Chấm đen/bóng làm rớt depth ở tâm -> dùng nội suy độ sâu vành xung quanh
                            zFinal = zMedian
                        }
                    } else if zCenter > lo && zCenter < hi {
                        zFinal = zCenter
                    } else {
                        continue
                    }

                    guard zFinal > lo && zFinal < hi else { continue }

                    // Kiểm kích thước vật lý thực tế của chấm marker
                    let x0LUT = max(0, min(w - 2, Int(floor(ux))))
                    let y0LUT = max(0, min(h - 2, Int(floor(uy))))
                    let idx00 = y0LUT * w + x0LUT
                    let dxStep = abs(rayLUTX[idx00 + 1] - rayLUTX[idx00])
                    let dyStep = abs(rayLUTY[idx00 + w] - rayLUTY[idx00])
                    let avgRayStep = max(1e-4, 0.5 * (dxStep + dyStep))
                    let diamPxFull = sqrt(Float(area) * 4.0 / .pi) * 2.0
                    let physDiam = diamPxFull * zFinal * avgRayStep
                    let minPhysDiam: Float = markerPriorityMode ? 0.0018 : 0.003
                    let maxPhysDiam: Float = markerPriorityMode ? 0.028 : 0.024
                    guard physDiam >= minPhysDiam && physDiam <= maxPhysDiam else { continue }

                    // Nội suy song tuyến tia chiếu từ LUT
                    let tx = ux - Float(x0LUT)
                    let ty = uy - Float(y0LUT)
                    let rxTop = rayLUTX[idx00] * (1.0 - tx) + rayLUTX[idx00 + 1] * tx
                    let rxBot = rayLUTX[idx00 + w] * (1.0 - tx) + rayLUTX[idx00 + w + 1] * tx
                    let ryTop = rayLUTY[idx00] * (1.0 - tx) + rayLUTY[idx00 + 1] * tx
                    let ryBot = rayLUTY[idx00 + w] * (1.0 - tx) + rayLUTY[idx00 + w + 1] * tx
                    let rayX = rxTop * (1.0 - ty) + rxBot * ty
                    let rayY = ryTop * (1.0 - ty) + ryBot * ty
                    let pCam = SIMD3<Float>(rayX * zFinal, rayY * zFinal, zFinal)

                    var score = contrastStrength * min(1.5, Float(bestRingPass) / 6.0) / Float(axisRatio)
                    if !isDark && bestRMean < 145.0 && (blobMean - bestRMean) >= 24.0 && bestRingPass >= 7 {
                        score *= 1.8
                    }
                    let cand = DetectedPhysicalMarker(
                        screenNorm: SIMD2<Float>(ux / Float(w), uy / Float(h)),
                        radiusNorm: rFull / Float(min(w, h)),
                        pCam: pCam,
                        isDark: isDark,
                        physRadius: physDiam * 0.5,
                        score: score,
                        matchedID: -1
                    )

                    // Khử trùng lặp 3D trong bán kính 6 mm
                    var dupIdx = -1
                    for i in 0..<results.count {
                        if simd_distance(results[i].pCam, cand.pCam) < 0.006 {
                            dupIdx = i
                            break
                        }
                    }
                    if dupIdx >= 0 {
                        if cand.score > results[dupIdx].score {
                            results[dupIdx] = cand
                        }
                    } else {
                        results.append(cand)
                    }
                }
            }
        }

        if results.count > 48 {
            results.sort { $0.score > $1.score }
            results.removeSubrange(48..<results.count)
        }
        return results
    }

    func estimatePose(detected: inout [DetectedPhysicalMarker],
                      predictedPose: simd_float4x4,
                      allowGlobalSearch: Bool,
                      widePredRadius: Float) -> MarkerPoseEstimate? {
        for i in 0..<detected.count { detected[i].matchedID = -1 }
        guard detected.count >= 3, globalMarkers.count >= 3 else { return nil }

        // Pass 1: Khớp nhanh theo vị trí dự đoán (1-to-1 mutual best)
        if let predEst = estimateFromPredictedPose(
            detected: &detected,
            predictedPose: predictedPose,
            radius: widePredRadius
        ) {
            return predEst
        }

        // Pass 2: Khớp chòm sao tam giác 3D toàn cục (khi mất bám hoặc xoay nhanh)
        if allowGlobalSearch {
            return estimateGlobalConstellation(detected: &detected)
        }
        return nil
    }

    func updateMap(detected: inout [DetectedPhysicalMarker],
                   pose: simd_float4x4,
                   frameIndex: Int,
                   allowAddNew: Bool) {
        for i in 0..<detected.count {
            let pW4 = pose * SIMD4<Float>(detected[i].pCam, 1.0)
            let pW = SIMD3<Float>(pW4.x, pW4.y, pW4.z)

            var bestG = -1
            var bestDist: Float = 0.007 // 7 mm
            for g in 0..<globalMarkers.count {
                let d = simd_distance(globalMarkers[g].pWorld, pW)
                if d < bestDist {
                    bestDist = d
                    bestG = g
                }
            }

            if bestG >= 0 {
                let c = globalMarkers[bestG].obsCount
                if c < 40 {
                    let fc = Float(c)
                    globalMarkers[bestG].pWorld = (globalMarkers[bestG].pWorld * fc + pW) / (fc + 1.0)
                    globalMarkers[bestG].physRadius = (globalMarkers[bestG].physRadius * fc + detected[i].physRadius) / (fc + 1.0)
                }
                globalMarkers[bestG].obsCount = min(1000, c + 1)
                globalMarkers[bestG].lastSeenFrame = frameIndex
                detected[i].matchedID = globalMarkers[bestG].id
                if c == 1 {
                    mapVersion += 1
                    triCacheDirty = true
                }
            } else if allowAddNew && globalMarkers.count < 300 {
                var minAnyDist = Float.greatestFiniteMagnitude
                for gm in globalMarkers {
                    let d = simd_distance(gm.pWorld, pW)
                    if d < minAnyDist { minAnyDist = d }
                }
                if minAnyDist >= 0.012 {
                    let newID = nextID
                    nextID += 1
                    globalMarkers.append(GlobalPhysicalMarker(
                        id: newID,
                        pWorld: pW,
                        obsCount: 1,
                        isDark: detected[i].isDark,
                        physRadius: detected[i].physRadius,
                        lastSeenFrame: frameIndex
                    ))
                    detected[i].matchedID = newID
                    triCacheDirty = true
                }
            }
        }

        // Dọn nhiễu thoáng qua chưa bao giờ được quan sát lại lần 2
        if frameIndex % 30 == 0 && !globalMarkers.isEmpty {
            let oldCount = globalMarkers.count
            globalMarkers.removeAll { $0.obsCount == 1 && (frameIndex - $0.lastSeenFrame) > 45 }
            if globalMarkers.count != oldCount {
                triCacheDirty = true
            }
        }
    }

    func makeOverlayDots(from detected: [DetectedPhysicalMarker]) -> [OverlayMarkerDot] {
        var obsByID: [Int: Int] = [:]
        obsByID.reserveCapacity(globalMarkers.count)
        for gm in globalMarkers { obsByID[gm.id] = gm.obsCount }

        return detected.map { d in
            let isConf = d.matchedID >= 0 && (obsByID[d.matchedID] ?? 0) >= 2
            return OverlayMarkerDot(
                id: d.matchedID,
                x: CGFloat(d.screenNorm.x),
                y: CGFloat(d.screenNorm.y),
                radius: CGFloat(d.radiusNorm),
                confirmed: isConf
            )
        }
    }

    // MARK: - Private Pose Solvers

    private struct PairMatch {
        var detIdx: Int
        var gIdx: Int
        var cam: SIMD3<Float>
        var world: SIMD3<Float>
    }

    private func estimateFromPredictedPose(detected: inout [DetectedPhysicalMarker],
                                           predictedPose: simd_float4x4,
                                           radius: Float) -> MarkerPoseEstimate? {
        let detCount = detected.count
        let gCount = globalMarkers.count

        var bestGForD = [Int](repeating: -1, count: detCount)
        var bestDistForD = [Float](repeating: radius, count: detCount)
        var bestDForG = [Int](repeating: -1, count: gCount)
        var bestDistForG = [Float](repeating: radius, count: gCount)

        for i in 0..<detCount {
            let p4 = predictedPose * SIMD4<Float>(detected[i].pCam, 1.0)
            let pPred = SIMD3<Float>(p4.x, p4.y, p4.z)
            for g in 0..<gCount {
                let d = simd_distance(pPred, globalMarkers[g].pWorld)
                if d < bestDistForD[i] {
                    bestDistForD[i] = d
                    bestGForD[i] = g
                }
                if d < bestDistForG[g] {
                    bestDistForG[g] = d
                    bestDForG[g] = i
                }
            }
        }

        var matches: [PairMatch] = []
        matches.reserveCapacity(detCount)
        for i in 0..<detCount {
            let g = bestGForD[i]
            if g >= 0 && bestDForG[g] == i {
                matches.append(PairMatch(detIdx: i, gIdx: g, cam: detected[i].pCam, world: globalMarkers[g].pWorld))
            }
        }
        guard matches.count >= 3 else { return nil }

        let solved = solveFromMatchesRansac(matches: matches, detList: detected)
        guard let res = solved else { return nil }

        let spread = maxTriangleSpan(inliers: res.inliers)
        let ok = (res.inliers.count >= 4 && res.meanErr < 0.0028)
            || (res.inliers.count == 3 && res.meanErr < 0.0020 && spread >= 0.025)
        guard ok else { return nil }

        for m in res.inliers {
            detected[m.detIdx].matchedID = globalMarkers[m.gIdx].id
        }
        return MarkerPoseEstimate(pose: res.pose, inliers: res.inliers.count, meanErr: res.meanErr, isGlobalMatch: false)
    }

    private func rebuildTriangleCacheIfNeeded() {
        guard triCacheDirty else { return }
        triCacheDirty = false
        triCache.removeAll(keepingCapacity: true)

        var indices: [Int] = []
        indices.reserveCapacity(globalMarkers.count)
        for (idx, m) in globalMarkers.enumerated() where m.obsCount >= 2 {
            indices.append(idx)
        }
        if indices.count < 4 {
            indices.removeAll(keepingCapacity: true)
            for idx in 0..<globalMarkers.count { indices.append(idx) }
        }
        guard indices.count >= 3 else { return }

        let m: Int
        if indices.count <= 24 {
            m = indices.count
            for a in 0..<(m - 2) {
                let i0 = indices[a]
                let p0 = globalMarkers[i0].pWorld
                for b in (a + 1)..<(m - 1) {
                    let i1 = indices[b]
                    let p1 = globalMarkers[i1].pWorld
                    let d01 = simd_distance(p0, p1)
                    if d01 < 0.015 || d01 > 0.28 { continue }
                    for c in (b + 1)..<m {
                        let i2 = indices[c]
                        let p2 = globalMarkers[i2].pWorld
                        let d12 = simd_distance(p1, p2)
                        let d02 = simd_distance(p0, p2)
                        if d12 < 0.015 || d12 > 0.28 || d02 < 0.015 || d02 > 0.28 { continue }
                        let area2 = simd_length(simd_cross(p1 - p0, p2 - p0))
                        if area2 <= 0.00030 { continue }

                        var sd = (d01, d12, d02)
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }
                        if sd.1 > sd.2 { swap(&sd.1, &sd.2) }
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }

                        let mask: UInt8 = (globalMarkers[i0].isDark ? 1 : 0)
                            + (globalMarkers[i1].isDark ? 1 : 0)
                            + (globalMarkers[i2].isDark ? 1 : 0)
                        triCache.append(GlobalTriangle(
                            i0: i0, i1: i1, i2: i2,
                            d1: sd.0, d2: sd.1, d3: sd.2,
                            darkBits: mask
                        ))
                        if triCache.count >= 1800 { break }
                    }
                    if triCache.count >= 1800 { break }
                }
                if triCache.count >= 1800 { break }
            }
        } else {
            // Quét diện tích lớn (1 m²): giữ tối đa 120 marker, tạo tam giác theo 7 láng giềng gần nhất
            indices.sort { globalMarkers[$0].obsCount > globalMarkers[$1].obsCount }
            if indices.count > 120 {
                indices.removeSubrange(120..<indices.count)
            }
            m = indices.count
            var neighbors: [(idx: Int, dist: Float)] = []
            neighbors.reserveCapacity(m)
            for a in 0..<(m - 2) {
                let i0 = indices[a]
                let p0 = globalMarkers[i0].pWorld
                neighbors.removeAll(keepingCapacity: true)
                for b in (a + 1)..<m {
                    let i1 = indices[b]
                    let d01 = simd_distance(p0, globalMarkers[i1].pWorld)
                    if d01 >= 0.015 && d01 <= 0.28 {
                        neighbors.append((i1, d01))
                    }
                }
                guard neighbors.count >= 2 else { continue }
                neighbors.sort { $0.dist < $1.dist }
                let kCount = min(7, neighbors.count)
                for j in 0..<(kCount - 1) {
                    let i1 = neighbors[j].idx
                    let p1 = globalMarkers[i1].pWorld
                    let d01 = neighbors[j].dist
                    for k in (j + 1)..<kCount {
                        let i2 = neighbors[k].idx
                        let p2 = globalMarkers[i2].pWorld
                        let d02 = neighbors[k].dist
                        let d12 = simd_distance(p1, p2)
                        if d12 < 0.015 || d12 > 0.28 { continue }
                        let area2 = simd_length(simd_cross(p1 - p0, p2 - p0))
                        if area2 <= 0.00030 { continue }

                        var sd = (d01, d12, d02)
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }
                        if sd.1 > sd.2 { swap(&sd.1, &sd.2) }
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }

                        let mask: UInt8 = (globalMarkers[i0].isDark ? 1 : 0)
                            + (globalMarkers[i1].isDark ? 1 : 0)
                            + (globalMarkers[i2].isDark ? 1 : 0)
                        triCache.append(GlobalTriangle(
                            i0: i0, i1: i1, i2: i2,
                            d1: sd.0, d2: sd.1, d3: sd.2,
                            darkBits: mask
                        ))
                        if triCache.count >= 2400 { break }
                    }
                    if triCache.count >= 2400 { break }
                }
                if triCache.count >= 2400 { break }
            }
        }
        triCache.sort { $0.d3 < $1.d3 }
    }

    private func estimateGlobalConstellation(detected: inout [DetectedPhysicalMarker]) -> MarkerPoseEstimate? {
        rebuildTriangleCacheIfNeeded()
        guard !triCache.isEmpty, detected.count >= 3 else { return nil }

        let dLimit = min(14, detected.count)
        let nCache = triCache.count

        func lowerBound(_ target: Float) -> Int {
            var lo = 0, hi = nCache
            while lo < hi {
                let mid = (lo + hi) >> 1
                if triCache[mid].d3 < target { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        let perms: [(Int, Int, Int)] = [
            (0, 1, 2), (0, 2, 1), (1, 0, 2), (1, 2, 0), (2, 0, 1), (2, 1, 0)
        ]

        var bestPose: simd_float4x4?
        var bestCount = 0
        var bestScoreErr = Float.greatestFiniteMagnitude
        var triTested = 0
        var hypEvaluated = 0

        for a in 0..<(dLimit - 2) {
            let ca = detected[a].pCam
            for b in (a + 1)..<(dLimit - 1) {
                let cb = detected[b].pCam
                let d01 = simd_distance(ca, cb)
                if d01 < 0.015 || d01 > 0.28 { continue }
                for c in (b + 1)..<dLimit {
                    let cc = detected[c].pCam
                    let d12 = simd_distance(cb, cc)
                    let d02 = simd_distance(ca, cc)
                    if d12 < 0.015 || d12 > 0.28 || d02 < 0.015 || d02 > 0.28 { continue }
                    if simd_length(simd_cross(cb - ca, cc - ca)) <= 0.00030 { continue }

                    var sd = (d01, d12, d02)
                    if sd.0 > sd.1 { swap(&sd.0, &sd.1) }
                    if sd.1 > sd.2 { swap(&sd.1, &sd.2) }
                    if sd.0 > sd.1 { swap(&sd.0, &sd.1) }

                    triTested += 1
                    var idx = lowerBound(sd.2 - 0.004)
                    let hiD3 = sd.2 + 0.004
                    while idx < nCache && triCache[idx].d3 <= hiD3 {
                        let gt = triCache[idx]
                        idx += 1
                        guard abs(gt.d1 - sd.0) < 0.004,
                              abs(gt.d2 - sd.1) < 0.004 else { continue }

                        let gIdxTuple = [gt.i0, gt.i1, gt.i2]
                        for (p0, p1, p2) in perms {
                            let g0 = gIdxTuple[p0], g1 = gIdxTuple[p1], g2 = gIdxTuple[p2]
                            let w0 = globalMarkers[g0].pWorld
                            let w1 = globalMarkers[g1].pWorld
                            let w2 = globalMarkers[g2].pWorld
                            if abs(d01 - simd_distance(w0, w1)) > 0.004 ||
                               abs(d12 - simd_distance(w1, w2)) > 0.004 ||
                               abs(d02 - simd_distance(w0, w2)) > 0.004 {
                                continue
                            }
                            hypEvaluated += 1
                            if hypEvaluated > 180 { break }
                            guard let hyp = solveRigidTriplet(c0: ca, c1: cb, c2: cc, w0: w0, w1: w1, w2: w2) else {
                                continue
                            }

                            var hits = 0
                            var errSum: Float = 0
                            for det in detected {
                                let q4 = hyp * SIMD4<Float>(det.pCam, 1.0)
                                let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                                var minD: Float = 0.0045
                                for gm in globalMarkers {
                                    let dist = simd_distance(q, gm.pWorld)
                                    if dist < minD { minD = dist }
                                }
                                if minD < 0.0045 {
                                    hits += 1
                                    errSum += minD
                                }
                            }

                            let avgE = hits > 0 ? (errSum / Float(hits)) : 1.0
                            if hits > bestCount || (hits == bestCount && avgE < bestScoreErr) {
                                bestCount = hits
                                bestScoreErr = avgE
                                bestPose = hyp
                            }
                        }
                        if hypEvaluated >= 180 { break }
                    }
                    if triTested >= 80 || hypEvaluated >= 180 { break }
                }
                if triTested >= 80 || hypEvaluated >= 180 { break }
            }
            if triTested >= 80 || hypEvaluated >= 180 { break }
        }

        let minReq = (globalMarkers.count <= 5) ? 3 : 4
        guard bestCount >= minReq, let winPose = bestPose else { return nil }

        // Gom cặp 1-to-1 từ hypothesis thắng để tinh chỉnh SE(3)
        let matched = gatherMutualInliers(pose: winPose, detected: detected, thresh: 0.0055)
        guard matched.count >= minReq else { return nil }

        guard let refined = refineSE3(initPose: winPose, inliers: matched, thresh: 0.0035) else {
            return nil
        }

        let finalThreshold: Float = 0.0025
        let ok = (refined.inliers.count >= 4 && refined.meanErr < finalThreshold)
            || (refined.inliers.count == 3 && globalMarkers.count <= 5 && refined.meanErr < 0.0018)
        guard ok else { return nil }

        for m in refined.inliers {
            detected[m.detIdx].matchedID = globalMarkers[m.gIdx].id
        }
        return MarkerPoseEstimate(
            pose: refined.pose,
            inliers: refined.inliers.count,
            meanErr: refined.meanErr,
            isGlobalMatch: true
        )
    }

    private func solveFromMatchesRansac(matches: [PairMatch],
                                        detList: [DetectedPhysicalMarker]) -> (pose: simd_float4x4, inliers: [PairMatch], meanErr: Float)? {
        let n = matches.count
        guard n >= 3 else { return nil }

        var bestPose: simd_float4x4?
        var bestHits = 0
        var bestErrSum = Float.greatestFiniteMagnitude
        let thresh: Float = 0.0045

        if n == 3 {
            bestPose = solveRigidTriplet(
                c0: matches[0].cam, c1: matches[1].cam, c2: matches[2].cam,
                w0: matches[0].world, w1: matches[1].world, w2: matches[2].world
            )
            if bestPose != nil { bestHits = 3 }
        } else {
            var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
            @inline(__always)
            func nextIdx(_ bound: Int) -> Int {
                rng = rng &* 6364136223846793005 &+ 1
                return Int((rng >> 33) % UInt64(bound))
            }
            let maxIter = min(120, max(24, n * n))
            for _ in 0..<maxIter {
                let i0 = nextIdx(n)
                var i1 = nextIdx(n); if i1 == i0 { i1 = (i0 + 1) % n }
                var i2 = nextIdx(n)
                if i2 == i0 || i2 == i1 { i2 = (i1 + 1) % n }
                if i2 == i0 { i2 = (i1 + 2) % n }
                if i0 == i1 || i1 == i2 || i0 == i2 { continue }

                let m0 = matches[i0], m1 = matches[i1], m2 = matches[i2]
                guard let hyp = solveRigidTriplet(
                    c0: m0.cam, c1: m1.cam, c2: m2.cam,
                    w0: m0.world, w1: m1.world, w2: m2.world
                ) else { continue }

                var hits = 0
                var eSum: Float = 0
                for m in matches {
                    let q4 = hyp * SIMD4<Float>(m.cam, 1.0)
                    let d = simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), m.world)
                    if d < thresh {
                        hits += 1
                        eSum += d
                    }
                }
                if hits > bestHits || (hits == bestHits && eSum < bestErrSum) {
                    bestHits = hits
                    bestErrSum = eSum
                    bestPose = hyp
                }
            }
        }

        guard bestHits >= 3, let winPose = bestPose else { return nil }
        let gathered = gatherMutualInliers(pose: winPose, detected: detList, thresh: 0.0055)
        let baseInliers = gathered.count >= bestHits ? gathered : matches.filter {
            let q4 = winPose * SIMD4<Float>($0.cam, 1.0)
            return simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), $0.world) < thresh
        }
        guard baseInliers.count >= 3 else { return nil }
        return refineSE3(initPose: winPose, inliers: baseInliers, thresh: 0.0038)
    }

    private func gatherMutualInliers(pose: simd_float4x4,
                                     detected: [DetectedPhysicalMarker],
                                     thresh: Float) -> [PairMatch] {
        let detCount = detected.count
        let gCount = globalMarkers.count
        var bestGForD = [Int](repeating: -1, count: detCount)
        var bestDistD = [Float](repeating: thresh, count: detCount)
        var bestDForG = [Int](repeating: -1, count: gCount)
        var bestDistG = [Float](repeating: thresh, count: gCount)

        for i in 0..<detCount {
            let q4 = pose * SIMD4<Float>(detected[i].pCam, 1.0)
            let q = SIMD3<Float>(q4.x, q4.y, q4.z)
            for g in 0..<gCount {
                let d = simd_distance(q, globalMarkers[g].pWorld)
                if d < bestDistD[i] { bestDistD[i] = d; bestGForD[i] = g }
                if d < bestDistG[g] { bestDistG[g] = d; bestDForG[g] = i }
            }
        }

        var out: [PairMatch] = []
        out.reserveCapacity(detCount)
        for i in 0..<detCount {
            let g = bestGForD[i]
            if g >= 0 && bestDForG[g] == i {
                out.append(PairMatch(detIdx: i, gIdx: g, cam: detected[i].pCam, world: globalMarkers[g].pWorld))
            }
        }
        return out
    }

    private func solveRigidTriplet(c0: SIMD3<Float>, c1: SIMD3<Float>, c2: SIMD3<Float>,
                                   w0: SIMD3<Float>, w1: SIMD3<Float>, w2: SIMD3<Float>) -> simd_float4x4? {
        let dc01 = simd_distance(c0, c1)
        let dc12 = simd_distance(c1, c2)
        let dc02 = simd_distance(c0, c2)
        if dc01 < 0.012 || dc12 < 0.012 || dc02 < 0.012 { return nil }

        let dw01 = simd_distance(w0, w1)
        let dw12 = simd_distance(w1, w2)
        let dw02 = simd_distance(w0, w2)
        if abs(dc01 - dw01) > 0.004 || abs(dc12 - dw12) > 0.004 || abs(dc02 - dw02) > 0.004 {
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

    private func refineSE3(initPose: simd_float4x4,
                           inliers: [PairMatch],
                           thresh: Float) -> (pose: simd_float4x4, inliers: [PairMatch], meanErr: Float)? {
        var t = initPose
        var A = [Double](repeating: 0, count: 42)
        for _ in 0..<4 {
            for i in 0..<42 { A[i] = 0 }
            for m in inliers {
                let q4 = t * SIMD4<Float>(m.cam, 1.0)
                let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                let err = q - m.world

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

        var finalInliers: [PairMatch] = []
        finalInliers.reserveCapacity(inliers.count)
        var errSum: Float = 0
        for m in inliers {
            let q4 = t * SIMD4<Float>(m.cam, 1.0)
            let dist = simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), m.world)
            if dist < thresh {
                finalInliers.append(m)
                errSum += dist
            }
        }
        guard finalInliers.count >= 3 else { return nil }
        return (t, finalInliers, errSum / Float(finalInliers.count))
    }

    private func maxTriangleSpan(inliers: [PairMatch]) -> Float {
        guard inliers.count >= 2 else { return 0 }
        var maxD: Float = 0
        for i in 0..<(inliers.count - 1) {
            for j in (i + 1)..<inliers.count {
                let d = simd_distance(inliers[i].world, inliers[j].world)
                if d > maxD { maxD = d }
            }
        }
        return maxD
    }
}