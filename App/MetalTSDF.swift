import Foundation
import Metal
import AVFoundation
import CoreGraphics
import UIKit
import simd

private struct BilateralParamsGPU {
    var width: Int32
    var height: Int32
    var lo: Float
    var hi: Float
}

private struct IntegrateParamsGPU {
    var toCam: simd_float4x4
    var originAndVoxel: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var refAndDistCenter: SIMD4<Float>
    var limits: SIMD4<Float>
    var scaleAndRadius: SIMD4<Float>
    var n: Int32
    var width: Int32
    var height: Int32
    var lutCount: Int32
}

private struct RaycastParamsGPU {
    var camPose: simd_float4x4
    var originAndVoxel: SIMD4<Float>
    var boxMinAndTrunc: SIMD4<Float>
    var boxMaxAndMinW: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var depthAndScale: SIMD4<Float>
    var n: Int32
    var outW: Int32
    var outH: Int32
    var useRayLUT: Int32
    var lutW: Int32
    var lutH: Int32
    var minWeight: Int32
    var stepScale: Int32
}

private struct GPUSample {
    var pAndValid: SIMD4<Float>
    var nAndPad: SIMD4<Float>
}

final class MetalTSDFEngine {
    let n = 224
    let voxelSize: Float = 0.00125 // 1.25 mm -> 28.0 cm cube
    let truncFront: Float = 0.0055
    let truncBack: Float = 0.0028

    private let device: MTLDevice
    private let cmdQueue: MTLCommandQueue
    private let clearPSO: MTLComputePipelineState
    private let bilateralPSO: MTLComputePipelineState
    private let integratePSO: MTLComputePipelineState
    private let raycastICPPSO: MTLComputePipelineState
    private let raycastLivePSO: MTLComputePipelineState

    private let sdfBuffer: MTLBuffer
    private let weightBuffer: MTLBuffer
    private var rawDepthBuffer: MTLBuffer?
    private var filtDepthBuffer: MTLBuffer?
    private var depthCap = 0

    private var rayLUTXBuffer: MTLBuffer?
    private var rayLUTYBuffer: MTLBuffer?
    private var rayLUTW = 0
    private var rayLUTH = 0

    private var fwdLutBuffer: MTLBuffer?
    private var fwdLutCount = 0

    private var icpRefBuffer: MTLBuffer?
    private var icpRefCap = 0

    private var liveBGRABuffer: MTLBuffer?
    private var liveBGRACap = 0

    private var origin = SIMD3<Float>()
    private var initialized = false
    private var minB = SIMD3<Int>(repeating: 224)
    private var maxB = SIMD3<Int>(repeating: 0)

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue(),
              let lib = dev.makeDefaultLibrary(),
              let fnClear = lib.makeFunction(name: "clearTSDF"),
              let fnBilat = lib.makeFunction(name: "bilateralFilterDepth"),
              let fnInteg = lib.makeFunction(name: "integrateTSDF"),
              let fnRayICP = lib.makeFunction(name: "raycastICP"),
              let fnRayLive = lib.makeFunction(name: "raycastLive"),
              let pClear = try? dev.makeComputePipelineState(function: fnClear),
              let pBilat = try? dev.makeComputePipelineState(function: fnBilat),
              let pInteg = try? dev.makeComputePipelineState(function: fnInteg),
              let pRayICP = try? dev.makeComputePipelineState(function: fnRayICP),
              let pRayLive = try? dev.makeComputePipelineState(function: fnRayLive) else {
            return nil
        }

        let total = n * n * n
        guard let sBuf = dev.makeBuffer(length: total * MemoryLayout<Float>.stride, options: .storageModeShared),
              let wBuf = dev.makeBuffer(length: total * MemoryLayout<UInt8>.stride, options: .storageModeShared) else {
            return nil
        }

