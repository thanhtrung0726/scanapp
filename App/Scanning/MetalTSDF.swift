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
    var roiX0: Int32
    var roiX1: Int32
    var roiY0: Int32
    var roiY1: Int32
    var protectEdges: Int32 = 1
}

private struct IntegrateSparseParamsGPU {
    var toCam: simd_float4x4
    var intrinsics: SIMD4<Float>
    var refAndDistCenter: SIMD4<Float>
    var limits: SIMD4<Float>
    var scaleAndRadius: SIMD4<Float>
    var width: Int32
    var height: Int32
    var lutCount: Int32
    var visibleCount: Int32
    var roiX0: Int32
    var roiX1: Int32
    var roiY0: Int32
    var roiY1: Int32
    var protectEdges: Int32 = 1
}

private struct RaycastSparseParamsGPU {
    var camPose: simd_float4x4
    var boxMinAndVoxel: SIMD4<Float>
    var boxMaxAndTrunc: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var depthAndStep: SIMD4<Float>
    var outW: Int32
    var outH: Int32
    var useRayLUT: Int32
    var lutW: Int32
    var lutH: Int32
    var minWeight: Int32
    var stepScale: Int32
    var coverage: Int32 = 0
    var roiOutX0: Int32
    var roiOutX1: Int32
    var roiOutY0: Int32
    var roiOutY1: Int32
}

private struct GPUSample {
    var pAndValid: SIMD4<Float>
    var nAndPad: SIMD4<Float>
}

final class MetalTSDFEngine {
    static let hashBuckets = 262144
    static let hashMask = 262143
    static let blockSize = 8
    static let voxelsPerBlock = 512
    static let maxBlocks = 81920

    var showCoverage = false
    var protectEdges = true
    private(set) var voxelSize: Float = 0.0010
    private(set) var truncFront: Float = 0.0045
    private(set) var truncBack: Float = 0.0024
    private(set) var allocatedBlockCount: Int = 0

    private let device: MTLDevice
    private let cmdQueue: MTLCommandQueue
    private let clearHashPSO: MTLComputePipelineState
    private let bilateralPSO: MTLComputePipelineState
    private let integratePSO: MTLComputePipelineState
    private let raycastICPPSO: MTLComputePipelineState
    private let raycastLivePSO: MTLComputePipelineState

    private let hashTableBuffer: MTLBuffer
    private let blockCoordsBuffer: MTLBuffer
    private let sdfPoolBuffer: MTLBuffer
    private let weightPoolBuffer: MTLBuffer
    private let visibleBlocksBuffer: MTLBuffer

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

    private var worldBoxMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    private var worldBoxMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
    private var frameTouchStamp = [UInt32](repeating: 0, count: MetalTSDFEngine.maxBlocks)
    private var currentStamp: UInt32 = 0

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue(),
              let lib = dev.makeDefaultLibrary(),
              let fnClear = lib.makeFunction(name: "clearHashTable"),
              let fnBilat = lib.makeFunction(name: "bilateralFilterDepth"),
              let fnInteg = lib.makeFunction(name: "integrateSparseTSDF"),
              let fnRayICP = lib.makeFunction(name: "raycastSparseICP"),
              let fnRayLive = lib.makeFunction(name: "raycastSparseLive"),
              let pClear = try? dev.makeComputePipelineState(function: fnClear),
              let pBilat = try? dev.makeComputePipelineState(function: fnBilat),
              let pInteg = try? dev.makeComputePipelineState(function: fnInteg),
              let pRayICP = try? dev.makeComputePipelineState(function: fnRayICP),
              let pRayLive = try? dev.makeComputePipelineState(function: fnRayLive) else {
            return nil
        }

        let totalVoxels = Self.maxBlocks * Self.voxelsPerBlock
        guard let hBuf = dev.makeBuffer(length: Self.hashBuckets * MemoryLayout<SIMD4<Int32>>.stride, options: .storageModeShared),
              let cBuf = dev.makeBuffer(length: Self.maxBlocks * MemoryLayout<SIMD4<Int32>>.stride, options: .storageModeShared),
              let sBuf = dev.makeBuffer(length: totalVoxels * MemoryLayout<Int16>.stride, options: .storageModeShared),
              let wBuf = dev.makeBuffer(length: totalVoxels * MemoryLayout<UInt8>.stride, options: .storageModeShared),
              let vBuf = dev.makeBuffer(length: Self.maxBlocks * MemoryLayout<Int32>.stride, options: .storageModeShared) else {
            return nil
        }

