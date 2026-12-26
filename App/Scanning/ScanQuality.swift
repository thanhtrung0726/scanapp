import Foundation
import simd

enum ScanQuality {
    // Same contiguous depth support as edgeSpan() in TSDFKernels.metal.
    @inline(__always)
    static func span(_ d: UnsafePointer<Float>, _ i: Int, _ step: Int, _ z: Float) -> SIMD2<Int>? {
        let l = d[i-step] > 0 && abs(d[i-step]-z) < 0.0035
        let r = d[i+step] > 0 && abs(d[i+step]-z) < 0.0035
        let ll = l && d[i-2*step] > 0 && abs(d[i-2*step]-z) < 0.005
        let rr = r && d[i+2*step] > 0 && abs(d[i+2*step]-z) < 0.005
        if l && r { return SIMD2(ll ? -2 : -1, rr ? 2 : 1) }
        if ll { return SIMD2(-2,0) }
        if rr { return SIMD2(0,2) }
        return nil
    }

    // Three repeated, uncorrected readings of one physical gauge in mm.
    static func scale(reference: Double, readings: [Double]) -> Float? {
        guard readings.count >= 3, reference.isFinite, (20...1000).contains(reference),
              readings.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let ordered = readings.sorted()
        let median = ordered[ordered.count/2]
        guard ordered.last! - ordered.first! <= median * 0.01 else { return nil }
        let factor = reference / median
        return (0.95...1.05).contains(factor) ? Float(factor) : nil
    }

    static func calibratedDepth(_ input: UnsafeMutableRawPointer, output: UnsafeMutableRawPointer,
                                width: Int, height: Int, row: Int, factor: Float) {
        for y in 0..<height {
            let src = input.advanced(by: y*row).assumingMemoryBound(to: Float.self)
            let dst = output.advanced(by: y*row).assumingMemoryBound(to: Float.self)
            for x in 0..<width { dst[x] = src[x] * factor }
        }
    }
}

// Track the signed sweep of the optical axis around a fixed orbit normal.
// Turning forward then backward, rolling the phone or jumping across a gap
// must not count as a full circuit.
struct ScanOrbit {
    private var start: SIMD3<Float>?
    private var axis: SIMD3<Float>?
    private var last: Float = 0
    private(set) var sweep: Float = 0
    private(set) var closed = false
    private var previous: simd_float4x4?
    private var previousFrame = -100
    var degrees: Int { min(360, Int(abs(sweep) * 180 / Float.pi)) }

    mutating func observe(_ pose: simd_float4x4) -> Bool {
        let c = pose.columns.2
        let d = SIMD3(c.x,c.y,c.z)
        guard let first = start else { start = d; return false }
        if axis == nil {
            let cross = simd_cross(first,d)
            guard simd_length(cross) > 0.5, simd_dot(first,d) > 0 else { return false }
            axis = simd_normalize(cross)
        }
        guard let axis, abs(simd_dot(axis,d)) < 0.65 else { previous = nil; return false }
        let angle = atan2(simd_dot(axis,simd_cross(first,d)),simd_dot(first,d))
        let delta = atan2(sin(angle-last),cos(angle-last))
        last = angle
        if abs(delta) > 0.85 {
            previous = nil
            sweep = angle
            return false
        }
        sweep += delta
        let near = abs(sweep) > 5.9 && simd_dot(first,d) > 0.953
        if !near { previous = nil }
        return near
    }

    mutating func reject() { previous = nil }

    // Compare corrections in the fixed world frame, not successive camera poses.
    mutating func confirm(current: simd_float4x4, fit: simd_float4x4, frame: Int,
                          pivot: SIMD3<Float>, rms: Float, ratio: Float, count: Int,
                          degenerate: Bool) -> simd_float4x4? {
        let correction = fit * current.inverse
        let q = simd_quatf(correction)
        let p = SIMD4<Float>(pivot,1)
        let delta = correction*p - p
        let offset = SIMD3(delta.x,delta.y,delta.z)
        guard !degenerate, rms < 0.0016, ratio >= 0.45, count >= 120,
              simd_length(offset) < 0.006, abs(q.real) > cos(Float.pi/120),
              simd_distance(current.columns.3,fit.columns.3) < 0.018 else {
            previous = nil
            return nil
        }
        let prior = previous, elapsed = frame - previousFrame
        previous = correction
        previousFrame = frame
        guard let prior, elapsed > 0, elapsed <= 5,
              simd_distance(prior*p, correction*p) < 0.002,
              abs(simd_dot(simd_quatf(prior).vector, q.vector)) > cos(Float.pi/360) else { return nil }
        closed = true
        // Damp around the object, not the camera center.
        let fraction: Float = min(0.65, 0.0015 / max(0.00001,simd_length(offset)))
        let rotation = simd_slerp(simd_quatf(ix: 0,iy: 0,iz: 0,r: 1),q,fraction)
        var step = simd_float4x4(rotation)
        step.columns.3 = SIMD4(pivot - rotation.act(pivot) + fraction * offset,1)
        return step * current
    }
}

final class DepthWorkspace {
    private var buffer: UnsafeMutableRawPointer?
    private var capacity = 0
    deinit { buffer?.deallocate() }
    func corrected(_ base: UnsafeMutableRawPointer, width: Int, height: Int, row: Int,
                   factor: Float) -> UnsafeMutableRawPointer {
        guard factor != 1 else { return base }
        let bytes = row * height
        if capacity < bytes {
            buffer?.deallocate()
            buffer = .allocate(byteCount: bytes, alignment: 64)
            capacity = bytes
        }
        let out = buffer!
        ScanQuality.calibratedDepth(base, output: out, width: width, height: height, row: row, factor: factor)
        return out
    }
}