        device = dev
        cmdQueue = q
        clearPSO = pClear
        bilateralPSO = pBilat
        integratePSO = pInteg
        raycastICPPSO = pRayICP
        raycastLivePSO = pRayLive
        sdfBuffer = sBuf
        weightBuffer = wBuf
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)

        reset()
    }

    func reset() {
        var total = Int32(n * n * n)
        if let cb = cmdQueue.makeCommandBuffer(),
           let enc = cb.makeComputeCommandEncoder() {
            enc.setComputePipelineState(clearPSO)
            enc.setBuffer(sdfBuffer, offset: 0, index: 0)
            enc.setBuffer(weightBuffer, offset: 0, index: 1)
            enc.setBytes(&total, length: MemoryLayout<Int32>.stride, index: 2)
            let tg = MTLSize(width: min(256, clearPSO.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
            let grid = MTLSize(width: Int(total), height: 1, depth: 1)
            enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        } else {
            let sPtr = sdfBuffer.contents().assumingMemoryBound(to: Float.self)
            let wPtr = weightBuffer.contents().assumingMemoryBound(to: UInt8.self)
            for i in 0..<Int(total) {
                sPtr[i] = 1.0
                wPtr[i] = 0
            }
        }
        origin = SIMD3<Float>()
        initialized = false
        minB = SIMD3<Int>(repeating: n)
        maxB = SIMD3<Int>(repeating: 0)
    }

    func uploadRayLUT(x: [Float], y: [Float], w: Int, h: Int) {
        let count = w * h
        guard x.count == count, y.count == count, count > 0 else { return }
        let bytes = count * MemoryLayout<Float>.stride
        if rayLUTW != w || rayLUTH != h || rayLUTXBuffer == nil {
            rayLUTXBuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            rayLUTYBuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            rayLUTW = w
            rayLUTH = h
        }
        if let bx = rayLUTXBuffer, let by = rayLUTYBuffer {
            _ = x.withUnsafeBytes { memcpy(bx.contents(), $0.baseAddress!, bytes) }
            _ = y.withUnsafeBytes { memcpy(by.contents(), $0.baseAddress!, bytes) }
        }
    }

    func filterDepth(base: UnsafeMutableRawPointer, w: Int, h: Int, bytesPerRow: Int,
                     lo: Float, hi: Float) -> UnsafePointer<Float>? {
        let count = w * h
        guard count > 0 else { return nil }
        if depthCap < count || rawDepthBuffer == nil || filtDepthBuffer == nil {
            let bytes = count * MemoryLayout<Float>.stride
            rawDepthBuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            filtDepthBuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            depthCap = count
        }
        guard let rawBuf = rawDepthBuffer, let filtBuf = filtDepthBuffer else { return nil }

        let dst = rawBuf.contents().assumingMemoryBound(to: Float.self)
        let copyBytes = w * MemoryLayout<Float32>.stride
        if bytesPerRow == copyBytes {
            memcpy(dst, base, count * MemoryLayout<Float32>.stride)
        } else {
            for y in 0..<h {
                memcpy(dst.advanced(by: y * w), base.advanced(by: y * bytesPerRow), copyBytes)
            }
        }

        var params = BilateralParamsGPU(width: Int32(w), height: Int32(h), lo: lo, hi: hi)
        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            return UnsafePointer(dst)
        }
        enc.setComputePipelineState(bilateralPSO)
        enc.setBuffer(rawBuf, offset: 0, index: 0)
        enc.setBuffer(filtBuf, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<BilateralParamsGPU>.stride, index: 2)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: w, height: h, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        return UnsafePointer(filtBuf.contents().assumingMemoryBound(to: Float.self))
    }

    func integrate(samples: [Sample], pose: simd_float4x4,
                   w: Int, h: Int, cal: AVCameraCalibrationData,
                   lo: Float, hi: Float) {
        guard !samples.isEmpty,
              let filtBuf = filtDepthBuffer,
              let lutXBuf = rayLUTXBuffer,
              let lutYBuf = rayLUTYBuffer else { return }

        let invVoxel = 1.0 / voxelSize
        if !initialized {
            var sum = SIMD3<Float>()
            for s in samples {
                let p4 = pose * SIMD4(s.p, 1)
                sum += SIMD3(p4.x, p4.y, p4.z)
            }
            let center = sum / Float(samples.count)
            origin = center - SIMD3<Float>(repeating: Float(n) * voxelSize * 0.5)
            initialized = true
        }

        for j in stride(from: 0, to: samples.count, by: 2) {
            let p4 = pose * SIMD4(samples[j].p, 1)
            let gx = Int(floor((p4.x - origin.x) * invVoxel))
            let gy = Int(floor((p4.y - origin.y) * invVoxel))
            let gz = Int(floor((p4.z - origin.z) * invVoxel))
            if gx < minB.x { minB.x = max(0, gx - 6) }
            if gy < minB.y { minB.y = max(0, gy - 6) }
            if gz < minB.z { minB.z = max(0, gz - 6) }
            if gx > maxB.x { maxB.x = min(n - 1, gx + 6) }
            if gy > maxB.y { maxB.y = min(n - 1, gy + 6) }
            if gz > maxB.z { maxB.z = min(n - 1, gz + 6) }
        }
        minB.x = max(0, minB.x); minB.y = max(0, minB.y); minB.z = max(0, minB.z)
        maxB.x = min(n - 1, maxB.x); maxB.y = min(n - 1, maxB.y); maxB.z = min(n - 1, maxB.z)

        if fwdLutBuffer == nil, let fwdData = cal.lensDistortionLookupTable {
            let floats: [Float] = fwdData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            if !floats.isEmpty,
               let buf = device.makeBuffer(length: floats.count * MemoryLayout<Float>.stride, options: .storageModeShared) {
                _ = floats.withUnsafeBytes { memcpy(buf.contents(), $0.baseAddress!, floats.count * MemoryLayout<Float>.stride) }
                fwdLutBuffer = buf
                fwdLutCount = floats.count
            }
        }
        if fwdLutBuffer == nil {
            fwdLutBuffer = device.makeBuffer(length: MemoryLayout<Float>.stride, options: .storageModeShared)
            fwdLutCount = 0
        }
        guard let fLutBuf = fwdLutBuffer else { return }

        let k = cal.intrinsicMatrix
        let refW = Float(cal.intrinsicMatrixReferenceDimensions.width)
        let refH = Float(cal.intrinsicMatrixReferenceDimensions.height)
        guard refW > 0, refH > 0 else { return }

        let distCenter = SIMD2<Float>(Float(cal.lensDistortionCenter.x), Float(cal.lensDistortionCenter.y))
        let dxMax = max(distCenter.x, refW - distCenter.x)
        let dyMax = max(distCenter.y, refH - distCenter.y)
        let maxRadius = sqrt(dxMax * dxMax + dyMax * dyMax)

        var params = IntegrateParamsGPU(
            toCam: pose.inverse,
            originAndVoxel: SIMD4(origin.x, origin.y, origin.z, voxelSize),
            intrinsics: SIMD4(k[0][0], k[1][1], k[2][0], k[2][1]),
            refAndDistCenter: SIMD4(refW, refH, distCenter.x, distCenter.y),
            limits: SIMD4(lo, hi, truncFront, truncBack),
            scaleAndRadius: SIMD4(Float(w) / refW, Float(h) / refH, maxRadius, 0),
            n: Int32(n),
            width: Int32(w),
            height: Int32(h),
            lutCount: Int32(fwdLutCount)
        )

        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(integratePSO)
        enc.setBuffer(sdfBuffer, offset: 0, index: 0)
        enc.setBuffer(weightBuffer, offset: 0, index: 1)
        enc.setBuffer(filtBuf, offset: 0, index: 2)
        enc.setBuffer(lutXBuf, offset: 0, index: 3)
        enc.setBuffer(lutYBuf, offset: 0, index: 4)
        enc.setBuffer(fLutBuf, offset: 0, index: 5)
        enc.setBytes(&params, length: MemoryLayout<IntegrateParamsGPU>.stride, index: 6)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: n, height: n, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }

    private func buildRaycastParams(camPose: simd_float4x4,
                                    fx: Float, fy: Float, cx: Float, cy: Float,
                                    outW: Int, outH: Int,
                                    minDepth: Float, maxDepth: Float,
                                    minWeight: Int32, stepScale: Int32,
                                    useRayLUT: Int32) -> RaycastParamsGPU {
        let boxMin = origin + SIMD3<Float>(Float(max(1, minB.x)), Float(max(1, minB.y)), Float(max(1, minB.z))) * voxelSize
        let boxMax = origin + SIMD3<Float>(Float(min(n - 2, maxB.x)), Float(min(n - 2, maxB.y)), Float(min(n - 2, maxB.z))) * voxelSize
        return RaycastParamsGPU(
            camPose: camPose,
            originAndVoxel: SIMD4(origin.x, origin.y, origin.z, voxelSize),
            boxMinAndTrunc: SIMD4(boxMin.x, boxMin.y, boxMin.z, truncFront),
            boxMaxAndMinW: SIMD4(boxMax.x, boxMax.y, boxMax.z, minDepth),
            intrinsics: SIMD4(fx, fy, cx, cy),
            depthAndScale: SIMD4(maxDepth, voxelSize * 0.8, voxelSize * 2.0, 0),
            n: Int32(n),
            outW: Int32(outW),
            outH: Int32(outH),
            useRayLUT: useRayLUT,
            lutW: Int32(rayLUTW),
            lutH: Int32(rayLUTH),
            minWeight: minWeight,
            stepScale: stepScale
        )
    }

    @discardableResult
    func raycastForICP(camPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float,
                       gw: Int, gh: Int,
                       minDepth: Float, maxDepth: Float,
                       outRef: inout [Sample?]) -> Int {
        let total = gw * gh
        if outRef.count != total {
            outRef = [Sample?](repeating: nil, count: total)
        } else {
            for i in 0..<total { outRef[i] = nil }
        }
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z, total > 0 else { return 0 }

        if icpRefCap < total || icpRefBuffer == nil {
            icpRefBuffer = device.makeBuffer(length: total * MemoryLayout<GPUSample>.stride, options: .storageModeShared)
            icpRefCap = total
        }
        guard let refBuf = icpRefBuffer else { return 0 }

        var params = buildRaycastParams(
            camPose: camPose, fx: fx, fy: fy, cx: cx, cy: cy,
            outW: gw, outH: gh, minDepth: minDepth, maxDepth: maxDepth,
            minWeight: 4, stepScale: 4, useRayLUT: 0
        )

        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return 0 }
        enc.setComputePipelineState(raycastICPPSO)
        enc.setBuffer(sdfBuffer, offset: 0, index: 0)
        enc.setBuffer(weightBuffer, offset: 0, index: 1)
        enc.setBuffer(refBuf, offset: 0, index: 2)
        enc.setBytes(&params, length: MemoryLayout<RaycastParamsGPU>.stride, index: 3)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: gw, height: gh, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let ptr = refBuf.contents().assumingMemoryBound(to: GPUSample.self)
        var hits = 0
        for i in 0..<total {
            let s = ptr[i]
            if s.pAndValid.w > 0.5 {
                outRef[i] = Sample(
                    p: SIMD3<Float>(s.pAndValid.x, s.pAndValid.y, s.pAndValid.z),
                    n: SIMD3<Float>(s.nAndPad.x, s.nAndPad.y, s.nAndPad.z)
                )
                hits += 1
            }
        }
        return hits
    }

    func renderLiveWaxImage(camPose: simd_float4x4,
                            fx: Float, fy: Float, cx: Float, cy: Float,
                            w: Int, h: Int,
                            minDepth: Float, maxDepth: Float) -> UIImage? {
        guard initialized, minB.x < maxB.x, minB.y < maxB.y, minB.z < maxB.z else { return nil }
        let outW = w / 2
        let outH = h / 2
        let total = outW * outH
        guard total > 0 else { return nil }

        let bytes = total * 4
        if liveBGRACap < total || liveBGRABuffer == nil {
            liveBGRABuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            liveBGRACap = total
        }
        guard let outBuf = liveBGRABuffer else { return nil }

        let hasLUT = (rayLUTW == w && rayLUTH == h && rayLUTXBuffer != nil && rayLUTYBuffer != nil)
        let lutX = rayLUTXBuffer ?? sdfBuffer
        let lutY = rayLUTYBuffer ?? sdfBuffer

        var params = buildRaycastParams(
            camPose: camPose, fx: fx, fy: fy, cx: cx, cy: cy,
            outW: outW, outH: outH, minDepth: minDepth, maxDepth: maxDepth,
            minWeight: 12, stepScale: 2, useRayLUT: hasLUT ? 1 : 0
        )

        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(raycastLivePSO)
        enc.setBuffer(sdfBuffer, offset: 0, index: 0)
        enc.setBuffer(weightBuffer, offset: 0, index: 1)
        enc.setBuffer(lutX, offset: 0, index: 2)
        enc.setBuffer(lutY, offset: 0, index: 3)
        enc.setBuffer(outBuf, offset: 0, index: 4)
        enc.setBytes(&params, length: MemoryLayout<RaycastParamsGPU>.stride, index: 5)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: outW, height: outH, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let imgData = Data(bytes: outBuf.contents(), count: bytes)
        guard let provider = CGDataProvider(data: imgData as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let cgImg = CGImage(
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: outW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }
        return UIImage(cgImage: cgImg)
    }

    func makeFinalSnapshot() -> TSDFSnapshot? {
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

        let sS = sdfBuffer.contents().assumingMemoryBound(to: Float.self)
        let sW = weightBuffer.contents().assumingMemoryBound(to: UInt8.self)

        subSdf.withUnsafeMutableBufferPointer { dstSdf in
            subWeight.withUnsafeMutableBufferPointer { dstWeight in
                guard let dS = dstSdf.baseAddress, let dW = dstWeight.baseAddress else { return }
                for z in z0..<z1 {
                    let dzBase = (z - z0) * sy
                    let szBase = z * n
                    for y in y0..<y1 {
                        let dBase = (dzBase + (y - y0)) * sx
                        let sBase = (szBase + y) * n + x0
                        dS.advanced(by: dBase).update(from: sS.advanced(by: sBase), count: sx)
                        dW.advanced(by: dBase).update(from: sW.advanced(by: sBase), count: sx)
                    }
                }
            }
        }

        return TSDFSnapshot(
            voxelSize: voxelSize,
            origin: origin + SIMD3<Float>(Float(x0), Float(y0), Float(z0)) * voxelSize,
            sx: sx, sy: sy, sz: sz,
            sdf: subSdf,
            weight: subWeight
        )
    }
}
