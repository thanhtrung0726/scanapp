import Foundation
import simd

struct MergeGuide {
    let seed: simd_float4x4
    let halves: Bool
    var source: [SIMD3<Float>] = []
    var target: [SIMD3<Float>] = []

    private func point(_ pose: simd_float4x4, _ p: SIMD3<Float>) -> SIMD3<Float> {
        let q = pose * SIMD4<Float>(p, 1)
        return SIMD3(q.x, q.y, q.z)
    }

    func errorMM(_ pose: simd_float4x4) -> Float? {
        guard !source.isEmpty, source.count == target.count else { return nil }
        var sum: Float = 0
        for i in source.indices { sum += simd_length_squared(point(pose, source[i]) - target[i]) }
        return sqrt(sum / Float(source.count)) * 1000
    }

    func accepts(_ pose: simd_float4x4) -> Bool {
        let trace = simd_dot(seed.columns.0, pose.columns.0) + simd_dot(seed.columns.1, pose.columns.1)
                  + simd_dot(seed.columns.2, pose.columns.2)
        let angle: Float = source.isEmpty ? 0.070 : 0.052
        guard trace >= 1 + 2 * cos(angle), source.count == target.count else { return false }
        if source.isEmpty { return simd_distance(seed.columns.3, pose.columns.3) <= 0.025 }
        guard let initial = errorMM(seed), let current = errorMM(pose),
              initial <= 4, current <= initial + 0.55 else { return false }
        for i in source.indices {
            let a = point(seed, source[i])
            let b = point(pose, source[i])
            guard simd_distance(a,b) <= 0.002, simd_distance(b,target[i]) <= simd_distance(a,target[i]) + 0.0009 else { return false }
        }
        return true
    }

    // Point-to-point residuals of the original, ordered user picks. The weight is
    // relative to the sample count so a dense cylindrical wall cannot drown them out.
    func constrain(_ matrix: inout [Double], pose: simd_float4x4, center: SIMD3<Float>, count: Int) {
        guard !source.isEmpty, source.count == target.count else { return }
        let weight = 0.65 * Double(count) / Double(source.count)
        for i in source.indices {
            let p = point(pose, source[i])
            let delta = p - target[i]
            for k in 0..<3 {
                var axis = SIMD3<Float>.zero
                axis[k] = 1
                let r = simd_cross(p - center, axis)
                let row = [r.x,r.y,r.z,axis.x,axis.y,axis.z].map { Double($0) }
                for a in 0..<6 {
                    let v = row[a] * weight
                    for b in a..<6 { matrix[a*7+b] += v * row[b] }
                    matrix[a*7+6] -= v * Double(delta[k])
                }
            }
        }
    }
}

// Registration for two complementary scans of a shaft. The cylinder supplies an
// axis, not a roll angle. Only non-cylindrical surfaces vote on roll and end order.
enum HalfCylinderMerge {
    typealias Vec = SIMD3<Float>
    private struct Detail {
        let p: Vec
        let n: Vec
    }
    private struct Part {
        let axis: Vec
        let center: Vec
        let radius: Float
        let side: Vec
        let detail: [Detail]
    }

    private static func fit(_ mesh: MeshData) -> Part? {
        let mask = [Bool](repeating: true, count: mesh.vertices.count)
        let sample = CADPrimitiveFitter.extractSamples(mesh: mesh, mask: mask, maxSamples: 3200)
        let points = sample.pts, normals = sample.norms
        guard points.count >= 100 else { return nil }
        // Two surface normals define a candidate axis and signed radius. Exclude
        // the head from the least-squares cylinder fit or it will tilt that axis.
        var state: UInt64 = 19813
        func next() -> Int {
            state = state &* 6364136223846793005 &+ 1
            return Int((state >> 32) % UInt64(points.count))
        }
        var best: [Int] = []
        for _ in 0..<120 {
            let i = next(), j = next()
            let cr = simd_cross(normals[i], normals[j])
            guard simd_length(cr) > 0.35 else { continue }
            let axis = simd_normalize(cr)
            let dn = normals[i] - normals[j]
            let r = simd_dot(points[i] - points[j], dn) / simd_length_squared(dn)
            guard abs(r) > 0.003 && abs(r) < 0.5 else { continue }
            let origin = points[i] - normals[i] * r
            var hits: [Int] = []
            for k in points.indices {
                let d = points[k] - origin
                let v = d - axis * simd_dot(d,axis)
                let length = simd_length(v)
                if abs(length - abs(r)) < 0.0025 && abs(simd_dot(v, normals[k])) > 0.88 * length {
                    hits.append(k)
                }
            }
            if hits.count > best.count { best = hits }
        }
        guard best.count >= max(80, points.count / 3) else { return nil }
        let body = MeshData(vertices: best.map { points[$0] }, normals: best.map { normals[$0] })
        guard let model = CADPrimitiveFitter.fitCylinder(mesh: body, mask: Array(repeating: true, count: best.count)),
              model.rmsMM < 2.5, model.radius1 > 0.003 else { return nil }
        let axis = model.axis
        var heights: [Float] = []
        var side = Vec.zero
        var other: [Detail] = []
        for i in points.indices {
            let d = points[i] - model.origin
            let z = simd_dot(d, axis)
            let radial = d - axis * z
            let length = simd_length(radial)
            let deviation = abs(length - model.radius1)
            if deviation < 0.0025 && abs(simd_dot(radial, normals[i])) > 0.85 * length {
                heights.append(z)
                side += radial / max(0.0001, length)
            } else if deviation > 0.003 {
                other.append(Detail(p: points[i], n: normals[i]))
            }
        }
        guard heights.count >= 80, other.count >= 20, simd_length(side) > 0.1 * Float(heights.count) else { return nil }
        heights.sort()
        let trim = heights.count / 50
        let mid = (heights[trim] + heights[heights.count - 1 - trim]) * 0.5
        return Part(axis: axis, center: model.origin + axis * mid, radius: model.radius1,
                    side: simd_normalize(side), detail: other)
    }