        device = dev
        cmdQueue = q
        clearHashPSO = pClear
        bilateralPSO = pBilat
        integratePSO = pInteg
        raycastICPPSO = pRayICP
        raycastLivePSO = pRayLive
        hashTableBuffer = hBuf
        blockCoordsBuffer = cBuf
        sdfPoolBuffer = sBuf
        weightPoolBuffer = wBuf
        visibleBlocksBuffer = vBuf

        reset()
    }

    func configure(voxelSize: Float, truncFront: Float, truncBack: Float) {
        self.voxelSize = voxelSize
        self.truncFront = truncFront
        self.truncBack = truncBack
        reset()
    }

    func reset() {
        var total = Int32(Self.hashBuckets)
        if let cb = cmdQueue.makeCommandBuffer(),
           let enc = cb.makeComputeCommandEncoder() {
            enc.setComputePipelineState(clearHashPSO)
            enc.setBuffer(hashTableBuffer, offset: 0, index: 0)
            enc.setBytes(&total, length: MemoryLayout<Int32>.stride, index: 1)
            let tg = MTLSize(width: min(256, clearHashPSO.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
            let grid = MTLSize(width: Int(total), height: 1, depth: 1)
            enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        } else {
            let hPtr = hashTableBuffer.contents().assumingMemoryBound(to: SIMD4<Int32>.self)
            for i in 0..<Self.hashBuckets {
                hPtr[i] = SIMD4<Int32>(0, 0, 0, -1)
            }
        }
        allocatedBlockCount = 0
        worldBoxMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        worldBoxMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        currentStamp = 0
        frameTouchStamp.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress { memset(base, 0, buf.count * MemoryLayout<UInt32>.stride) }
        }
    }

    @inline(__always)
    static func hashBlock(_ bx: Int32, _ by: Int32, _ bz: Int32) -> Int {
        let h = (UInt32(bitPattern: bx) &* 73856093)
            ^ (UInt32(bitPattern: by) &* 19349663)
            ^ (UInt32(bitPattern: bz) &* 83492791)
        return Int(h & UInt32(hashMask))
    }

    @inline(__always)
    private func allocateOrTouchBlock(bx: Int32, by: Int32, bz: Int32,
                                      hashPtr: UnsafeMutablePointer<SIMD4<Int32>>,
                                      coordsPtr: UnsafeMutablePointer<SIMD4<Int32>>,
                                      sdfPtr: UnsafeMutablePointer<Int16>,
                                      weightPtr: UnsafeMutablePointer<UInt8>,
                                      visibleOut: UnsafeMutablePointer<Int32>,
                                      visibleCount: inout Int) {
        var slot = Self.hashBlock(bx, by, bz)
        for _ in 0..<64 {
            let entry = hashPtr[slot]
            if entry.w < 0 {
                guard allocatedBlockCount < Self.maxBlocks else { return }
                let ptr = allocatedBlockCount
                allocatedBlockCount += 1
                hashPtr[slot] = SIMD4<Int32>(bx, by, bz, Int32(ptr))
                coordsPtr[ptr] = SIMD4<Int32>(bx, by, bz, 0)

                let vBase = ptr * Self.voxelsPerBlock
                memset(weightPtr.advanced(by: vBase), 0, Self.voxelsPerBlock)
                let sBlock = sdfPtr.advanced(by: vBase)
                for i in 0..<Self.voxelsPerBlock { sBlock[i] = 32767 }

                let blockSpan = Float(Self.blockSize) * voxelSize
                let bMin = SIMD3<Float>(Float(bx), Float(by), Float(bz)) * blockSpan
                let bMax = bMin + SIMD3<Float>(repeating: blockSpan)
                worldBoxMin = simd_min(worldBoxMin, bMin)
                worldBoxMax = simd_max(worldBoxMax, bMax)

                frameTouchStamp[ptr] = currentStamp
                visibleOut[visibleCount] = Int32(ptr)
                visibleCount += 1
                return
            }
            if entry.x == bx && entry.y == by && entry.z == bz {
                let ptr = Int(entry.w)
                if frameTouchStamp[ptr] != currentStamp {
                    frameTouchStamp[ptr] = currentStamp
                    visibleOut[visibleCount] = entry.w
                    visibleCount += 1
                }
                return
            }
            slot = (slot + 1) & Self.hashMask
        }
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
                     lo: Float, hi: Float,
                     roiX0: Int, roiX1: Int, roiY0: Int, roiY1: Int) -> UnsafePointer<Float>? {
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

        var params = BilateralParamsGPU(
            width: Int32(w), height: Int32(h), lo: lo, hi: hi,
            roiX0: Int32(roiX0), roiX1: Int32(roiX1), roiY0: Int32(roiY0), roiY1: Int32(roiY1)
        )
        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            return nil
        }
        params.protectEdges = protectEdges ? 1 : 0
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

        guard cb.status == .completed else { return nil }
        return UnsafePointer(filtBuf.contents().assumingMemoryBound(to: Float.self))
    }

    func integrateAndRenderLive(samples: [Sample], pose: simd_float4x4,
                                w: Int, h: Int,
                                cal: AVCameraCalibrationData,
                                lo: Float, hi: Float,
                                minDepth: Float, maxDepth: Float,
                                roiX0: Int, roiX1: Int, roiY0: Int, roiY1: Int,
                                renderLive: Bool = true,
                                liveDownscale: Int = 2,
                                mirrorX: Bool = false) -> UIImage? {
        guard !samples.isEmpty,
              let filtBuf = filtDepthBuffer,
              let lutXBuf = rayLUTXBuffer,
              let lutYBuf = rayLUTYBuffer else { return nil }

        currentStamp &+= 1
        if currentStamp == 0 {
            frameTouchStamp.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress { memset(base, 0, buf.count * MemoryLayout<UInt32>.stride) }
            }
            currentStamp = 1
        }

        let hashPtr = hashTableBuffer.contents().assumingMemoryBound(to: SIMD4<Int32>.self)
        let coordsPtr = blockCoordsBuffer.contents().assumingMemoryBound(to: SIMD4<Int32>.self)
        let sdfPtr = sdfPoolBuffer.contents().assumingMemoryBound(to: Int16.self)
        let weightPtr = weightPoolBuffer.contents().assumingMemoryBound(to: UInt8.self)
        let visiblePtr = visibleBlocksBuffer.contents().assumingMemoryBound(to: Int32.self)

        let invBlockSpan = 1.0 / (Float(Self.blockSize) * voxelSize)
        let camPos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let stepD = min(voxelSize * 3.5, truncFront * 0.5)

        var visibleCount = 0
        for j in stride(from: 0, to: samples.count, by: 2) {
            let p4 = pose * SIMD4(samples[j].p, 1.0)
            let pW = SIMD3<Float>(p4.x, p4.y, p4.z)
            let delta = pW - camPos
            let dist = simd_length(delta)
            guard dist > 0.05 else { continue }
            let dir = delta / dist

            var d = -truncFront
            while d <= truncBack + 1e-5 {
                let pt = pW + dir * d
                let bx = Int32(floor(pt.x * invBlockSpan))
                let by = Int32(floor(pt.y * invBlockSpan))
                let bz = Int32(floor(pt.z * invBlockSpan))
                allocateOrTouchBlock(
                    bx: bx, by: by, bz: bz,
                    hashPtr: hashPtr, coordsPtr: coordsPtr,
                    sdfPtr: sdfPtr, weightPtr: weightPtr,
                    visibleOut: visiblePtr, visibleCount: &visibleCount
                )
                d += stepD
            }
        }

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
        guard let fLutBuf = fwdLutBuffer else { return nil }

        let k = cal.intrinsicMatrix
        let refW = Float(cal.intrinsicMatrixReferenceDimensions.width)
        let refH = Float(cal.intrinsicMatrixReferenceDimensions.height)
        guard refW > 0, refH > 0 else { return nil }

        let distCenter = SIMD2<Float>(Float(cal.lensDistortionCenter.x), Float(cal.lensDistortionCenter.y))
        let dxMax = max(distCenter.x, refW - distCenter.x)
        let dyMax = max(distCenter.y, refH - distCenter.y)
        let maxRadius = sqrt(dxMax * dxMax + dyMax * dyMax)

        let ds = max(2, liveDownscale)
        let outW = max(1, w / ds)
        let outH = max(1, h / ds)
        let outTotal = outW * outH
        let bytes = outTotal * 4
        if liveBGRACap < outTotal || liveBGRABuffer == nil {
            liveBGRABuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            liveBGRACap = outTotal
        }
        guard let outBuf = liveBGRABuffer else { return nil }

        guard let cb = cmdQueue.makeCommandBuffer() else { return nil }

        if visibleCount > 0, let encInt = cb.makeComputeCommandEncoder() {
            let fxRefSigned: Float = mirrorX ? -k[0][0] : k[0][0]
            var iParams = IntegrateSparseParamsGPU(
                toCam: pose.inverse,
                intrinsics: SIMD4(fxRefSigned, k[1][1], k[2][0], k[2][1]),
                refAndDistCenter: SIMD4(refW, refH, distCenter.x, distCenter.y),
                limits: SIMD4(lo, hi, truncFront, truncBack),
                scaleAndRadius: SIMD4(Float(w) / refW, Float(h) / refH, maxRadius, voxelSize),
                width: Int32(w),
                height: Int32(h),
                lutCount: Int32(fwdLutCount),
                visibleCount: Int32(visibleCount),
                roiX0: Int32(roiX0), roiX1: Int32(roiX1),
                roiY0: Int32(roiY0), roiY1: Int32(roiY1)
            )
            iParams.protectEdges = protectEdges ? 1 : 0
            encInt.setComputePipelineState(integratePSO)
            encInt.setBuffer(sdfPoolBuffer, offset: 0, index: 0)
            encInt.setBuffer(weightPoolBuffer, offset: 0, index: 1)
            encInt.setBuffer(blockCoordsBuffer, offset: 0, index: 2)
            encInt.setBuffer(visibleBlocksBuffer, offset: 0, index: 3)
            encInt.setBuffer(filtBuf, offset: 0, index: 4)
            encInt.setBuffer(lutXBuf, offset: 0, index: 5)
            encInt.setBuffer(lutYBuf, offset: 0, index: 6)
            encInt.setBuffer(fLutBuf, offset: 0, index: 7)
            encInt.setBytes(&iParams, length: MemoryLayout<IntegrateSparseParamsGPU>.stride, index: 8)
            let tgWidth = min(64, integratePSO.maxTotalThreadsPerThreadgroup)
            let tg = MTLSize(width: tgWidth, height: 1, depth: 1)
            let grid = MTLSize(width: visibleCount * Self.voxelsPerBlock, height: 1, depth: 1)
            encInt.dispatchThreads(grid, threadsPerThreadgroup: tg)
            encInt.endEncoding()
        }

        let canRaycast = renderLive && allocatedBlockCount > 0 && worldBoxMin.x < worldBoxMax.x && outTotal > 0
        if canRaycast, let encRay = cb.makeComputeCommandEncoder() {
            let hasLUT = (rayLUTW == w && rayLUTH == h)
            let sx = Float(w) / refW
            let sy = Float(h) / refH
            let fxLiveSigned: Float = (mirrorX ? -Float(k[0][0]) : Float(k[0][0])) * sx
            var rParams = buildRaycastParams(
                camPose: pose,
                fx: fxLiveSigned, fy: Float(k[1][1]) * sy,
                cx: Float(k[2][0]) * sx, cy: Float(k[2][1]) * sy,
                outW: outW, outH: outH,
                minDepth: minDepth, maxDepth: maxDepth,
                minWeight: 12, stepScale: ds,
                useRayLUT: hasLUT ? 1 : 0,
                roiOutX0: max(0, roiX0 / ds - 1),
                roiOutX1: min(outW - 1, roiX1 / ds + 1),
                roiOutY0: max(0, roiY0 / ds - 1),
                roiOutY1: min(outH - 1, roiY1 / ds + 1)
            )
            rParams.coverage = showCoverage ? 1 : 0
            encRay.setBuffer(filtBuf, offset: 0, index: 7)
            encRay.setComputePipelineState(raycastLivePSO)
            encRay.setBuffer(hashTableBuffer, offset: 0, index: 0)
            encRay.setBuffer(sdfPoolBuffer, offset: 0, index: 1)
            encRay.setBuffer(weightPoolBuffer, offset: 0, index: 2)
            encRay.setBuffer(lutXBuf, offset: 0, index: 3)
            encRay.setBuffer(lutYBuf, offset: 0, index: 4)
            encRay.setBuffer(outBuf, offset: 0, index: 5)
            encRay.setBytes(&rParams, length: MemoryLayout<RaycastSparseParamsGPU>.stride, index: 6)
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            let grid = MTLSize(width: outW, height: outH, depth: 1)
            encRay.dispatchThreads(grid, threadsPerThreadgroup: tg)
            encRay.endEncoding()
        }

        cb.commit()
        cb.waitUntilCompleted()

        guard canRaycast else { return nil }
        return buildBGRAImage(from: outBuf, outW: outW, outH: outH, bytes: bytes)
    }

    private func buildRaycastParams(camPose: simd_float4x4,
                                    fx: Float, fy: Float, cx: Float, cy: Float,
                                    outW: Int, outH: Int,
                                    minDepth: Float, maxDepth: Float,
                                    minWeight: Int32, stepScale: Int,
                                    useRayLUT: Int32,
                                    roiOutX0: Int, roiOutX1: Int,
                                    roiOutY0: Int, roiOutY1: Int) -> RaycastSparseParamsGPU {
        RaycastSparseParamsGPU(
            camPose: camPose,
            boxMinAndVoxel: SIMD4(worldBoxMin.x, worldBoxMin.y, worldBoxMin.z, voxelSize),
            boxMaxAndTrunc: SIMD4(worldBoxMax.x, worldBoxMax.y, worldBoxMax.z, truncFront),
            intrinsics: SIMD4(fx, fy, cx, cy),
            depthAndStep: SIMD4(minDepth, maxDepth, voxelSize * 0.75, voxelSize * 4.0),
            outW: Int32(outW),
            outH: Int32(outH),
            useRayLUT: useRayLUT,
            lutW: Int32(rayLUTW),
            lutH: Int32(rayLUTH),
            minWeight: minWeight,
            stepScale: Int32(stepScale),
            roiOutX0: Int32(roiOutX0),
            roiOutX1: Int32(roiOutX1),
            roiOutY0: Int32(roiOutY0),
            roiOutY1: Int32(roiOutY1)
        )
    }

    @discardableResult
    func raycastForICP(camPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float,
                       gw: Int, gh: Int,
                       minDepth: Float, maxDepth: Float,
                       roiX0: Int, roiX1: Int, roiY0: Int, roiY1: Int,
                       outRef: inout [Sample?]) -> Int {
        let total = gw * gh
        if outRef.count != total {
            outRef = [Sample?](repeating: nil, count: total)
        } else {
            for i in 0..<total { outRef[i] = nil }
        }
        guard allocatedBlockCount > 0, worldBoxMin.x < worldBoxMax.x, total > 0 else { return 0 }

        if icpRefCap < total || icpRefBuffer == nil {
            icpRefBuffer = device.makeBuffer(length: total * MemoryLayout<GPUSample>.stride, options: .storageModeShared)
            icpRefCap = total
        }
        guard let refBuf = icpRefBuffer else { return 0 }

        var params = buildRaycastParams(
            camPose: camPose, fx: fx, fy: fy, cx: cx, cy: cy,
            outW: gw, outH: gh, minDepth: minDepth, maxDepth: maxDepth,
            minWeight: 4, stepScale: 4, useRayLUT: 0,
            roiOutX0: max(0, roiX0 / 4 - 2),
            roiOutX1: min(gw - 1, roiX1 / 4 + 2),
            roiOutY0: max(0, roiY0 / 4 - 2),
            roiOutY1: min(gh - 1, roiY1 / 4 + 2)
        )

        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return 0 }
        enc.setComputePipelineState(raycastICPPSO)
        enc.setBuffer(hashTableBuffer, offset: 0, index: 0)
        enc.setBuffer(sdfPoolBuffer, offset: 0, index: 1)
        enc.setBuffer(weightPoolBuffer, offset: 0, index: 2)
        enc.setBuffer(refBuf, offset: 0, index: 3)
        enc.setBytes(&params, length: MemoryLayout<RaycastSparseParamsGPU>.stride, index: 4)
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
                            minDepth: Float, maxDepth: Float,
                            roiX0: Int, roiX1: Int, roiY0: Int, roiY1: Int,
                            liveDownscale: Int = 2) -> UIImage? {
        guard allocatedBlockCount > 0, worldBoxMin.x < worldBoxMax.x else { return nil }
        let ds = max(2, liveDownscale)
        let outW = max(1, w / ds)
        let outH = max(1, h / ds)
        let total = outW * outH
        guard total > 0 else { return nil }

        let bytes = total * 4
        if liveBGRACap < total || liveBGRABuffer == nil {
            liveBGRABuffer = device.makeBuffer(length: bytes, options: .storageModeShared)
            liveBGRACap = total
        }
        guard let outBuf = liveBGRABuffer else { return nil }

        let hasLUT = (rayLUTW == w && rayLUTH == h && rayLUTXBuffer != nil && rayLUTYBuffer != nil)
        let lutX = rayLUTXBuffer ?? hashTableBuffer
        let lutY = rayLUTYBuffer ?? hashTableBuffer

        var params = buildRaycastParams(
            camPose: camPose, fx: fx, fy: fy, cx: cx, cy: cy,
            outW: outW, outH: outH, minDepth: minDepth, maxDepth: maxDepth,
            minWeight: 12, stepScale: ds, useRayLUT: hasLUT ? 1 : 0,
            roiOutX0: max(0, roiX0 / ds - 1),
            roiOutX1: min(outW - 1, roiX1 / ds + 1),
            roiOutY0: max(0, roiY0 / ds - 1),
            roiOutY1: min(outH - 1, roiY1 / ds + 1)
        )

        guard let cb = cmdQueue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return nil }
        guard let filtered = filtDepthBuffer else { return nil }
        params.coverage = showCoverage && hasLUT ? 1 : 0
        enc.setBuffer(filtered, offset: 0, index: 7)
        enc.setComputePipelineState(raycastLivePSO)
        enc.setBuffer(hashTableBuffer, offset: 0, index: 0)
        enc.setBuffer(sdfPoolBuffer, offset: 0, index: 1)
        enc.setBuffer(weightPoolBuffer, offset: 0, index: 2)
        enc.setBuffer(lutX, offset: 0, index: 3)
        enc.setBuffer(lutY, offset: 0, index: 4)
        enc.setBuffer(outBuf, offset: 0, index: 5)
        enc.setBytes(&params, length: MemoryLayout<RaycastSparseParamsGPU>.stride, index: 6)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: outW, height: outH, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        return buildBGRAImage(from: outBuf, outW: outW, outH: outH, bytes: bytes)
    }

    private func buildBGRAImage(from outBuf: MTLBuffer, outW: Int, outH: Int, bytes: Int) -> UIImage? {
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

    func extractFinalMeshDirect(minWeight: UInt8 = 12, smoothPasses: Int = 2) -> MeshData {
        let count = allocatedBlockCount
        guard count > 0 else { return MeshData() }
        let hPtr = UnsafePointer(hashTableBuffer.contents().assumingMemoryBound(to: SIMD4<Int32>.self))
        let cPtr = UnsafePointer(blockCoordsBuffer.contents().assumingMemoryBound(to: SIMD4<Int32>.self))
        let sPtr = UnsafePointer(sdfPoolBuffer.contents().assumingMemoryBound(to: Int16.self))
        let wPtr = UnsafePointer(weightPoolBuffer.contents().assumingMemoryBound(to: UInt8.self))
        return TSDFMesher.extractSparseMesh(
            voxelSize: voxelSize,
            blockCount: count,
            hashPtr: hPtr,
            coordsPtr: cPtr,
            sdfPtr: sPtr,
            weightPtr: wPtr,
            minWeight: minWeight,
            smoothPasses: smoothPasses
        )
    }

    func makeFinalSparseSnapshot() -> SparseTSDFSnapshot? {
        let count = allocatedBlockCount
        guard count > 0 else { return nil }
        let voxelTotal = count * Self.voxelsPerBlock

        var hashCopy = [SIMD4<Int32>](repeating: SIMD4<Int32>(0, 0, 0, -1), count: Self.hashBuckets)
        var coordsCopy = [SIMD4<Int32>](repeating: SIMD4<Int32>(), count: count)
        var sdfCopy = [Int16](repeating: 32767, count: voxelTotal)
        var weightCopy = [UInt8](repeating: 0, count: voxelTotal)

        _ = hashCopy.withUnsafeMutableBytes { memcpy($0.baseAddress!, hashTableBuffer.contents(), Self.hashBuckets * MemoryLayout<SIMD4<Int32>>.stride) }
        _ = coordsCopy.withUnsafeMutableBytes { memcpy($0.baseAddress!, blockCoordsBuffer.contents(), count * MemoryLayout<SIMD4<Int32>>.stride) }
        _ = sdfCopy.withUnsafeMutableBytes { memcpy($0.baseAddress!, sdfPoolBuffer.contents(), voxelTotal * MemoryLayout<Int16>.stride) }
        _ = weightCopy.withUnsafeMutableBytes { memcpy($0.baseAddress!, weightPoolBuffer.contents(), voxelTotal * MemoryLayout<UInt8>.stride) }

        return SparseTSDFSnapshot(
            voxelSize: voxelSize,
            blockCount: count,
            hashTable: hashCopy,
            blockCoords: coordsCopy,
            sdfPool: sdfCopy,
            weightPool: weightCopy
        )
    }
}
