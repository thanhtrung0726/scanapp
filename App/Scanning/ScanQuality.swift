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

// The two printed rings are 15/10 and 10/7 mm (outer/inner diameters).
// An oblique projection preserves the relative radii along each ellipse axis.
struct PrintedRing {
    let major: SIMD2<Float>
    let minor: SIMD2<Float>

    init(aspect: Float, angle: Float) {
        let axis = SIMD2<Float>(cos(angle), sin(angle))
        let stretch = sqrt(aspect)
        major = axis * stretch
        minor = SIMD2(-axis.y, axis.x) / stretch
    }

    func direction(_ x: Float, _ y: Float) -> SIMD2<Float> {
        major * x + minor * y
    }

    static func hasBand(core: Float, band: Float, outside: Float) -> Bool {
        core - band >= 22 && outside - band >= 16
    }

    // Only veto clearly incompatible sizes. Depth and edge blur can bias diameter.
    static func compatible(_ a: Float, _ b: Float) -> Bool {
        let small: ClosedRange<Float> = 0.0055...0.0078
        let large: ClosedRange<Float> = 0.0092...0.012
        return !(small.contains(min(a,b)) && large.contains(max(a,b)))
    }
}

// Owned by the capture queue. Observations can only enable the resume button.
struct MarkerResumeGate {
    static let minimum = 4
    static let maxGap = 0.40
    private(set) var lastTime: Double?
    private(set) var ready = false
    private(set) var elapsed = 0.0
    private var reference: simd_float4x4?
    private var referenceIDs = Set<Int>()
    private var start = 0.0
    private var count = 0

    func fresh(_ now: Double) -> Bool {
        guard let lastTime else { return false }
        return now >= lastTime && now - lastTime <= Self.maxGap
    }

    static func close(_ a: simd_float4x4, _ b: simd_float4x4, meters: Float, radians: Float) -> Bool {
        let trace = simd_dot(a.columns.0, b.columns.0) + simd_dot(a.columns.1, b.columns.1)
                  + simd_dot(a.columns.2, b.columns.2)
        return simd_distance(a.columns.3, b.columns.3) <= meters && trace >= 1 + 2 * cos(radians)
    }

    static func supportedAtLowAngle(_ world: [SIMD3<Float>], pose: simd_float4x4,
                                    predicted: simd_float4x4) -> Bool {
        guard world.count >= 3, let a = world.first,
              let b = world.max(by: { simd_length_squared($0 - a) < simd_length_squared($1 - a) }),
              close(pose, predicted, meters: 0.016, radians: 0.040) else { return false }
        let span = simd_length(b - a)
        guard span >= 0.035 else { return false }
        return world.contains { simd_length(simd_cross(b - a, $0 - a)) >= span * 0.008 }
    }

    static func spread(_ points: [SIMD2<Float>]) -> Bool {
        guard points.count >= minimum, let a = points.first,
              let b = points.max(by: { simd_length_squared($0 - a) < simd_length_squared($1 - a) })
        else { return false }
        let ab = b - a
        let length = simd_length(ab)
        guard length >= 0.10 else { return false }
        return points.contains {
            let ac = $0 - a
            return abs(ab.x * ac.y - ab.y * ac.x) >= 0.035 * length
        }
    }

    func acceptsFirstFrame(_ pose: simd_float4x4, ids: Set<Int>, now: Double) -> Bool {
        guard let reference, ready, fresh(now), ids.count >= Self.minimum else { return false }
        return referenceIDs.intersection(ids).count >= 3 &&
            Self.close(pose, reference, meters: 0.016, radians: 0.055)
    }

    mutating func observe(_ pose: simd_float4x4, ids: Set<Int>, now: Double, resuming: Bool) {
        guard ids.count >= Self.minimum else { self = Self(); return }
        if let reference, fresh(now), referenceIDs.intersection(ids).count >= 3,
           Self.close(pose, reference, meters: 0.009, radians: 0.035) {
            count += 1
        } else {
            self.reference = pose
            referenceIDs = ids
            start = now
            count = 1
        }
        lastTime = now
        elapsed = now - start
        ready = elapsed >= (resuming ? 3.0 : 0.5) && count >= (resuming ? 10 : 4)
    }
}
