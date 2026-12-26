import Foundation
import simd

/// A single-valued contact surface, a flat back and straight side walls.
/// The displacement is axial, not a constant normal offset.
enum ContactPart {
    enum Failure: LocalizedError {
        case empty, folded, complex, short
        var errorDescription: String? {
            switch self {
            case .empty: return "Vùng chọn chưa có tam giác hoàn chỉnh."
            case .folded: return "Mặt gấp hoặc có phần khuất. Chọn vùng nhỏ hơn, chỉ một mặt."
            case .complex: return "Cần một vùng liền, một đường bao đơn, không lỗ hay cạnh giao nhau."
            case .short: return "Mặt trên chạm vào vết gãy. Tăng chiều cao hoặc đổi hướng."
            }
        }
    }

    static func build(_ mesh: MeshData, mask: [Bool], plane: CADPrimitive,
                      heightMM: Float, gapMM: Float, reverse: Bool) throws -> MeshData {
        guard mask.count == mesh.vertices.count, plane.kind == .plane else { throw Failure.empty }
        let (u,v,w) = plane.frame
        let dir = reverse ? -w : w
        var map = [Int32:Int32](), patch = MeshData()
        var orientation: Bool?
        func vertex(_ i: Int32) -> Int32 {
            if let j = map[i] { return j }
            let j = Int32(patch.vertices.count)
            patch.vertices.append(mesh.vertices[Int(i)])
            map[i] = j
            return j
        }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i = mesh.indices[k], j = mesh.indices[k+1], l = mesh.indices[k+2]
            guard mask[Int(i)], mask[Int(j)], mask[Int(l)] else { continue }
            let a = vertex(i), b = vertex(j), c = vertex(l)
            let p = patch.vertices[Int(a)], q = patch.vertices[Int(b)], r = patch.vertices[Int(c)]
            let normal = simd_cross(q-p,r-p), d = simd_dot(normal,dir)
            guard abs(d) > max(1e-13, simd_length(normal)*0.05),
                  orientation == nil || orientation == (d > 0) else { throw Failure.folded }
            orientation = d > 0
            patch.indices += d > 0 ? [a,b,c] : [a,c,b]
        }
        guard !patch.indices.isEmpty else { throw Failure.empty }
        let loops = MeshRepair.rims(patch)
        guard loops.count == 1, let ids = loops.first?.ids, ids.count <= 2048 else { throw Failure.complex }
        let outline = ids.map { i -> SIMD2<Float> in
            let p = patch.vertices[i] - plane.origin
            return SIMD2(simd_dot(p,u),simd_dot(p,v)) * 1000
        }
        guard simple(outline) else { throw Failure.complex }

        var result = MeshData()
        for p in patch.vertices {
            let h = heightMM - 1000 * simd_dot(p-plane.origin,dir)
            guard gapMM >= 0, h > gapMM + 0.01 else { throw Failure.short }
            result.vertices.append(p + dir * (gapMM / 1000))
        }
        for p in patch.vertices {
            let distance = heightMM/1000 - simd_dot(p-plane.origin,dir)
            result.vertices.append(p + dir * distance)
        }
        let n = Int32(patch.vertices.count)
        for k in stride(from: 0, to: patch.indices.count, by: 3) {
            let a = patch.indices[k], b = patch.indices[k+1], c = patch.indices[k+2]
            result.indices += [a,c,b,a+n,b+n,c+n]
        }
        for j in ids.indices {
            let a = Int32(ids[j]), b = Int32(ids[(j+1)%ids.count])
            result.indices += [a,b,b+n,a,b+n,a+n]
        }
        // Require two oppositely oriented faces on every edge.
        var edges = [SIMD2<Int32>:Int32]()
        for k in stride(from: 0, to: result.indices.count, by: 3) {
            for j in 0..<3 {
                let a = result.indices[k+j], b = result.indices[k+(j+1)%3]
                let key = SIMD2(min(a,b),max(a,b))
                if let first = edges[key] {
                    guard first == b else { throw Failure.complex }
                    edges[key] = -1
                } else { edges[key] = a }
            }
        }
        guard edges.values.allSatisfy({ $0 == -1 }) else { throw Failure.complex }
        CADMeshEditor.recomputeNormals(&result)
        return result
    }

    private static func simple(_ p: [SIMD2<Float>]) -> Bool {
        func side(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Float {
            let s = b-a, t = c-a
            return s.x*t.y - s.y*t.x
        }
        for i in p.indices {
            let a = p[i], b = p[(i+1)%p.count]
            for j in (i+2)..<max(i+2,p.count) where !(i == 0 && j == p.count-1) {
                let c = p[j], d = p[(j+1)%p.count]
                if max(a.x,b.x) < min(c.x,d.x) || max(c.x,d.x) < min(a.x,b.x) ||
                   max(a.y,b.y) < min(c.y,d.y) || max(c.y,d.y) < min(a.y,b.y) { continue }
                if side(a,b,c)*side(a,b,d) <= 0 && side(c,d,a)*side(c,d,b) <= 0 { return false }
            }
        }
        return true
    }
}
