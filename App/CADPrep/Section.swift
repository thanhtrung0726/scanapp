import Foundation
import simd

struct PitchCircle {
    let center: SIMD2<Float>
    let radius: Float
    let rms: Float

    // Center the normal equations before solving x² + y² = 2ax + 2by + c.
    static func fit(_ points: [SIMD2<Float>]) -> PitchCircle? {
        guard points.count >= 3 else { return nil }
        let mean = points.reduce(SIMD2<Float>.zero, +) / Float(points.count)
        var xx = 0.0, xy = 0.0, yy = 0.0, bx = 0.0, by = 0.0
        for p in points {
            let x = Double(p.x - mean.x), y = Double(p.y - mean.y)
            let q = (x*x + y*y) * 0.5
            xx += x*x; xy += x*y; yy += y*y
            bx += x*q; by += y*q
        }
        let det = xx*yy - xy*xy
        guard det > 1e-5 * (xx+yy) * (xx+yy) else { return nil }
        let offset = SIMD2(Float((bx*yy-by*xy)/det), Float((by*xx-bx*xy)/det))
        let center = mean + offset
        let distances = points.map { simd_distance($0, center) }
        let r = distances.reduce(0,+) / Float(points.count)
        let variance = distances.reduce(Float.zero) { $0 + ($1-r)*($1-r) } / Float(points.count)
        guard r > 0.001, r.isFinite, variance.isFinite else { return nil }
        return PitchCircle(center: center, radius: r, rms: sqrt(variance))
    }
}

struct ScanSection {
    struct Hole: Identifiable {
        let id: UUID
        let name: String
        let center: SIMD2<Float>
        let radius: Float
    }
    var lines: [SIMD4<Float>] = []
    var holes: [Hole] = []

    static func slice(_ mesh: MeshData, plane: CADPrimitive, offsetMM: Float,
                      features: [CADPrimitive]) -> ScanSection {
        let (u,v,n) = plane.frame
        let origin = plane.origin + n * (offsetMM / 1000)
        func uv(_ p: SIMD3<Float>) -> SIMD2<Float> {
            let d = p - origin
            return SIMD2(simd_dot(d,u), simd_dot(d,v)) * 1000
        }
        var section = ScanSection()
        var shared = Set<SIMD2<Int32>>()
        var hits = [SIMD3<Float>]()
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            hits.removeAll(keepingCapacity: true)
            let a = mesh.indices[k], b = mesh.indices[k+1], c = mesh.indices[k+2]
            let p = mesh.vertices[Int(a)], q = mesh.vertices[Int(b)], r = mesh.vertices[Int(c)]
            let x = simd_dot(p-origin,n), y = simd_dot(q-origin,n), z = simd_dot(r-origin,n)
            let eps: Float = 1e-7
            if min(x,y,z) > eps || max(x,y,z) < -eps { continue }
            // Ignore coplanar faces; the adjoining side faces supply their outline.
            if max(abs(x),abs(y),abs(z)) <= eps { continue }
            func edge(_ i: Int32, _ j: Int32, _ s: SIMD3<Float>, _ t: SIMD3<Float>,
                      _ ds: Float, _ dt: Float) -> Bool {
                if abs(ds) <= eps {
                    if abs(dt) <= eps && !shared.insert(SIMD2(min(i,j), max(i,j))).inserted { return false }
                    hits.append(s)
                } else if abs(dt) > eps && (ds < 0) != (dt < 0) {
                    hits.append(s + (t-s) * (ds/(ds-dt)))
                }
                return true
            }
            guard edge(a,b,p,q,x,y), edge(b,c,q,r,y,z), edge(c,a,r,p,z,x),
                  hits.count == 2 else { continue }
            let first = uv(hits[0]), last = uv(hits[1])
            if simd_distance(first,last) > 0.0001 {
                section.lines.append(SIMD4(first.x,first.y,last.x,last.y))
            }
        }
        for f in features where f.kind == .cylinder && f.radius1 > 0 {
            let axis = f.frame.w, dot = simd_dot(axis,n)
            guard abs(dot) >= 0.9962 else { continue } // within 5 degrees
            let p = f.origin + axis * (simd_dot(origin-f.origin,n) / dot)
            section.holes.append(Hole(id: f.id, name: f.name, center: uv(p), radius: f.radiusMM))
        }
        return section
    }

    func coordinates(selected: Set<UUID>) -> String? {
        let chosen = holes.filter { selected.contains($0.id) }
        guard let fit = PitchCircle.fit(chosen.map(\.center)) else { return nil }
        var csv = "id,x_mm,y_mm,diameter_mm,pcd_x_mm,pcd_y_mm,pcd_mm,radial_error_mm\n"
        for h in chosen {
            let delta = simd_distance(h.center, fit.center) - fit.radius
            csv += "\(h.id),\(h.center.x),\(h.center.y),\(h.radius*2),"
            csv += "\(fit.center.x),\(fit.center.y),\(fit.radius*2),\(delta)\n"
        }
        return csv
    }

    func dxf(selected: Set<UUID>) -> String {
        let picked = holes.filter { selected.contains($0.id) }
        var out = "0\nSECTION\n2\nHEADER\n9\n$INSUNITS\n70\n4\n0\nENDSEC\n0\nSECTION\n2\nENTITIES\n"
        for l in lines {
            out += "0\nLINE\n8\nSECTION_MM\n10\n\(l.x)\n20\n\(l.y)\n30\n0\n11\n\(l.z)\n21\n\(l.w)\n31\n0\n"
        }
        func circle(_ layer: String, _ p: SIMD2<Float>, _ r: Float) {
            out += "0\nCIRCLE\n8\n\(layer)\n10\n\(p.x)\n20\n\(p.y)\n30\n0\n40\n\(r)\n"
        }
        for h in picked { circle("REFERENCE", h.center, h.radius) }
        if let pitch = PitchCircle.fit(picked.map(\.center)) {
            circle("PCD", pitch.center, pitch.radius)
        }
        return out + "0\nENDSEC\n0\nEOF\n"
    }
}