    private struct Index {
        let points: [Detail]
        var cells: [SIMD3<Int32>: [Int]] = [:]
        static func key(_ p: Vec) -> SIMD3<Int32> {
            SIMD3<Int32>(Int32(floor(p.x * 200)), Int32(floor(p.y * 200)), Int32(floor(p.z * 200)))
        }
        init(_ samples: [Detail]) {
            points = samples
            for i in samples.indices { cells[Self.key(samples[i].p), default: []].append(i) }
        }
        func score(_ pose: simd_float4x4, from samples: [Detail]) -> Float {
            var total: Float = 0
            let n = min(380,samples.count)
            for k in 0..<n {
                let s = samples[k * samples.count / n]
                let pos = pose * SIMD4<Float>(s.p,1), norm = pose * SIMD4<Float>(s.n,0)
                let q = Vec(pos.x,pos.y,pos.z), normal = Vec(norm.x,norm.y,norm.z)
                let key = Self.key(q)
                var best: Float = 0.005 * 0.005
                for z in Int32(-1)...1 {
                    for y in Int32(-1)...1 {
                        for x in Int32(-1)...1 {
                            guard let ids = cells[key &+ SIMD3<Int32>(x,y,z)] else { continue }
                            for i in ids where simd_dot(normal, points[i].n) > 0.72 {
                                best = min(best, simd_length_squared(q - points[i].p))
                            }
                        }
                    }
                }
                total += max(0, 1 - best * 40000)
            }
            return total / Float(n)
        }
    }

    static func align(source: MeshData, target: MeshData) -> AlignmentResult? {
        guard let a = fit(source), let b = fit(target),
              abs(a.radius - b.radius) <= max(0.002, b.radius * 0.08) else { return nil }
        let indexA = Index(a.detail), indexB = Index(b.detail)
        let u = simd_float3x3(columns: (a.side, simd_cross(a.axis,a.side), a.axis))
        var choices: [(quality: Float, pose: simd_float4x4)] = []
        for sign: Float in [1,-1] {
            let axis = b.axis * sign
            let side = -b.side
            let v = simd_float3x3(columns: (side, simd_cross(axis,side), axis))
            // Reject putting the visible halves on top of each other.
            for degrees in stride(from: -75, through: 75, by: 5) {
                let angle = Float(degrees) * Float.pi / 180
                let spin = simd_float3x3(simd_quatf(angle: angle, axis: axis))
                let r = spin * v * u.transpose
                for shift: Float in [-0.004, 0, 0.004] {
                    let t = b.center + axis * shift - r * a.center
                    let pose = simd_float4x4(columns: (SIMD4(r.columns.0,0), SIMD4(r.columns.1,0),
                                                      SIMD4(r.columns.2,0), SIMD4(t,1)))
                    let ab = indexB.score(pose, from: a.detail)
                    guard ab > 0.05 else { continue }
                    let ba = indexA.score(pose.inverse, from: b.detail)
                    let score = 2 * ab * ba / max(0.001, ab + ba)
                    choices.append((score, pose))
                }
            }
        }
        guard let winner = choices.max(by: { $0.quality < $1.quality }), winner.quality > 0.12 else { return nil }
        for alt in choices where alt.quality >= winner.quality * 0.93 {
            let rel = alt.pose * winner.pose.inverse
            let trace = rel.columns.0.x + rel.columns.1.y + rel.columns.2.z
            if trace < 1 + 2 * cos(Float.pi / 9) { return nil }
        }
        let guide = MergeGuide(seed: winner.pose, halves: true)
        guard let result = MeshAlignEngine.alignPicked(source: source, target: target, guide: guide),
              result.usable, result.inlierRatio < 0.80 else { return nil }
        return result
    }
}
