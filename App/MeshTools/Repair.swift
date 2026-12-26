import Foundation
import simd

enum PatchStyle: String, CaseIterable {
    case plane = "Phẳng", tangent = "Tiếp tuyến", curvature = "Độ cong"
}

struct OpenRim {
    let ids: [Int]
    let center: SIMD3<Float>
    let normal: SIMD3<Float>
    let perimeterMM: Float
    let protect: Bool
    let canFill: Bool
}

enum MeshRepair {
    // A manifold boundary has exactly one outgoing and one incoming edge per vertex.
    // Keep original winding, reject junctions and non-manifold edges.
    static func rims(_ mesh: MeshData) -> [OpenRim] {
        var edges = [SIMD2<Int32>: Int32]()
        var blocked = Set<Int>()
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            for j in 0..<3 {
                let a = mesh.indices[k+j], b = mesh.indices[k+(j+1)%3]
                let key = SIMD2(min(a,b), max(a,b))
                if let first = edges[key] {
                    if first == a || first < 0 {
                        blocked.insert(Int(a)); blocked.insert(Int(b))
                    }
                    edges[key] = -1
                } else { edges[key] = a }
            }
        }
        var next = [Int: Int]()
        var incoming = Set<Int>()
        for (key, first) in edges where first >= 0 {
            let a = Int(first), b = Int(first == key.x ? key.y : key.x)
            if next.updateValue(b, forKey: a) != nil { blocked.insert(a) }
            if !incoming.insert(b).inserted { blocked.insert(b) }
        }
        var result: [OpenRim] = []
        for start in next.keys.sorted() where next[start] != nil {
            var loop = [Int](), v = start
            while !blocked.contains(v), let w = next.removeValue(forKey: v) {
                loop.append(v); v = w
                if v == start { break }
            }
            guard v == start, loop.count >= 3 else { continue }
            let points = loop.map { mesh.vertices[$0] }
            let center = points.reduce(SIMD3<Float>.zero, +) / Float(loop.count)
            var area = SIMD3<Float>.zero, perimeter: Float = 0
            var sectors: [SIMD3<Float>] = []
            for i in points.indices {
                let p = points[i], q = points[(i+1)%loop.count]
                perimeter += simd_distance(p,q)
                let sector = simd_cross(p-center, q-center)
                sectors.append(sector); area += sector
            }
            let magnitude = simd_length(area)
            guard magnitude > 1e-12, perimeter > 0 else { continue }
            let normal = area / magnitude
            let circularity = 2 * Float.pi * magnitude / (perimeter * perimeter)
            // Fan triangulation only works for a simple radial boundary. Never cap a
            // folded loop or a large exterior contour automatically.
            let radial = sectors.allSatisfy { simd_dot($0, normal) > 1e-13 }
            let flat = points.allSatisfy { abs(simd_dot($0-center,normal)) < perimeter * 0.06 }
            let ok = radial && flat && loop.count < 2048
            result.append(OpenRim(ids: loop, center: center, normal: normal,
                                  perimeterMM: perimeter * 1000,
                                  protect: circularity > 0.78 || !ok, canFill: ok))
        }
        return result.sorted { $0.perimeterMM < $1.perimeterMM }
    }

    static func fill(_ mesh: MeshData, rims: [OpenRim], selected: Set<Int>, style: PatchStyle) -> MeshData {
        var result = mesh
        for i in selected.sorted() where rims.indices.contains(i) && rims[i].canFill {
            let rim = rims[i], n = rim.normal
            let radius = rim.perimeterMM / (2000 * Float.pi)
            let vectors = rim.ids.map { mesh.vertices[$0] - rim.center }
            let heights = vectors.map { simd_dot($0, n) }
            // Radial slopes follow the tangent planes of adjacent measured faces.
            let slopes: [Float] = rim.ids.indices.map { j in
                let id = rim.ids[j]
                guard mesh.normals.indices.contains(id) else { return 0 }
                let m = mesh.normals[id]
                let denom = simd_dot(m,n)
                guard abs(denom) > 0.35 else { return 0 }
                let tangent = vectors[j] - n * heights[j]
                return max(-radius, min(radius, -simd_dot(tangent,m) / denom))
            }
            // Estimate the center height from quadratic radial profiles. Use the
            // median to avoid one noisy rim normal lifting the whole patch.
            let estimates = slopes.indices.map { heights[$0] - 0.5 * slopes[$0] }.sorted()
            let h0: Float = style == .curvature ? max(-0.4*radius, min(0.4*radius, estimates[estimates.count/2])) : 0
            let centerID = Int32(result.vertices.count)
            result.vertices.append(rim.center + n * h0)
            var previous = rim.ids.map { Int32($0) }
            let layers = min(10, max(2, rim.ids.count / 6))
            for layer in (1..<layers).reversed() {
                let t = Float(layer) / Float(layers)
                var inner: [Int32] = []
                for j in vectors.indices {
                    let uv = vectors[j] - n * heights[j]
                    // Cubic Hermite interpolation, zero slope at center.
                    var h: Float = 0
                    if style != .plane {
                        h = h0 + t*t*(3 - 2*t)*(heights[j] - h0) + t*t*(t-1)*slopes[j]
                    }
                    inner.append(Int32(result.vertices.count))
                    result.vertices.append(rim.center + uv * t + n * h)
                }
                for j in previous.indices {
                    let k = (j+1) % previous.count
                    result.indices += [previous[k],previous[j],inner[j],previous[k],inner[j],inner[k]]
                }
                previous = inner
            }
            for j in previous.indices {
                result.indices += [previous[(j+1)%previous.count],previous[j],centerID]
            }
        }
        CADMeshEditor.recomputeNormals(&result)
        return result
    }

    static func smooth(_ mesh: MeshData, iterations: Int) -> MeshData {
        let neighbors = CADRegionSelector.buildVertexNeighbors(mesh)
        let boundaries = Set(rims(mesh).flatMap { $0.ids })
        var result = CADMeshEditor.featurePreservingSmooth(mesh: mesh, neighbors: neighbors,
                                                           iterations: iterations, sharpnessDeg: 28)
        for i in mesh.vertices.indices {
            if boundaries.contains(i) || neighbors[i].contains(where: {
                simd_dot(mesh.normals[i], mesh.normals[$0]) < 0.87
            }) {
                result.vertices[i] = mesh.vertices[i]
            }
        }
        CADMeshEditor.recomputeNormals(&result)
        return result
    }
}
