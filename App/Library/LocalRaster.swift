import Foundation
import simd

// Local file viewer. The image is rendered in memory, independent of the camera,
// Metal drawable lifetime and SceneKit's automatic camera controller.
struct LocalRaster {
    typealias Vec = SIMD3<Float>
    let mesh: MeshData
    let center: Vec
    let radius: Float

    init?(_ mesh: MeshData) {
        var low = Vec(repeating: .greatestFiniteMagnitude), high = -low
        guard !mesh.indices.isEmpty, mesh.indices.count % 3 == 0 else { return nil }
        for i in mesh.indices {
            guard i >= 0, Int(i) < mesh.vertices.count else { return nil }
            let p = mesh.vertices[Int(i)]
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return nil }
            low = simd_min(low,p)
            high = simd_max(high,p)
        }
        let c = (low + high) * 0.5
        var r: Float = 0
        for i in mesh.indices { r = max(r,simd_length_squared(mesh.vertices[Int(i)] - c)) }
        guard r.isFinite, r > 1e-12 else { return nil }
        self.mesh = mesh
        center = c
        radius = sqrt(r)
    }

    // Camera space has +Y down and +Z away from the viewer. Draw both sides.
    func render(width: Int, height: Int, rotation: simd_quatf, zoom: Float,
                pan: SIMD2<Float>) -> [UInt8]? {
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return nil }
        let scale = 0.45 * Float(min(width,height)) * zoom / radius
        let origin = Vec(Float(width) * (0.5 + pan.x), Float(height) * (0.5 + pan.y), 0)
        let matrix = simd_float3x3(rotation)
        let light = simd_normalize(Vec(-0.36,-0.56,-0.82))
        var screen: [SIMD4<Float>] = []
        screen.reserveCapacity(mesh.vertices.count)
        for (i,p) in mesh.vertices.enumerated() {
            let v = matrix * (p - center) * scale + origin
            let n = i < mesh.normals.count ? matrix * mesh.normals[i] : .zero
            let value = simd_dot(n, light)
            let intensity: Float = value.isFinite ? min(1,abs(value)) : 0
            screen.append(SIMD4<Float>(v,intensity))
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var depth = [Float](repeating: .infinity, count: width * height)
        var drawn = false
        let indices = mesh.indices
        for index in stride(from: 0, to: indices.count, by: 3) {
            let a = screen[Int(indices[index])]
            let b = screen[Int(indices[index+1])]
            let c = screen[Int(indices[index+2])]
            let u = b - a, v = c - a
            let determinant = u.x * v.y - u.y * v.x
            guard determinant.isFinite, abs(determinant) > 0.00001 else { continue }
            let x0 = max(0,Int(ceil(min(a.x,min(b.x,c.x)))))
            let x1 = min(width-1,Int(floor(max(a.x,max(b.x,c.x)))))
            let y0 = max(0,Int(ceil(min(a.y,min(b.y,c.y)))))
            let y1 = min(height-1,Int(floor(max(a.y,max(b.y,c.y)))))
            guard x0 <= x1 && y0 <= y1 else { continue }
            let inv = 1 / determinant
            let normal = simd_normalize(simd_cross(Vec(u.x,u.y,u.z),Vec(v.x,v.y,v.z)))
            let face = abs(simd_dot(normal,light))
            guard face.isFinite else { continue }
            for y in y0...y1 {
                let dy = Float(y) - a.y
                for x in x0...x1 {
                    let dx = Float(x) - a.x
                    let s = (dx * v.y - dy * v.x) * inv
                    let t = (dy * u.x - dx * u.y) * inv
                    if s < -0.00001 || t < -0.00001 || s+t > 1.00001 { continue }
                    let i = y * width + x
                    let z = a.z + s * u.z + t * v.z
                    if z >= depth[i] { continue }
                    depth[i] = z
                    let smooth = a.w + s * u.w + t * v.w
                    let l = min(1, max(0, 0.72 * smooth + 0.28 * face))
                    pixels[i*4] = UInt8(31 + 59*l)
                    pixels[i*4+1] = UInt8(96 + 145*l)
                    pixels[i*4+2] = UInt8(76 + 117*l)
                    pixels[i*4+3] = 255
                    drawn = true
                }
            }
        }
        return drawn ? pixels : nil
    }
}
