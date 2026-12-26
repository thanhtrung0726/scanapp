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
    var rayNorm: SIMD2<Float> // (X/Z, Y/Z) đã khử méo thấu kính & gương 45° cho PnP
    var hasValidDepth: Bool = true
    var isDark: Bool
    var physRadius: Float
    var score: Float
    var matchedID: Int
    var checkPrintedSize = false
    var coreAspect: Float = 1

    func matchesSize(of marker: GlobalPhysicalMarker) -> Bool {
        !checkPrintedSize || PrintedRing.compatible(physRadius * 2, marker.physRadius * 2)
    }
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

/// Bộ nhận diện marker vòng tròn đồng tâm kiểu công nghiệp (WhyCon / Photogrammetry):
/// 1) Độ phân giải đầy đủ (w × h) với ảnh tích phân kép (25×25 & 15×15)
/// 2) Kiểm tra cấu trúc topo vòng đen bao kín lõi trắng/xám + đồng tâm + tỉ lệ diện tích bất biến phối cảnh
/// 3) Tinh chỉnh tâm sub-pixel bằng cực đại gradient trên 16 tia hướng tâm (trung vị 8 cặp đối xứng)
/// 4) Giải tư thế lai 2D-Ray PnP + mỏ neo 3D mềm, triệt nhiễu chiều sâu Z của TrueDepth
final class PhysicalMarkerTracker {
    private(set) var globalMarkers: [GlobalPhysicalMarker] = []
    private(set) var isMapLocked = false

    private struct MarkerObsItem {
        var id: Int
        var rayNorm: SIMD2<Float>
        var pCam: SIMD3<Float>
        var hasDepth: Bool
    }

    private struct MarkerObsFrame {
        var pose: simd_float4x4
        var obs: [MarkerObsItem]
    }

    private var obsFrames: [MarkerObsFrame] = []

    var confirmedCount: Int {
        var c = 0
        for m in globalMarkers where m.obsCount >= 2 { c += 1 }
        return c
    }

    private var nextID = 1
    private var mapVersion = 0
    private var lastEmittedVersion = -1

    // Bộ đệm tái sử dụng mỗi frame để tránh cấp phát heap liên tục
    private var grayFull: [UInt8] = []
    private var integral: [Int32] = []
    private var visited: [UInt8] = []
    private var ringVisited: [UInt16] = []
    private var ringStamp: UInt16 = 0
    private var bfsQueue: [Int] = []
    private var ringQueue: [Int] = []
    private var borderDarkSeeds: [Int] = []
    private var wCached = 0
    private var hCached = 0

    // Bảng gamma 0.42 nâng vùng tối (ngược sáng / vật đen) tiệm cận cảm nhận mắt người
    private static let gammaLUT: [UInt8] = (0..<256).map { i in
        UInt8(min(255, Int(round(255.0 * pow(Double(i) / 255.0, 0.42)))))
    }

    // 16 hướng tia hướng tâm cho tinh chỉnh sub-pixel
    private static let rayDirs16: [(Float, Float)] = (0..<16).map { k in
        let a = Float(k) * (.pi / 8.0)
        return (cos(a), sin(a))
    }

    private static let ringAngles8: [(Float, Float)] = [
        (1.0, 0.0), (0.7071, 0.7071), (0.0, 1.0), (-0.7071, 0.7071),
        (-1.0, 0.0), (-0.7071, -0.7071), (0.0, -1.0), (0.7071, -0.7071)
    ]

    // Cache tam giác chòm sao marker toàn cục để tìm lại góc mất bám trong O(log M)
    private struct GlobalTriangle {
        var i0: Int
        var i1: Int
        var i2: Int
        var d1: Float // ngắn nhất
        var d2: Float // trung bình
        var d3: Float // dài nhất
    }

    private var triCache: [GlobalTriangle] = []
    private var triCacheDirty = true

    func reset() {
        globalMarkers.removeAll(keepingCapacity: true)
        triCache.removeAll(keepingCapacity: true)
        obsFrames.removeAll(keepingCapacity: false)
        isMapLocked = false
        nextID = 1
        mapVersion = 0
        lastEmittedVersion = -1
        triCacheDirty = true
    }

    func recordObservation(detected: [DetectedPhysicalMarker], pose: simd_float4x4) {
        guard !isMapLocked, obsFrames.count < 120 else { return }
        if let last = obsFrames.last {
            let t0 = SIMD3<Float>(last.pose.columns.3.x, last.pose.columns.3.y, last.pose.columns.3.z)
            let t1 = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
            let dAng = Self.rotationAngle(last.pose, pose)
            if dAng < 0.08 && simd_distance(t0, t1) < 0.020 { return }
        }
        var items: [MarkerObsItem] = []
        items.reserveCapacity(detected.count)
        for d in detected where d.matchedID >= 1 {
            items.append(MarkerObsItem(id: d.matchedID, rayNorm: d.rayNorm, pCam: d.pCam, hasDepth: d.hasValidDepth))
        }
        if items.count >= 3 {
            obsFrames.append(MarkerObsFrame(pose: pose, obs: items))
        }
    }

    /// Xóa mốc nhiễu (obsCount < 2), chạy 3 vòng tinh chỉnh Bundle Adjustment nhẹ từ góc nhìn đa hướng,
    /// rồi KHÓA CỨNG khung marker (tuyệt đối không thêm hoặc xê dịch tọa độ mốc nữa).
    @discardableResult
    func lockAndOptimizeMap() -> Int {
        let stable = confirmedCount
        guard stable >= 3 else { return stable }
        globalMarkers.removeAll { $0.obsCount < 2 }

        var idToIdx: [Int: Int] = [:]
        idToIdx.reserveCapacity(globalMarkers.count)
        for (idx, m) in globalMarkers.enumerated() {
            idToIdx[m.id] = idx
        }

        if obsFrames.count >= 3 {
            for _ in 0..<3 {
                // Step A: Tinh chỉnh lại tư thế camera từng frame quan sát theo bản đồ mốc hiện tại
                for f in 0..<obsFrames.count {
                    var matches: [PairMatch] = []
                    matches.reserveCapacity(obsFrames[f].obs.count)
                    for o in obsFrames[f].obs {
                        guard let gIdx = idToIdx[o.id] else { continue }
                        matches.append(PairMatch(
                            detIdx: 0,
                            gIdx: gIdx,
                            cam: o.pCam,
                            rayNorm: o.rayNorm,
                            hasValidDepth: o.hasDepth,
                            world: globalMarkers[gIdx].pWorld
                        ))
                    }
                    if matches.count >= 3,
                       let ref = refineSE3(initPose: obsFrames[f].pose, inliers: matches, thresh3D: 0.015, threshRay: 0.0045, lockedMode: true) {
                        obsFrames[f].pose = ref.pose
                    }
                }

                // Step B: Tam giác hóa đa tia có mỏ neo 3D mềm để khử nhiễu độ sâu Z cho từng marker
                var hList = [simd_double3x3](repeating: simd_double3x3(0), count: globalMarkers.count)
                var bList = [SIMD3<Double>](repeating: SIMD3<Double>(), count: globalMarkers.count)
                var obsCounts = [Int](repeating: 0, count: globalMarkers.count)

                for fr in obsFrames {
                    let p = fr.pose
                    let r = simd_double3x3(columns: (
                        SIMD3<Double>(Double(p.columns.0.x), Double(p.columns.0.y), Double(p.columns.0.z)),
                        SIMD3<Double>(Double(p.columns.1.x), Double(p.columns.1.y), Double(p.columns.1.z)),
                        SIMD3<Double>(Double(p.columns.2.x), Double(p.columns.2.y), Double(p.columns.2.z))
                    ))
                    let camC = SIMD3<Double>(Double(p.columns.3.x), Double(p.columns.3.y), Double(p.columns.3.z))

                    for o in fr.obs {
                        guard let gIdx = idToIdx[o.id] else { continue }
                        let dCam = simd_normalize(SIMD3<Double>(Double(o.rayNorm.x), Double(o.rayNorm.y), 1.0))
                        let d = r * dCam
                        let proj = simd_double3x3(1.0) - simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
                        hList[gIdx] = hList[gIdx] + proj
                        bList[gIdx] += proj * camC
                        obsCounts[gIdx] += 1
                    }
                }

                for g in 0..<globalMarkers.count where obsCounts[g] >= 2 {
                    let oldP = globalMarkers[g].pWorld
                    let oldD = SIMD3<Double>(Double(oldP.x), Double(oldP.y), Double(oldP.z))
                    let H = hList[g] + simd_double3x3(diagonal: SIMD3<Double>(repeating: 0.15))
                    let b = bList[g] + oldD * 0.15
                    let det = simd_determinant(H)
                    guard abs(det) > 1e-6 else { continue }
                    let newD = H.inverse * b
                    let newP = SIMD3<Float>(Float(newD.x), Float(newD.y), Float(newD.z))
                    if newP.x.isFinite && newP.y.isFinite && newP.z.isFinite && simd_distance(newP, oldP) < 0.008 {
                        globalMarkers[g].pWorld = newP
                    }
                }
            }
        }

        obsFrames.removeAll(keepingCapacity: false)
        isMapLocked = true
        triCacheDirty = true
        mapVersion += 1
        return globalMarkers.count
    }

    private static func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let t0: Float = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
        let t1: Float = a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
        let t2: Float = a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        return acos(max(Float(-1), min(Float(1), ((t0 + t1 + t2) - 1.0) * 0.5)))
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
                w depthW: Int, h depthH: Int,
                lo: Float, hi: Float,
                rayLUTX: [Float], rayLUTY: [Float],
                markerPriorityMode: Bool = false,
                staticRings: Bool = false) -> [DetectedPhysicalMarker] {
        guard depthW >= 48, depthH >= 48,
              rayLUTX.count == depthW * depthH,
              rayLUTY.count == depthW * depthH,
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

        // Keep small white cores visible even if TrueDepth supplies a smaller depth map.
        // Bound the search cost. Refine edges on the original video plane below.
        guard !staticRings || vw * depthH == vh * depthW else { return [] }
        let scale = staticRings ? min(1.0, 1280.0 / Double(max(vw, vh))) : 1.0
        let w = staticRings ? Int((Double(vw) * scale).rounded()) : depthW
        let h = staticRings ? Int((Double(vh) * scale).rounded()) : depthH
        let toDepthX = Float(depthW) / Float(w)
        let toDepthY = Float(depthH) / Float(h)
        let total = w * h
        let intStride = w + 1
        let intCount = intStride * (h + 1)

        if wCached != w || hCached != h || grayFull.count != total {
            wCached = w
            hCached = h
            grayFull = [UInt8](repeating: 0, count: total)
            integral = [Int32](repeating: 0, count: intCount)
            visited = [UInt8](repeating: 0, count: total)
            ringVisited = [UInt16](repeating: 0, count: total)
            ringStamp = 0
            bfsQueue.reserveCapacity(3000)
            ringQueue.reserveCapacity(8192)
            borderDarkSeeds.reserveCapacity(64)
        } else {
            visited.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress { memset(base, 0, total) }
            }
            for i in 0..<intStride { integral[i] = 0 }
        }

        // 1. Chép ảnh xám đầy đủ (w × h) qua LUT nâng vùng tối và dựng bảng tổng tích phân 2D
        for y in 0..<h {
            let vy = min(vh - 1, y * vh / h)
            let srcLine = yPtr.advanced(by: vy * yRow)
            let gBase = y * w
            let iCur = (y + 1) * intStride
            let iPrev = y * intStride
            integral[iCur] = 0
            var rowSum: Int32 = 0
            for x in 0..<w {
                let vx = min(vw - 1, x * vw / w)
                let val = Self.gammaLUT[Int(srcLine[vx])]
                grayFull[gBase + x] = val
                rowSum += Int32(val)
                integral[iCur + x + 1] = integral[iPrev + x + 1] + rowSum
            }
        }

        @inline(__always)
        func localMean(_ x: Int, _ y: Int, _ halfR: Int) -> Int {
            let x0 = max(0, x - halfR)
            let y0 = max(0, y - halfR)
            let x1 = min(w, x + halfR + 1)
            let y1 = min(h, y + halfR + 1)
            let sum = integral[y1 * intStride + x1]
                    - integral[y0 * intStride + x1]
                    - integral[y1 * intStride + x0]
                    + integral[y0 * intStride + x0]
            return Int(sum) / max(1, (x1 - x0) * (y1 - y0))
        }

        @inline(__always)
        func sampleBilinearGray(_ fx: Float, _ fy: Float) -> Float {
            if staticRings {
                // Native luminance for the ring and its edges, in search-grid coordinates.
                let x = min(Float(vw - 1), max(0, fx * Float(vw) / Float(w)))
                let y = min(Float(vh - 1), max(0, fy * Float(vh) / Float(h)))
                let ix = min(vw - 2, Int(x)), iy = min(vh - 2, Int(y))
                let p = iy * yRow + ix
                let u = x - Float(ix), v = y - Float(iy)
                func gray(_ i: Int) -> Float { Float(Self.gammaLUT[Int(yPtr[i])]) }
                let top = gray(p) * (1 - u) + gray(p + 1) * u
                let bottom = gray(p + yRow) * (1 - u) + gray(p + yRow + 1) * u
                return top * (1 - v) + bottom * v
            }
            let x0 = max(0, min(w - 2, Int(floor(fx))))
            let y0 = max(0, min(h - 2, Int(floor(fy))))
            let tx = fx - Float(x0)
            let ty = fy - Float(y0)
            let row0 = y0 * w + x0
            let row1 = row0 + w
            let top = Float(grayFull[row0]) * (1.0 - tx) + Float(grayFull[row0 + 1]) * tx
            let bot = Float(grayFull[row1]) * (1.0 - tx) + Float(grayFull[row1 + 1]) * tx
            return top * (1.0 - ty) + bot * ty
        }

        @inline(__always)
        func sampleFullDepth(_ px: Int, _ py: Int) -> Float {
            let cx = max(0, min(depthW - 1, Int((Float(px) * toDepthX).rounded())))
            let cy = max(0, min(depthH - 1, Int((Float(py) * toDepthY).rounded())))
            if let fp = filtPtr {
                let fz = fp[cy * depthW + cx]
                if fz > lo && fz < hi { return fz }
            }
            return depthBase.advanced(by: cy * depthRow).assumingMemoryBound(to: Float32.self)[cx]
        }

        @inline(__always)
        func nextRingStamp() -> UInt16 {
            if ringStamp == UInt16.max {
                ringVisited.withUnsafeMutableBufferPointer { buf in
                    if let base = buf.baseAddress { memset(base, 0, total * 2) }
                }
                ringStamp = 1
            } else {
                ringStamp += 1
            }
            return ringStamp
        }

        let margin = 10
        let seedStep = staticRings && max(w,h) <= 640 ? 1 : 2
        var results: [DetectedPhysicalMarker] = []
        results.reserveCapacity(40)

        // Stage 1: Tìm lõi tròn trắng/xám (I) của marker vòng đồng tâm kiểu WhyCon
        for sy in stride(from: margin, to: h - margin, by: seedStep) {
            let rowOff = sy * w
            for sx in stride(from: margin, to: w - margin, by: seedStep) {
                let sIdx = rowOff + sx
                if (visited[sIdx] & 1) != 0 { continue }

                let g0 = Int(grayFull[sIdx])
                guard g0 >= 42 else { continue }
                let lm0 = min(localMean(sx, sy, 24), localMean(sx, sy, 10))
                let diff0 = g0 - lm0
                guard diff0 >= 16 else { continue }

                visited[sIdx] |= 1
                bfsQueue.removeAll(keepingCapacity: true)
                borderDarkSeeds.removeAll(keepingCapacity: true)
                bfsQueue.append(sIdx)

                var head = 0
                var iMinX = sx, iMaxX = sx, iMinY = sy, iMaxY = sy
                var sumX: Double = 0, sumY: Double = 0
                var sumXX: Double = 0, sumYY: Double = 0, sumXY: Double = 0
                var blobSum = 0
                var blobSumSq = 0
                var blobPeakDiff = diff0
                var touchedBorder = false

                while head < bfsQueue.count {
                    let cur = bfsQueue[head]
                    head += 1
                    let cx = cur % w
                    let cy = cur / w

                    if cx <= margin || cx >= w - margin - 1 || cy <= margin || cy >= h - margin - 1 {
                        touchedBorder = true
                    }
                    if cx < iMinX { iMinX = cx }
                    if cx > iMaxX { iMaxX = cx }
                    if cy < iMinY { iMinY = cy }
                    if cy > iMaxY { iMaxY = cy }

                    let fx = Double(cx)
                    let fy = Double(cy)
                    sumX += fx
                    sumY += fy
                    sumXX += fx * fx
                    sumYY += fy * fy
                    sumXY += fx * fy
                    let gv = Int(grayFull[cur])
                    blobSum += gv
                    blobSumSq += gv * gv

                    if bfsQueue.count >= 3600 { continue }

                    let nbs = [cur - 1, cur + 1, cur - w, cur + w]
                    for nb in nbs {
                        let nx = nb % w
                        let ny = nb / w
                        if nx < margin || nx >= w - margin || ny < margin || ny >= h - margin { continue }
                        if (visited[nb] & 1) != 0 { continue }
                        let gn = Int(grayFull[nb])
                        let lmn = min(localMean(nx, ny, 24), localMean(nx, ny, 10))
                        let dn = gn - lmn
                        if dn >= 9 {
                            visited[nb] |= 1
                            bfsQueue.append(nb)
                            if dn > blobPeakDiff { blobPeakDiff = dn }
                        } else if gn <= g0 - 14 && borderDarkSeeds.count < 32 {
                            borderDarkSeeds.append(nb)
                        }
                    }
                }

                let areaI = bfsQueue.count
                guard !touchedBorder, areaI >= 9, areaI <= 3500 else { continue }

                let iBW = iMaxX - iMinX + 1
                let iBH = iMaxY - iMinY + 1
                let minSideI = max(1, min(iBW, iBH))
                let maxSideI = max(iBW, iBH)
                guard Float(maxSideI) / Float(minSideI) <= (staticRings ? 5.2 : 2.35) else { continue }

                let fillRatioI = Float(areaI) / Float(iBW * iBH)
                guard fillRatioI >= (staticRings ? 0.25 : 0.54) && fillRatioI <= (staticRings ? 1.0 : 0.96) else { continue }

                let nFI = Double(areaI)
                let iMeanX = sumX / nFI
                let iMeanY = sumY / nFI
                let mu20I = max(0.05, sumXX / nFI - iMeanX * iMeanX)
                let mu02I = max(0.05, sumYY / nFI - iMeanY * iMeanY)
                let mu11I = sumXY / nFI - iMeanX * iMeanY
                let diffMI = mu20I - mu02I
                let discI = sqrt(diffMI * diffMI + 4.0 * mu11I * mu11I)
                let eig1I = (mu20I + mu02I + discI) * 0.5
                let eig2I = max(0.05, (mu20I + mu02I - discI) * 0.5)
                let axisRatioI = sqrt(eig1I / eig2I)
                guard axisRatioI <= (staticRings ? 5.2 : 2.35) else { continue }
                let ellipse = PrintedRing(aspect: staticRings ? Float(axisRatioI) : 1,
                                          angle: staticRings ? Float(0.5 * atan2(2 * mu11I, diffMI)) : 0)

                let meanI = Float(blobSum) / Float(areaI)
                let varI = max(0.0, Float(blobSumSq) / Float(areaI) - meanI * meanI)
                let stdI = sqrt(varI)
                guard stdI < max(22.0, Float(blobPeakDiff) * 0.55) else { continue }

                // Stage 2: Xác minh topo vòng đen đồng tâm bao kín lõi (O)
                let rI = max(2.0, sqrt(Float(areaI) / .pi))
                let rProbe = staticRings ? rI * 1.22 : rI * 1.32 + 1.2
                var probeSamples: [Float] = []
                probeSamples.reserveCapacity(8)
                var probeCoords: [Int] = []
                probeCoords.reserveCapacity(8)

                for (ax, ay) in Self.ringAngles8 {
                    let offset = ellipse.direction(ax, ay) * rProbe
                    let x = Float(iMeanX) + offset.x
                    let y = Float(iMeanY) + offset.y
                    let rx = Int(round(x))
                    let ry = Int(round(y))
                    guard rx >= 1 && rx < w - 1 && ry >= 1 && ry < h - 1 else { continue }
                    let idxP = ry * w + rx
                    probeSamples.append(staticRings ? sampleBilinearGray(x,y) : Float(grayFull[idxP]))
                    probeCoords.append(idxP)
                }
                guard probeSamples.count == 8 else { continue }
                probeSamples.sort()
                let ringDarkEst = 0.5 * (probeSamples[3] + probeSamples[4])
                guard meanI - ringDarkEst >= 22.0, ringDarkEst <= 195.0 else { continue }

                var verifiedRing = false
                if staticRings {
                    // Both print profiles have a dark band from 1.0 to 1.43–1.50.
                    var sectors = 0
                    for (dx, dy) in Self.rayDirs16 {
                        let axis = ellipse.direction(dx, dy) * rI
                        func intensity(_ r: Float) -> Float {
                            sampleBilinearGray(Float(iMeanX) + r * axis.x, Float(iMeanY) + r * axis.y)
                        }
                        let band = min(intensity(1.15), intensity(1.30))
                        if PrintedRing.hasBand(core: intensity(0.60), band: band, outside: intensity(1.80)) {
                            sectors += 1
                        }
                    }
                    verifiedRing = sectors >= 12
                    if axisRatioI > 2.15 && !verifiedRing { continue }
                }

                let ringThresh = Int(min(meanI - 14.0, ringDarkEst + (meanI - ringDarkEst) * 0.42))
                let maxRingArea = min(18000, areaI * 8)
                let stamp = nextRingStamp()

                ringQueue.removeAll(keepingCapacity: true)
                for seed in borderDarkSeeds {
                    if Int(grayFull[seed]) <= ringThresh && ringVisited[seed] != stamp {
                        ringVisited[seed] = stamp
                        ringQueue.append(seed)
                    }
                }
                if ringQueue.count < 4 {
                    for pIdx in probeCoords {
                        if Int(grayFull[pIdx]) <= ringThresh && ringVisited[pIdx] != stamp {
                            ringVisited[pIdx] = stamp
                            ringQueue.append(pIdx)
                        }
                    }
                }

                var oHead = 0
                var oMinX = w, oMaxX = 0, oMinY = h, oMaxY = 0
                var oSumX: Double = 0, oSumY: Double = 0
                var oGraySum = 0
                var oTouchedBorder = false
                var oOverflow = false

                while !verifiedRing && oHead < ringQueue.count {
                    if ringQueue.count > maxRingArea {
                        oOverflow = true
                        break
                    }
                    let cur = ringQueue[oHead]
                    oHead += 1
                    let cx = cur % w
                    let cy = cur / w
                    if cx <= 2 || cx >= w - 3 || cy <= 2 || cy >= h - 3 {
                        oTouchedBorder = true
                    }
                    if cx < oMinX { oMinX = cx }
                    if cx > oMaxX { oMaxX = cx }
                    if cy < oMinY { oMinY = cy }
                    if cy > oMaxY { oMaxY = cy }
                    oSumX += Double(cx)
                    oSumY += Double(cy)
                    oGraySum += Int(grayFull[cur])

                    let nbs = [cur - 1, cur + 1, cur - w, cur + w]
                    for nb in nbs {
                        let nx = nb % w
                        let ny = nb / w
                        if nx < 1 || nx >= w - 1 || ny < 1 || ny >= h - 1 { continue }
                        if ringVisited[nb] == stamp { continue }
                        if Int(grayFull[nb]) <= ringThresh {
                            ringVisited[nb] = stamp
                            ringQueue.append(nb)
                            if ringQueue.count > maxRingArea {
                                oOverflow = true
                                break
                            }
                        }
                    }
                    if oOverflow { break }
                }

                var isConcentric = verifiedRing
                var acceptedMarker = verifiedRing
                var ringContrast: Float = meanI - ringDarkEst

                if !oOverflow && !oTouchedBorder && oHead >= 10 {
                    // Path A: Vòng đen kín đồng tâm bao lấy lõi trắng/xám (chuẩn WhyCon)
                    let areaO = oHead
                    let enclosed = (oMinX < iMinX && oMaxX > iMaxX && oMinY < iMinY && oMaxY > iMaxY)
                    if enclosed {
                        let oMeanX = oSumX / Double(areaO)
                        let oMeanY = oSumY / Double(areaO)
                        let centerDist = hypot(oMeanX - iMeanX, oMeanY - iMeanY)
                        let ratioOI = Float(areaO) / Float(areaI)
                        let oBW = oMaxX - oMinX + 1
                        let oBH = oMaxY - oMinY + 1
                        let oAspect = Float(max(oBW, oBH)) / Float(max(1, min(oBW, oBH)))
                        let totalArea = areaI + areaO
                        let fillTotal = Float(totalArea) / Float(max(1, oBW * oBH))
                        let meanO = Float(oGraySum) / Float(areaO)

                        if centerDist <= Double(max(2.5, 0.38 * rI)),
                           ratioOI >= 0.50 && ratioOI <= 7.5,
                           fillTotal >= 0.54 && fillTotal <= 0.96,
                           oAspect <= 2.45,
                           (meanI - meanO) >= 22.0 {
                            isConcentric = true
                            acceptedMarker = true
                            ringContrast = meanI - meanO
                        }
                    }
                }
                if !acceptedMarker {
                    // Path B: Fallback chặt khi vòng đen bị lóa/chạm bóng/dán trên nền vật đen kịt
                    if areaI >= 12 && Float(maxSideI) / Float(minSideI) <= 2.15 &&
                       axisRatioI <= 2.15 && fillRatioI >= 0.58 && stdI < 22.0 {
                        let rFallback = rI * 1.35 + 1.5
                        var fbVals: [Float] = []
                        fbVals.reserveCapacity(8)
                        var fbPass = 0
                        for (ax, ay) in Self.ringAngles8 {
                            let rx = Int(round(Float(iMeanX) + ax * rFallback))
                            let ry = Int(round(Float(iMeanY) + ay * rFallback))
                            guard rx >= 1 && rx < w - 1 && ry >= 1 && ry < h - 1 else { continue }
                            let rv = Float(grayFull[ry * w + rx])
                            fbVals.append(rv)
                            if meanI - rv >= 22.0 { fbPass += 1 }
                        }
                        if fbVals.count == 8 && fbPass >= 7 {
                            var rSum: Float = 0
                            for v in fbVals { rSum += v }
                            let rMean = rSum / 8.0
                            var rVar: Float = 0
                            for v in fbVals { let d = v - rMean; rVar += d * d }
                            let rStd = sqrt(rVar / 8.0)
                            let fbContrast = meanI - rMean
                            if rMean <= 190.0 && fbContrast >= 24.0 && rStd < max(18.0, fbContrast * 0.45) {
                                acceptedMarker = true
                                ringContrast = fbContrast
                            }
                        }
                    }
                }

                guard acceptedMarker else { continue }

                // Stage 3: Tinh chỉnh tâm sub-pixel bằng 16 tia gradient hướng tâm
                let sStart = max(1.0, rI * 0.45)
                let sEnd = rI * 1.65 + 2.0
                var edgeX = [Float](repeating: 0, count: 16)
                var edgeY = [Float](repeating: 0, count: 16)
                var edgeValid = [Bool](repeating: false, count: 16)
                let fcx0 = Float(iMeanX)
                let fcy0 = Float(iMeanY)

                for k in 0..<16 {
                    let (ax, ay) = Self.rayDirs16[k]
                    let direction = ellipse.direction(ax, ay)
                    let dx = direction.x, dy = direction.y
                    var bestGrad: Float = 0
                    var bestS: Float = 0
                    var prevG: Float = 0
                    var bestPrevG: Float = 0
                    var nextGPending = false
                    var bestNextG: Float = 0

                    var s = sStart
                    while s <= sEnd {
                        let pxA = fcx0 + dx * (s - 0.5)
                        let pyA = fcy0 + dy * (s - 0.5)
                        let pxB = fcx0 + dx * (s + 0.5)
                        let pyB = fcy0 + dy * (s + 0.5)
                        if pxA < 1 || pxA >= Float(w - 2) || pyA < 1 || pyA >= Float(h - 2) ||
                           pxB < 1 || pxB >= Float(w - 2) || pyB < 1 || pyB >= Float(h - 2) {
                            break
                        }
                        let grad = sampleBilinearGray(pxA, pyA) - sampleBilinearGray(pxB, pyB)
                        if nextGPending {
                            bestNextG = grad
                            nextGPending = false
                        }
                        if grad > bestGrad {
                            bestGrad = grad
                            bestS = s
                            bestPrevG = prevG
                            bestNextG = grad
                            nextGPending = true
                        }
                        prevG = grad
                        s += 0.5
                    }

                    if bestGrad >= 7.0 {
                        var sRefined = bestS
                        let denom = bestPrevG - 2.0 * bestGrad + bestNextG
                        if abs(denom) > 1e-4 {
                            let off = max(-0.5, min(0.5, 0.5 * (bestPrevG - bestNextG) / denom))
                            sRefined += off * 0.5
                        }
                        edgeX[k] = fcx0 + dx * sRefined
                        edgeY[k] = fcy0 + dy * sRefined
                        edgeValid[k] = true
                    }
                }

                var midXs: [Float] = []
                var midYs: [Float] = []
                midXs.reserveCapacity(8)
                midYs.reserveCapacity(8)
                for k in 0..<8 {
                    if edgeValid[k] && edgeValid[k + 8] {
                        midXs.append(0.5 * (edgeX[k] + edgeX[k + 8]))
                        midYs.append(0.5 * (edgeY[k] + edgeY[k + 8]))
                    }
                }

                let ux: Float
                let uy: Float
                let edgePairCount = midXs.count
                if staticRings && axisRatioI > 2.15 && edgePairCount < 5 { continue }
                if edgePairCount >= 5 {
                    midXs.sort()
                    midYs.sort()
                    let m = edgePairCount / 2
                    ux = edgePairCount % 2 == 1 ? midXs[m] : 0.5 * (midXs[m - 1] + midXs[m])
                    uy = edgePairCount % 2 == 1 ? midYs[m] : 0.5 * (midYs[m - 1] + midYs[m])
                } else {
                    // Fallback centroid theo trọng số cường độ trong lõi I
                    var wSum: Float = 0, wxSum: Float = 0, wySum: Float = 0
                    let baseline = 0.5 * (meanI + ringDarkEst)
                    for pIdx in bfsQueue {
                        let px = Float(pIdx % w)
                        let py = Float(pIdx / w)
                        let cw = max(0, Float(grayFull[pIdx]) - baseline)
                        if cw > 1.0 {
                            wSum += cw
                            wxSum += cw * px
                            wySum += cw * py
                        }
                    }
                    ux = wSum > 5.0 ? (wxSum / wSum) : fcx0
                    uy = wSum > 5.0 ? (wySum / wSum) : fcy0
                }
                guard ux >= 1.0 && ux < Float(w - 2) && uy >= 1.0 && uy < Float(h - 2) else { continue }

                // Stage 4: Lấy mẫu depth ưu tiên lõi trắng (9 điểm) + vành gần (8 điểm), tránh rơi ra ngoài mép vật mỏng
                let ix = Int(round(ux))
                let iy = Int(round(uy))
                let rInner = max(1.0, rI * 0.45)
                let rNear = rI * 1.25 + 1.5

                var innerDepths: [Float] = []
                innerDepths.reserveCapacity(9)
                let zCenter = sampleFullDepth(ix, iy)
                if zCenter > lo && zCenter < hi { innerDepths.append(zCenter) }
                for (ax, ay) in Self.ringAngles8 {
                    let offset = ellipse.direction(ax, ay) * rInner
                    let zi = sampleFullDepth(Int(round(ux + offset.x)), Int(round(uy + offset.y)))
                    if zi > lo && zi < hi { innerDepths.append(zi) }
                }

                var nearDepths: [Float] = []
                nearDepths.reserveCapacity(8)
                for (ax, ay) in Self.ringAngles8 {
                    let offset = ellipse.direction(ax, ay) * rNear
                    let zn = sampleFullDepth(Int(round(ux + offset.x)), Int(round(uy + offset.y)))
                    if zn > lo && zn < hi { nearDepths.append(zn) }
                }

                var zFinal: Float = 0.35
                var hasValidDepth = true
                var depthOK = false
                if innerDepths.count >= 4 {
                    innerDepths.sort()
                    let c = innerDepths.count
                    let zInner = innerDepths[c / 2]
                    if (innerDepths[(c * 3) / 4] - innerDepths[c / 4]) < 0.010 {
                        if nearDepths.count >= 4 {
                            nearDepths.sort()
                            let n = nearDepths.count
                            let zNear = nearDepths[n / 2]
                            if abs(zInner - zNear) <= 0.008 {
                                zFinal = 0.65 * zInner + 0.35 * zNear
                                depthOK = true
                            }
                        } else if c >= 6 && (innerDepths[(c * 3) / 4] - innerDepths[c / 4]) < 0.008 {
                            zFinal = zInner
                            depthOK = true
                        }
                    }
                } else if nearDepths.count >= 6 {
                    nearDepths.sort()
                    let n = nearDepths.count
                    if (nearDepths[(n * 3) / 4] - nearDepths[n / 4]) < 0.010 {
                        zFinal = nearDepths[n / 2]
                        depthOK = true
                    }
                }

                if depthOK && zFinal > lo && zFinal < hi {
                    hasValidDepth = true
                } else if isMapLocked && (isConcentric || ringContrast >= 28.0) {
                    // Khi đã KHÓA khung marker: giữ lại marker góc nghiêng sát sàn bị rớt depth để giải bằng 2D-Ray PnP
                    hasValidDepth = false
                    zFinal = 0.35
                } else {
                    continue
                }

                // Kiểm đường kính vật lý của lõi trắng/xám (2 mm .. 25 mm) khi có depth thật
                let lutX = ux * toDepthX, lutY = uy * toDepthY
                let x0LUT = max(0, min(depthW - 2, Int(floor(lutX))))
                let y0LUT = max(0, min(depthH - 2, Int(floor(lutY))))
                let idx00 = y0LUT * depthW + x0LUT
                let dxStep = abs(rayLUTX[idx00 + 1] - rayLUTX[idx00])
                let dyStep = abs(rayLUTY[idx00 + depthW] - rayLUTY[idx00])
                let avgRayStep = max(1e-4, 0.5 * (dxStep * toDepthX + dyStep * toDepthY))
                let diamPxFull = sqrt(Float(areaI) * 4.0 / .pi) * simd_length(ellipse.major)
                var physDiam: Float = 0.008
                if hasValidDepth {
                    physDiam = diamPxFull * zFinal * avgRayStep
                    guard physDiam >= 0.0020 && physDiam <= 0.025 else { continue }
                    if staticRings && !(0.0045...0.014).contains(physDiam) { continue }
                }

                // Nội suy song tuyến tia chiếu đã khử méo thấu kính (+ gương 45°)
                let tx = lutX - Float(x0LUT)
                let ty = lutY - Float(y0LUT)
                let rxTop = rayLUTX[idx00] * (1.0 - tx) + rayLUTX[idx00 + 1] * tx
                let rxBot = rayLUTX[idx00 + depthW] * (1.0 - tx) + rayLUTX[idx00 + depthW + 1] * tx
                let ryTop = rayLUTY[idx00] * (1.0 - tx) + rayLUTY[idx00 + 1] * tx
                let ryBot = rayLUTY[idx00 + depthW] * (1.0 - tx) + rayLUTY[idx00 + depthW + 1] * tx
                let rayX = rxTop * (1.0 - ty) + rxBot * ty
                let rayY = ryTop * (1.0 - ty) + ryBot * ty
                let pCam = SIMD3<Float>(rayX * zFinal, rayY * zFinal, zFinal)

                let baseScore = ringContrast * min(1.5, Float(max(4, edgePairCount)) / 6.0) / Float(axisRatioI)
                let score = isConcentric ? (baseScore * 2.0) : baseScore

                let cand = DetectedPhysicalMarker(
                    screenNorm: SIMD2<Float>(ux / Float(w), uy / Float(h)),
                    radiusNorm: (rI * 1.45) / Float(min(w, h)),
                    pCam: pCam,
                    rayNorm: SIMD2<Float>(rayX, rayY),
                    hasValidDepth: hasValidDepth,
                    isDark: false,
                    physRadius: physDiam * 0.5,
                    score: score,
                    matchedID: -1, checkPrintedSize: staticRings && hasValidDepth,
                    coreAspect: Float(axisRatioI)
                )

                var dupIdx = -1
                for i in 0..<results.count {
                    let isDup: Bool
                    if !cand.hasValidDepth || !results[i].hasValidDepth {
                        isDup = hypot(results[i].screenNorm.x - cand.screenNorm.x,
                                      results[i].screenNorm.y - cand.screenNorm.y) < 0.025
                    } else {
                        isDup = simd_distance(results[i].pCam, cand.pCam) < 0.006
                    }
                    if isDup {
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

        // Bàn xoay / No-Marker phụ trợ: nhận thêm chấm đen đặc trên nền sáng (không chạy ở Marker mode để tránh nhiễu)
        if !staticRings && !markerPriorityMode && results.count < 32 {
            detectStrictDarkDots(
                w: w, h: h, margin: margin, lo: lo, hi: hi,
                rayLUTX: rayLUTX, rayLUTY: rayLUTY,
                sampleDepth: sampleFullDepth,
                localMean25: { localMean($0, $1, 12) },
                results: &results
            )
        }

        if results.count > 40 {
            results.sort { $0.score > $1.score }
            results.removeSubrange(40..<results.count)
        }
        return results
    }

    private func detectStrictDarkDots(w: Int, h: Int, margin: Int,
                                      lo: Float, hi: Float,
                                      rayLUTX: [Float], rayLUTY: [Float],
                                      sampleDepth: (Int, Int) -> Float,
                                      localMean25: (Int, Int) -> Int,
                                      results: inout [DetectedPhysicalMarker]) {
        for sy in stride(from: margin, to: h - margin, by: 2) {
            let rowOff = sy * w
            for sx in stride(from: margin, to: w - margin, by: 2) {
                let sIdx = rowOff + sx
                if (visited[sIdx] & 2) != 0 { continue }

                let g0 = Int(grayFull[sIdx])
                let lm0 = localMean25(sx, sy)
                let diff0 = lm0 - g0
                guard g0 <= 105, diff0 >= 40 else { continue }

                visited[sIdx] |= 2
                bfsQueue.removeAll(keepingCapacity: true)
                bfsQueue.append(sIdx)

                var head = 0
                var minX = sx, maxX = sx, minY = sy, maxY = sy
                var sumX: Double = 0, sumY: Double = 0
                var sumXX: Double = 0, sumYY: Double = 0, sumXY: Double = 0
                var blobSum = 0, blobSumSq = 0
                var touchedBorder = false

                while head < bfsQueue.count {
                    let cur = bfsQueue[head]
                    head += 1
                    let cx = cur % w, cy = cur / w
                    if cx <= margin || cx >= w - margin - 1 || cy <= margin || cy >= h - margin - 1 {
                        touchedBorder = true
                    }
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }
                    let fx = Double(cx), fy = Double(cy)
                    sumX += fx; sumY += fy
                    sumXX += fx * fx; sumYY += fy * fy; sumXY += fx * fy
                    let gv = Int(grayFull[cur])
                    blobSum += gv; blobSumSq += gv * gv
                    if bfsQueue.count >= 1800 { continue }

                    for nb in [cur - 1, cur + 1, cur - w, cur + w] {
                        let nx = nb % w, ny = nb / w
                        if nx < margin || nx >= w - margin || ny < margin || ny >= h - margin { continue }
                        if (visited[nb] & 2) != 0 { continue }
                        let gn = Int(grayFull[nb])
                        if localMean25(nx, ny) - gn >= 24 {
                            visited[nb] |= 2
                            bfsQueue.append(nb)
                        }
                    }
                }

                let area = bfsQueue.count
                guard !touchedBorder, area >= 36, area <= 1700 else { continue }
                let bw = maxX - minX + 1, bh = maxY - minY + 1
                guard Float(max(bw, bh)) / Float(max(1, min(bw, bh))) <= 1.75 else { continue }
                let fillRatio = Float(area) / Float(bw * bh)
                guard fillRatio >= 0.60 && fillRatio <= 0.96 else { continue }

                let nF = Double(area)
                let mx = sumX / nF, my = sumY / nF
                let mu20 = max(0.05, sumXX / nF - mx * mx)
                let mu02 = max(0.05, sumYY / nF - my * my)
                let mu11 = sumXY / nF - mx * my
                let dM = mu20 - mu02
                let disc = sqrt(dM * dM + 4.0 * mu11 * mu11)
                let axisRatio = sqrt(((mu20 + mu02 + disc) * 0.5) / max(0.05, (mu20 + mu02 - disc) * 0.5))
                guard axisRatio <= 1.80 else { continue }

                let blobMean = Float(blobSum) / Float(area)
                let blobStd = sqrt(max(0.0, Float(blobSumSq) / Float(area) - blobMean * blobMean))
                guard blobMean <= 105.0, blobStd < 26.0 else { continue }

                let rFull = max(3.5, sqrt(Float(area) / .pi))
                let rRing = rFull * 1.55 + 1.5
                var rSum: Float = 0, rPass = 0, rCount = 0
                for (ax, ay) in Self.ringAngles8 {
                    let rx = Int(round(Float(mx) + ax * rRing))
                    let ry = Int(round(Float(my) + ay * rRing))
                    guard rx >= 1 && rx < w - 1 && ry >= 1 && ry < h - 1 else { continue }
                    let rv = Float(grayFull[ry * w + rx])
                    rSum += rv; rCount += 1
                    if rv - blobMean >= 36.0 { rPass += 1 }
                }
                guard rCount == 8, rPass >= 7 else { continue }
                let rMean = rSum / 8.0
                guard rMean >= 125.0, (rMean - blobMean) >= 44.0 else { continue }

                let ux = Float(mx), uy = Float(my)
                let zCenter = sampleDepth(Int(round(ux)), Int(round(uy)))
                let r1D = rFull * 1.35 + 2.0
                var ringDepths: [Float] = []
                ringDepths.reserveCapacity(16)
                for (dx, dy) in Self.rayDirs16 {
                    let z = sampleDepth(Int(round(ux + dx * r1D)), Int(round(uy + dy * r1D)))
                    if z > lo && z < hi { ringDepths.append(z) }
                }
                guard ringDepths.count >= 8 else { continue }
                ringDepths.sort()
                let zMedian = ringDepths[ringDepths.count / 2]
                guard (ringDepths[(ringDepths.count * 3) / 4] - ringDepths[ringDepths.count / 4]) < 0.010 else { continue }
                if zCenter > lo && zCenter < hi && abs(zCenter - zMedian) > 0.005 { continue }

                let x0 = max(0, min(w - 2, Int(floor(ux))))
                let y0 = max(0, min(h - 2, Int(floor(uy))))
                let idx00 = y0 * w + x0
                let rayStep = max(1e-4, 0.5 * (abs(rayLUTX[idx00 + 1] - rayLUTX[idx00]) + abs(rayLUTY[idx00 + w] - rayLUTY[idx00])))
                let physDiam = sqrt(Float(area) * 4.0 / .pi) * zMedian * rayStep
                guard physDiam >= 0.0028 && physDiam <= 0.022 else { continue }

                let tx = ux - Float(x0), ty = uy - Float(y0)
                let rayX = (rayLUTX[idx00] * (1 - tx) + rayLUTX[idx00 + 1] * tx) * (1 - ty)
                         + (rayLUTX[idx00 + w] * (1 - tx) + rayLUTX[idx00 + w + 1] * tx) * ty
                let rayY = (rayLUTY[idx00] * (1 - tx) + rayLUTY[idx00 + 1] * tx) * (1 - ty)
                         + (rayLUTY[idx00 + w] * (1 - tx) + rayLUTY[idx00 + w + 1] * tx) * ty
                let pCam = SIMD3<Float>(rayX * zMedian, rayY * zMedian, zMedian)
                let cand = DetectedPhysicalMarker(
                    screenNorm: SIMD2<Float>(ux / Float(w), uy / Float(h)),
                    radiusNorm: rFull / Float(min(w, h)),
                    pCam: pCam,
                    rayNorm: SIMD2<Float>(rayX, rayY),
                    isDark: true,
                    physRadius: physDiam * 0.5,
                    score: (rMean - blobMean) / Float(axisRatio),
                    matchedID: -1
                )

                var dup = false
                for i in 0..<results.count {
                    if simd_distance(results[i].pCam, cand.pCam) < 0.006 {
                        dup = true; break
                    }
                }
                if !dup { results.append(cand) }
            }
        }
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
        if isMapLocked {
            // Chế độ khung đã khóa: CHỈ ĐỌC để gán ID hiển thị, tuyệt đối không thêm/sửa mốc
            let invPose = pose.inverse
            for i in 0..<detected.count {
                var bestG = -1
                var bestErr: Float = 0.012
                for g in 0..<globalMarkers.count {
                    let q4 = invPose * SIMD4<Float>(globalMarkers[g].pWorld, 1.0)
                    let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                    guard q.z > 0.05 else { continue }
                    let err: Float
                    if detected[i].hasValidDepth {
                        err = simd_distance(q, detected[i].pCam)
                    } else {
                        err = hypot(q.x - detected[i].rayNorm.x * q.z, q.y - detected[i].rayNorm.y * q.z)
                    }
                    if err < bestErr {
                        bestErr = err
                        bestG = g
                    }
                }
                if bestG >= 0 {
                    detected[i].matchedID = globalMarkers[bestG].id
                }
            }
            return
        }

        for i in 0..<detected.count {
            guard detected[i].hasValidDepth else { continue }
            let pW4 = pose * SIMD4<Float>(detected[i].pCam, 1.0)
            let pW = SIMD3<Float>(pW4.x, pW4.y, pW4.z)

            var bestG = -1
            var bestDist: Float = 0.008 // 8 mm
            for g in 0..<globalMarkers.count {
                let d = simd_distance(globalMarkers[g].pWorld, pW)
                if d < bestDist {
                    bestDist = d
                    bestG = g
                }
            }

            if bestG >= 0 {
                guard detected[i].matchesSize(of: globalMarkers[bestG]) else { continue }
                let c = globalMarkers[bestG].obsCount
                if c < 60 {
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
                if minAnyDist >= 0.010 {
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

    // MARK: - Private Hybrid 2D-Ray PnP + 3D Pose Solvers

    private struct PairMatch {
        var detIdx: Int
        var gIdx: Int
        var cam: SIMD3<Float>
        var rayNorm: SIMD2<Float>
        var hasValidDepth: Bool = true
        var world: SIMD3<Float>
    }

    private func estimateFromPredictedPose(detected: inout [DetectedPhysicalMarker],
                                           predictedPose: simd_float4x4,
                                           radius: Float) -> MarkerPoseEstimate? {
        let detCount = detected.count
        let gCount = globalMarkers.count

        var bestGForD = [Int](repeating: -1, count: detCount)
        let matchThresh: Float = isMapLocked ? min(0.018, radius) : radius
        var bestDistForD = [Float](repeating: matchThresh, count: detCount)
        var bestDForG = [Int](repeating: -1, count: gCount)
        var bestDistForG = [Float](repeating: matchThresh, count: gCount)

        if isMapLocked {
            let predInv = predictedPose.inverse
            for i in 0..<detCount {
                let d = detected[i]
                for g in 0..<gCount {
                    guard detected[i].matchesSize(of: globalMarkers[g]) else { continue }
                    let q4 = predInv * SIMD4<Float>(globalMarkers[g].pWorld, 1.0)
                    let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                    guard q.z > 0.05 else { continue }
                    if d.hasValidDepth && abs(q.z - d.pCam.z) >= 0.025 { continue }
                    let rayErr = hypot(q.x - d.rayNorm.x * q.z, q.y - d.rayNorm.y * q.z)
                    if rayErr < bestDistForD[i] {
                        bestDistForD[i] = rayErr
                        bestGForD[i] = g
                    }
                    if rayErr < bestDistForG[g] {
                        bestDistForG[g] = rayErr
                        bestDForG[g] = i
                    }
                }
            }
        } else {
            for i in 0..<detCount {
                guard detected[i].hasValidDepth else { continue }
                let p4 = predictedPose * SIMD4<Float>(detected[i].pCam, 1.0)
                let pPred = SIMD3<Float>(p4.x, p4.y, p4.z)
                for g in 0..<gCount {
                    guard detected[i].matchesSize(of: globalMarkers[g]) else { continue }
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
        }

        var matches: [PairMatch] = []
        matches.reserveCapacity(detCount)
        for i in 0..<detCount {
            let g = bestGForD[i]
            if g >= 0 && bestDForG[g] == i {
                matches.append(PairMatch(
                    detIdx: i,
                    gIdx: g,
                    cam: detected[i].pCam,
                    rayNorm: detected[i].rayNorm,
                    hasValidDepth: detected[i].hasValidDepth,
                    world: globalMarkers[g].pWorld
                ))
            }
        }
        guard matches.count >= 3 else { return nil }

        guard let res = solveFromMatchesRansac(matches: matches, detList: detected, predictedPose: predictedPose) else { return nil }

        let spread = maxTriangleSpan(inliers: res.inliers)
        let ok = (res.inliers.count >= 4 && res.meanErr < 0.0038)
            || (res.inliers.count == 3 && res.meanErr < 0.0026 && spread >= 0.022)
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
                    if d01 < 0.014 || d01 > 0.32 { continue }
                    for c in (b + 1)..<m {
                        let i2 = indices[c]
                        let p2 = globalMarkers[i2].pWorld
                        let d12 = simd_distance(p1, p2)
                        let d02 = simd_distance(p0, p2)
                        if d12 < 0.014 || d12 > 0.32 || d02 < 0.014 || d02 > 0.32 { continue }
                        if simd_length(simd_cross(p1 - p0, p2 - p0)) <= 0.00028 { continue }

                        var sd = (d01, d12, d02)
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }
                        if sd.1 > sd.2 { swap(&sd.1, &sd.2) }
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }

                        triCache.append(GlobalTriangle(i0: i0, i1: i1, i2: i2, d1: sd.0, d2: sd.1, d3: sd.2))
                        if triCache.count >= 1800 { break }
                    }
                    if triCache.count >= 1800 { break }
                }
                if triCache.count >= 1800 { break }
            }
        } else {
            indices.sort { globalMarkers[$0].obsCount > globalMarkers[$1].obsCount }
            if indices.count > 120 { indices.removeSubrange(120..<indices.count) }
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
                    if d01 >= 0.014 && d01 <= 0.32 { neighbors.append((i1, d01)) }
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
                        if d12 < 0.014 || d12 > 0.32 { continue }
                        if simd_length(simd_cross(p1 - p0, p2 - p0)) <= 0.00028 { continue }

                        var sd = (d01, d12, d02)
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }
                        if sd.1 > sd.2 { swap(&sd.1, &sd.2) }
                        if sd.0 > sd.1 { swap(&sd.0, &sd.1) }

                        triCache.append(GlobalTriangle(i0: i0, i1: i1, i2: i2, d1: sd.0, d2: sd.1, d3: sd.2))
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
        let depthIndices = detected.indices.filter { detected[$0].hasValidDepth }
        guard !triCache.isEmpty, depthIndices.count >= 3 else { return nil }

        let dLimit = min(14, depthIndices.count)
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
        let sideTol: Float = 0.006 // 6 mm (phù hợp sai số chiều sâu TrueDepth)

        for ai in 0..<(dLimit - 2) {
            let ca = detected[depthIndices[ai]].pCam
            for bi in (ai + 1)..<(dLimit - 1) {
                let cb = detected[depthIndices[bi]].pCam
                let d01 = simd_distance(ca, cb)
                if d01 < 0.014 || d01 > 0.32 { continue }
                for ci in (bi + 1)..<dLimit {
                    let cc = detected[depthIndices[ci]].pCam
                    let d12 = simd_distance(cb, cc)
                    let d02 = simd_distance(ca, cc)
                    if d12 < 0.014 || d12 > 0.32 || d02 < 0.014 || d02 > 0.32 { continue }
                    if simd_length(simd_cross(cb - ca, cc - ca)) <= 0.00028 { continue }

                    var sd = (d01, d12, d02)
                    if sd.0 > sd.1 { swap(&sd.0, &sd.1) }
                    if sd.1 > sd.2 { swap(&sd.1, &sd.2) }
                    if sd.0 > sd.1 { swap(&sd.0, &sd.1) }

                    triTested += 1
                    var idx = lowerBound(sd.2 - sideTol)
                    let hiD3 = sd.2 + sideTol
                    while idx < nCache && triCache[idx].d3 <= hiD3 {
                        let gt = triCache[idx]
                        idx += 1
                        guard abs(gt.d1 - sd.0) < sideTol,
                              abs(gt.d2 - sd.1) < sideTol else { continue }

                        let gIdxTuple = [gt.i0, gt.i1, gt.i2]
                        for (p0, p1, p2) in perms {
                            let g0 = gIdxTuple[p0], g1 = gIdxTuple[p1], g2 = gIdxTuple[p2]
                            let w0 = globalMarkers[g0].pWorld
                            let w1 = globalMarkers[g1].pWorld
                            let w2 = globalMarkers[g2].pWorld
                            if abs(d01 - simd_distance(w0, w1)) > sideTol ||
                               abs(d12 - simd_distance(w1, w2)) > sideTol ||
                               abs(d02 - simd_distance(w0, w2)) > sideTol {
                                continue
                            }
                            hypEvaluated += 1
                            if hypEvaluated > 180 { break }
                            guard let hyp = solveRigidTriplet(c0: ca, c1: cb, c2: cc, w0: w0, w1: w1, w2: w2) else {
                                continue
                            }

                            var hits = 0
                            var errSum: Float = 0
                            for det in detected where det.hasValidDepth {
                                let q4 = hyp * SIMD4<Float>(det.pCam, 1.0)
                                let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                                var minD: Float = 0.0070
                                for gm in globalMarkers {
                                    let dist = simd_distance(q, gm.pWorld)
                                    if dist < minD { minD = dist }
                                }
                                if minD < 0.0070 {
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

        let minReq = (globalMarkers.count <= 6) ? 3 : 4
        guard bestCount >= minReq, let winPose = bestPose else { return nil }

        let matched = gatherMutualInliers(pose: winPose, detected: detected, thresh: 0.0075)
        guard matched.count >= minReq else { return nil }

        guard let refined = refineSE3(initPose: winPose, inliers: matched, thresh3D: 0.0070, threshRay: 0.0032, lockedMode: isMapLocked) else {
            return nil
        }

        let ok = (refined.inliers.count >= 4 && refined.meanErr < 0.0034)
            || (refined.inliers.count == 3 && globalMarkers.count <= 6 && refined.meanErr < 0.0024)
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
                                        detList: [DetectedPhysicalMarker],
                                        predictedPose: simd_float4x4) -> (pose: simd_float4x4, inliers: [PairMatch], meanErr: Float)? {
        let n = matches.count
        guard n >= 3 else { return nil }

        var directRes: (pose: simd_float4x4, inliers: [PairMatch], meanErr: Float)? = nil
        if isMapLocked {
            directRes = refineSE3(initPose: predictedPose, inliers: matches, thresh3D: 0.012, threshRay: 0.0032, lockedMode: true)
        }

        let depthMatches = matches.filter { $0.hasValidDepth }
        var ransacRes: (pose: simd_float4x4, inliers: [PairMatch], meanErr: Float)? = nil
        let dn = depthMatches.count
        if dn >= 3 {
            var bestPose: simd_float4x4?
            var bestHits = 0
            var bestErrSum = Float.greatestFiniteMagnitude
            let thresh: Float = 0.0070

            if dn == 3 {
                bestPose = solveRigidTriplet(
                    c0: depthMatches[0].cam, c1: depthMatches[1].cam, c2: depthMatches[2].cam,
                    w0: depthMatches[0].world, w1: depthMatches[1].world, w2: depthMatches[2].world
                )
                if bestPose != nil { bestHits = 3 }
            } else {
                var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
                @inline(__always)
                func nextIdx(_ bound: Int) -> Int {
                    rng = rng &* 6364136223846793005 &+ 1
                    return Int((rng >> 33) % UInt64(bound))
                }
                let maxIter = min(120, max(24, dn * dn))
                for _ in 0..<maxIter {
                    let i0 = nextIdx(dn)
                    var i1 = nextIdx(dn); if i1 == i0 { i1 = (i0 + 1) % dn }
                    var i2 = nextIdx(dn)
                    if i2 == i0 || i2 == i1 { i2 = (i1 + 1) % dn }
                    if i2 == i0 { i2 = (i1 + 2) % dn }
                    if i0 == i1 || i1 == i2 || i0 == i2 { continue }

                    let m0 = depthMatches[i0], m1 = depthMatches[i1], m2 = depthMatches[i2]
                    guard let hyp = solveRigidTriplet(
                        c0: m0.cam, c1: m1.cam, c2: m2.cam,
                        w0: m0.world, w1: m1.world, w2: m2.world
                    ) else { continue }

                    var hits = 0
                    var eSum: Float = 0
                    for m in depthMatches {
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

            if bestHits >= 3, let winPose = bestPose {
                let gathered = gatherMutualInliers(pose: winPose, detected: detList, thresh: 0.0075)
                let baseInliers = gathered.count >= bestHits ? gathered : depthMatches.filter {
                    let q4 = winPose * SIMD4<Float>($0.cam, 1.0)
                    return simd_distance(SIMD3<Float>(q4.x, q4.y, q4.z), $0.world) < thresh
                }
                if baseInliers.count >= 3 {
                    ransacRes = refineSE3(initPose: winPose, inliers: baseInliers, thresh3D: 0.0070, threshRay: 0.0032, lockedMode: isMapLocked)
                }
            }
        }

        if let dR = directRes, let rR = ransacRes {
            if dR.inliers.count != rR.inliers.count {
                return dR.inliers.count > rR.inliers.count ? dR : rR
            }
            return dR.meanErr <= rR.meanErr ? dR : rR
        }
        return directRes ?? ransacRes
    }

    private func gatherMutualInliers(pose: simd_float4x4,
                                     detected: [DetectedPhysicalMarker],
                                     thresh: Float) -> [PairMatch] {
        let detCount = detected.count
        let gCount = globalMarkers.count
        let useThresh = isMapLocked ? min(thresh, 0.0065) : thresh
        var bestGForD = [Int](repeating: -1, count: detCount)
        var bestDistD = [Float](repeating: useThresh, count: detCount)
        var bestDForG = [Int](repeating: -1, count: gCount)
        var bestDistG = [Float](repeating: useThresh, count: gCount)

        if isMapLocked {
            let tInv = pose.inverse
            for i in 0..<detCount {
                let det = detected[i]
                for g in 0..<gCount {
                    guard detected[i].matchesSize(of: globalMarkers[g]) else { continue }
                    let q4 = tInv * SIMD4<Float>(globalMarkers[g].pWorld, 1.0)
                    let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                    guard q.z > 0.05 else { continue }
                    if det.hasValidDepth && abs(q.z - det.pCam.z) >= 0.025 { continue }
                    let d = hypot(q.x - det.rayNorm.x * q.z, q.y - det.rayNorm.y * q.z)
                    if d < bestDistD[i] { bestDistD[i] = d; bestGForD[i] = g }
                    if d < bestDistG[g] { bestDistG[g] = d; bestDForG[g] = i }
                }
            }
        } else {
            for i in 0..<detCount {
                guard detected[i].hasValidDepth else { continue }
                let q4 = pose * SIMD4<Float>(detected[i].pCam, 1.0)
                let q = SIMD3<Float>(q4.x, q4.y, q4.z)
                for g in 0..<gCount {
                    guard detected[i].matchesSize(of: globalMarkers[g]) else { continue }
                    let d = simd_distance(q, globalMarkers[g].pWorld)
                    if d < bestDistD[i] { bestDistD[i] = d; bestGForD[i] = g }
                    if d < bestDistG[g] { bestDistG[g] = d; bestDForG[g] = i }
                }
            }
        }

        var out: [PairMatch] = []
        out.reserveCapacity(detCount)
        for i in 0..<detCount {
            let g = bestGForD[i]
            if g >= 0 && bestDForG[g] == i {
                out.append(PairMatch(
                    detIdx: i,
                    gIdx: g,
                    cam: detected[i].pCam,
                    rayNorm: detected[i].rayNorm,
                    hasValidDepth: detected[i].hasValidDepth,
                    world: globalMarkers[g].pWorld
                ))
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
        if abs(dc01 - dw01) > 0.006 || abs(dc12 - dw12) > 0.006 || abs(dc02 - dw02) > 0.006 {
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

    /// Tối ưu SE(3) lai: chế độ khóa cứng dùng thuần 2D-Ray PnP (+ gợi ý Z rất nhẹ 0.08 khi có depth)
    private func refineSE3(initPose: simd_float4x4,
                           inliers: [PairMatch],
                           thresh3D: Float,
                           threshRay: Float,
                           lockedMode: Bool = false) -> (pose: simd_float4x4, inliers: [PairMatch], meanErr: Float)? {
        var tInv = initPose.inverse // camFromWorld
        var A = [Double](repeating: 0, count: 42)

        for _ in 0..<5 {
            for i in 0..<42 { A[i] = 0 }
            var used = 0
            for m in inliers {
                let q4 = tInv * SIMD4<Float>(m.world, 1.0)
                let q = SIMD3<Double>(Double(q4.x), Double(q4.y), Double(q4.z))
                guard q.z > 0.05 else { continue }
                used += 1

                let rx = Double(m.rayNorm.x)
                let ry = Double(m.rayNorm.y)
                let wZ: Double = lockedMode ? (m.hasValidDepth ? 0.08 : 0.0) : 0.28
                let g0 = SIMD3<Double>(1.0, 0.0, -rx)
                let g1 = SIMD3<Double>(0.0, 1.0, -ry)
                let r0 = q.x - rx * q.z
                let r1 = q.y - ry * q.z

                var rows: [(SIMD3<Double>, SIMD3<Double>, Double)] = [
                    (simd_cross(q, g0), g0, r0),
                    (simd_cross(q, g1), g1, r1)
                ]
                if wZ > 0.0 {
                    let g2 = SIMD3<Double>(0.0, 0.0, wZ)
                    let r2 = wZ * (q.z - Double(m.cam.z))
                    rows.append((simd_cross(q, g2), g2, r2))
                }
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
            guard used >= 3 else { break }
            for a in 0..<6 {
                for b in 0..<a { A[a * 7 + b] = A[b * 7 + a] }
            }
            var singular = false
            for i in 0..<6 {
                A[i * 7 + i] += 1e-6
                let pivot = A[i * 7 + i]
                guard abs(pivot) > 1e-12 else { singular = true; break }
                for r in 0..<6 where r != i {
                    let f = A[r * 7 + i] / pivot
                    for c in i..<7 { A[r * 7 + c] -= f * A[i * 7 + c] }
                }
            }
            if singular { break }
            let drx = Float(A[6] / A[0]), dry = Float(A[13] / A[8]), drz = Float(A[20] / A[16])
            let dtx = Float(A[27] / A[24]), dty = Float(A[34] / A[32]), dtz = Float(A[41] / A[40])
            let rot = SIMD3<Float>(drx, dry, drz)
            let ang = simd_length(rot)
            if !ang.isFinite || ang > 0.6 || simd_length(SIMD3(dtx, dty, dtz)) > 0.25 { break }
            let dq = ang > 1e-7 ? simd_quatf(angle: ang, axis: rot / ang) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            var dMat = simd_float4x4(dq)
            dMat.columns.3 = SIMD4<Float>(dtx, dty, dtz, 1)
            tInv = dMat * tInv
        }

        let refinedPose = tInv.inverse
        var finalInliers: [PairMatch] = []
        finalInliers.reserveCapacity(inliers.count)
        var errSum: Float = 0
        for m in inliers {
            let q4 = tInv * SIMD4<Float>(m.world, 1.0)
            let q = SIMD3<Float>(q4.x, q4.y, q4.z)
            guard q.z > 0.05 else { continue }
            let rayErr = hypot(q.x - m.rayNorm.x * q.z, q.y - m.rayNorm.y * q.z)
            let d3 = simd_distance(q, m.cam)
            let depthOK = lockedMode ? (!m.hasValidDepth || abs(q.z - m.cam.z) < 0.012) : (!m.hasValidDepth || d3 < thresh3D)
            if rayErr < threshRay && depthOK {
                finalInliers.append(m)
                errSum += rayErr + (m.hasValidDepth ? 0.35 * abs(q.z - m.cam.z) : 0.0)
            }
        }
        guard finalInliers.count >= 3 else { return nil }
        return (refinedPose, finalInliers, errSum / Float(finalInliers.count))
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
