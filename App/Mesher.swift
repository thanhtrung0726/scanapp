import Foundation
import SceneKit
import UIKit
import simd

struct Surfel {
    var sumP: SIMD3<Float>
    var sumN: SIMD3<Float>
    var sumW: Float
    var hits: UInt16

    var pos: SIMD3<Float> { sumP / sumW }
    var nrm: SIMD3<Float> {
        let l = simd_length(sumN)
        return l > 1e-8 ? sumN / l : SIMD3<Float>(0, 0, -1)
    }
}

struct MeshData {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [Int32] = []
}

enum IMLSMesher {
    private static let cubeEdges: [(Int, Int)] = [
        (0, 1), (1, 3), (3, 2), (2, 0),
        (4, 5), (5, 7), (7, 6), (6, 4),
        (0, 4), (1, 5), (2, 6), (3, 7)
    ]

    private static let cornerOffsets: [SIMD3<Int32>] = [
        SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0),
        SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(0, 1, 1), SIMD3(1, 1, 1)
    ]

    static func reconstruct(from allSurfels: [Surfel], onProgress: ((String) -> Void)? = nil) -> MeshData {
        var used = allSurfels.filter { $0.hits >= 3 }
        if used.count < 400 { used = allSurfels.filter { $0.hits >= 2 } }
        if used.count < 100 { used = allSurfels }
        guard used.count >= 50 else { return MeshData() }

        let voxelSize: Float
        if used.count <= 160_000 {
            voxelSize = 0.0009
        } else if used.count <= 300_000 {
            voxelSize = 0.0011
        } else {
            voxelSize = 0.0013
        }

        let invVoxel: Float = 1.0 / voxelSize
        let radius: Float = 2.8 * voxelSize
        let r2: Float = radius * radius
        let invR2: Float = 1.0 / r2
        let maxBlocks = 64000

        var blockMap: [SIMD3<Int32>: Int32] = [:]
        blockMap.reserveCapacity(16384)
        var blockCoords: [SIMD3<Int32>] = []
        blockCoords.reserveCapacity(16384)
        var numPool: [Float] = []
        var denPool: [Float] = []

        onProgress?("Đang tổng hợp trường bề mặt mịn...")

        for s in used {
            let p = s.pos
            let n = s.nrm
            let sw = min(Float(10.0), s.sumW)

            let gx0 = Int32(floor((p.x - radius) * invVoxel))
            let gy0 = Int32(floor((p.y - radius) * invVoxel))
            let gz0 = Int32(floor((p.z - radius) * invVoxel))
            let gx1 = Int32(ceil((p.x + radius) * invVoxel))
            let gy1 = Int32(ceil((p.y + radius) * invVoxel))
            let gz1 = Int32(ceil((p.z + radius) * invVoxel))

            let bx0 = gx0 >> 3, bx1 = gx1 >> 3
            let by0 = gy0 >> 3, by1 = gy1 >> 3
            let bz0 = gz0 >> 3, bz1 = gz1 >> 3

            for bz in bz0...bz1 {
                let zOrigin = bz << 3
                let lz0 = max(0, Int(gz0 - zOrigin))
                let lz1 = min(7, Int(gz1 - zOrigin))
                for by in by0...by1 {
                    let yOrigin = by << 3
                    let ly0 = max(0, Int(gy0 - yOrigin))
                    let ly1 = min(7, Int(gy1 - yOrigin))
                    for bx in bx0...bx1 {
                        let bk = SIMD3<Int32>(bx, by, bz)
                        let bIdx: Int32
                        if let existing = blockMap[bk] {
                            bIdx = existing
                        } else if blockCoords.count < maxBlocks {
                            bIdx = Int32(blockCoords.count)
                            blockMap[bk] = bIdx
                            blockCoords.append(bk)
                            numPool.append(contentsOf: repeatElement(Float(0), count: 512))
                            denPool.append(contentsOf: repeatElement(Float(0), count: 512))
                        } else {
                            continue
                        }

                        let bBase = Int(bIdx) * 512
                        let xOrigin = bx << 3
                        let lx0 = max(0, Int(gx0 - xOrigin))
                        let lx1 = min(7, Int(gx1 - xOrigin))

                        for lz in lz0...lz1 {
                            let dz = Float(zOrigin + Int32(lz)) * voxelSize - p.z
                            let dz2 = dz * dz
                            let zOff = bBase + (lz << 6)
                            for ly in ly0...ly1 {
                                let dy = Float(yOrigin + Int32(ly)) * voxelSize - p.y
                                let dyz2 = dz2 + dy * dy
                                if dyz2 >= r2 { continue }
                                let yOff = zOff + (ly << 3)
                                for lx in lx0...lx1 {
                                    let dx = Float(xOrigin + Int32(lx)) * voxelSize - p.x
                                    let dist2 = dyz2 + dx * dx
                                    if dist2 >= r2 { continue }
                                    let u = 1.0 - dist2 * invR2
                                    let u2 = u * u
                                    let w = sw * u2 * u2
                                    let sd = n.x * dx + n.y * dy + n.z * dz
                                    let idx = yOff + lx
                                    numPool[idx] += w * sd
                                    denPool[idx] += w
                                }
                            }
                        }
                    }
                }
            }
        }

        guard !blockCoords.isEmpty else { return MeshData() }

        // Convert accumulated IMLS field in-place: numPool becomes sdfPool, validPool marks weight >= 0.015
        var validPool = [UInt8](repeating: 0, count: numPool.count)
        for i in 0..<numPool.count {
            let d = denPool[i]
            if d >= 0.015 {
                numPool[i] /= d
                validPool[i] = 1
            } else {
                numPool[i] = 1.0
            }
        }
        denPool.removeAll(keepingCapacity: false)

        onProgress?("Đang trích xuất lưới mượt...")

        @inline(__always)
        func getVoxel(_ gx: Int32, _ gy: Int32, _ gz: Int32) -> (Float, UInt8) {
            let bk = SIMD3<Int32>(gx >> 3, gy >> 3, gz >> 3)
            guard let bIdx = blockMap[bk] else { return (1.0, 0) }
            let loc = (Int(gz & 7) << 6) | (Int(gy & 7) << 3) | Int(gx & 7)
            let idx = Int(bIdx) * 512 + loc
            return (numPool[idx], validPool[idx])
        }

        @inline(__always)
        func getSdf(_ gx: Int32, _ gy: Int32, _ gz: Int32) -> Float {
            let bk = SIMD3<Int32>(gx >> 3, gy >> 3, gz >> 3)
            guard let bIdx = blockMap[bk] else { return 1.0 }
            let loc = (Int(gz & 7) << 6) | (Int(gy & 7) << 3) | Int(gx & 7)
            return numPool[Int(bIdx) * 512 + loc]
        }

        var vertices: [SIMD3<Float>] = []
        var cellMap: [SIMD3<Int32>: Int32] = [:]
        var activeCells: [(SIMD3<Int32>, Float)] = []
        var cornerSdf = [Float](repeating: 0, count: 8)

        for (bIdx, bk) in blockCoords.enumerated() {
            let bBase = bIdx * 512
            let bx = bk.x << 3, by = bk.y << 3, bz = bk.z << 3

            for lz in Int32(0)..<8 {
                let gz = bz + lz
                for ly in Int32(0)..<8 {
                    let gy = by + ly
                    for lx in Int32(0)..<8 {
                        let gx = bx + lx
                        var valid = true
                        var negCount = 0

                        if lx < 7 && ly < 7 && lz < 7 {
                            for c in 0..<8 {
                                let o = cornerOffsets[c]
                                let loc = (Int(lz + o.z) << 6) | (Int(ly + o.y) << 3) | Int(lx + o.x)
                                let idx = bBase + loc
                                if validPool[idx] == 0 { valid = false; break }
                                let val = numPool[idx]
                                cornerSdf[c] = val
                                if val < 0 { negCount += 1 }
                            }
                        } else {
                            for c in 0..<8 {
                                let o = cornerOffsets[c]
                                let (val, vFlag) = getVoxel(gx + o.x, gy + o.y, gz + o.z)
                                if vFlag == 0 { valid = false; break }
                                cornerSdf[c] = val
                                if val < 0 { negCount += 1 }
                            }
                        }

                        if !valid || negCount == 0 || negCount == 8 { continue }

                        var avg = SIMD3<Float>()
                        var hits: Float = 0
                        for (a, b) in cubeEdges {
                            let sa = cornerSdf[a], sb = cornerSdf[b]
                            if (sa < 0) != (sb < 0) {
                                let t = sa / (sa - sb)
                                let oa = cornerOffsets[a], ob = cornerOffsets[b]
                                let pa = SIMD3<Float>(Float(oa.x), Float(oa.y), Float(oa.z))
                                let pb = SIMD3<Float>(Float(ob.x), Float(ob.y), Float(ob.z))
                                avg += pa + (pb - pa) * t
                                hits += 1
                            }
                        }
                        guard hits > 0 else { continue }

                        let localPos = avg / hits
                        let worldPos = (SIMD3<Float>(Float(gx), Float(gy), Float(gz)) + localPos) * voxelSize
                        let coord = SIMD3<Int32>(gx, gy, gz)
                        cellMap[coord] = Int32(vertices.count)
                        activeCells.append((coord, cornerSdf[0]))
                        vertices.append(worldPos)
                    }
                }
            }
        }

        guard !vertices.isEmpty else { return MeshData() }

        var indices: [Int32] = []
        indices.reserveCapacity(activeCells.count * 6)

        @inline(__always)
        func emitQuad(_ v0: Int32?, _ v1: Int32?, _ v2: Int32?, _ v3: Int32?, flipOrder: Bool) {
            guard let a = v0, let b = v1, let c = v2, let d = v3 else { return }
            if flipOrder {
                indices.append(contentsOf: [a, c, b, a, d, c])
            } else {
                indices.append(contentsOf: [a, b, c, a, c, d])
            }
        }

        for (coord, s0) in activeCells {
            let gx = coord.x, gy = coord.y, gz = coord.z

            if (s0 < 0) != (getSdf(gx + 1, gy, gz) < 0) {
                emitQuad(
                    cellMap[SIMD3(gx, gy - 1, gz - 1)],
                    cellMap[SIMD3(gx, gy, gz - 1)],
                    cellMap[SIMD3(gx, gy, gz)],
                    cellMap[SIMD3(gx, gy - 1, gz)],
                    flipOrder: s0 >= 0
                )
            }
            if (s0 < 0) != (getSdf(gx, gy + 1, gz) < 0) {
                emitQuad(
                    cellMap[SIMD3(gx - 1, gy, gz - 1)],
                    cellMap[SIMD3(gx - 1, gy, gz)],
                    cellMap[SIMD3(gx, gy, gz)],
                    cellMap[SIMD3(gx, gy, gz - 1)],
                    flipOrder: s0 >= 0
                )
            }
            if (s0 < 0) != (getSdf(gx, gy, gz + 1) < 0) {
                emitQuad(
                    cellMap[SIMD3(gx - 1, gy - 1, gz)],
                    cellMap[SIMD3(gx, gy - 1, gz)],
                    cellMap[SIMD3(gx, gy, gz)],
                    cellMap[SIMD3(gx - 1, gy, gz)],
                    flipOrder: s0 >= 0
                )
            }
        }

        guard !indices.isEmpty else { return MeshData() }

        var mesh = MeshData(
            vertices: vertices,
            normals: [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, -1), count: vertices.count),
            indices: indices
        )
        removeFloatingDust(&mesh)
        guard !mesh.indices.isEmpty else { return MeshData() }

        onProgress?("Đang làm mịn bề mặt sáp...")
        smoothTaubin(&mesh, passes: 2)
        recomputeNormals(&mesh)
        return mesh
    }

    private static func removeFloatingDust(_ mesh: inout MeshData) {
        let vCount = mesh.vertices.count
        guard vCount > 0 else { return }

        var parent = Array(0..<vCount)
        var size = [Int](repeating: 1, count: vCount)

        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r {
                parent[r] = parent[parent[r]]
                r = parent[r]
            }
            return r
        }

        func unite(_ a: Int, _ b: Int) {
            var ra = find(a), rb = find(b)
            if ra == rb { return }
            if size[ra] < size[rb] { swap(&ra, &rb) }
            parent[rb] = ra
            size[ra] += size[rb]
        }

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            unite(i0, i1)
            unite(i1, i2)
        }

        var largest = 0
        for i in 0..<vCount where parent[i] == i {
            if size[i] > largest { largest = size[i] }
        }
        let minComp = max(60, largest / 25)

        var remap = [Int32](repeating: -1, count: vCount)
        var newVerts: [SIMD3<Float>] = []
        var newIndices: [Int32] = []
        newVerts.reserveCapacity(vCount)
        newIndices.reserveCapacity(mesh.indices.count)

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            guard size[find(i0)] >= minComp else { continue }
            for vi in [i0, Int(mesh.indices[k + 1]), Int(mesh.indices[k + 2])] {
                if remap[vi] < 0 {
                    remap[vi] = Int32(newVerts.count)
                    newVerts.append(mesh.vertices[vi])
                }
                newIndices.append(remap[vi])
            }
        }

        mesh.vertices = newVerts
        mesh.normals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, -1), count: newVerts.count)
        mesh.indices = newIndices
    }

    private static func smoothTaubin(_ mesh: inout MeshData, passes: Int) {
        let vCount = mesh.vertices.count
        guard vCount > 0 else { return }
        var sum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        var cnt = [Float](repeating: 0, count: vCount)

        for _ in 0..<passes {
            for factor: Float in [0.40, -0.415] {
                for i in 0..<vCount { sum[i] = SIMD3<Float>(); cnt[i] = 0 }
                for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                    let i0 = Int(mesh.indices[k])
                    let i1 = Int(mesh.indices[k + 1])
                    let i2 = Int(mesh.indices[k + 2])
                    let p0 = mesh.vertices[i0], p1 = mesh.vertices[i1], p2 = mesh.vertices[i2]
                    sum[i0] += p1 + p2; cnt[i0] += 2
                    sum[i1] += p0 + p2; cnt[i1] += 2
                    sum[i2] += p0 + p1; cnt[i2] += 2
                }
                for i in 0..<vCount where cnt[i] > 0 {
                    mesh.vertices[i] += factor * (sum[i] / cnt[i] - mesh.vertices[i])
                }
            }
        }
    }

    private static func recomputeNormals(_ mesh: inout MeshData) {
        let vCount = mesh.vertices.count
        var nSum = [SIMD3<Float>](repeating: SIMD3<Float>(), count: vCount)
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = Int(mesh.indices[k])
            let i1 = Int(mesh.indices[k + 1])
            let i2 = Int(mesh.indices[k + 2])
            let fn = simd_cross(mesh.vertices[i1] - mesh.vertices[i0], mesh.vertices[i2] - mesh.vertices[i0])
            nSum[i0] += fn
            nSum[i1] += fn
            nSum[i2] += fn
        }
        for i in 0..<vCount {
            let len = simd_length(nSum[i])
            if len > 1e-8 {
                mesh.normals[i] = nSum[i] / len
            }
        }
    }

    static func makeSceneGeometry(_ mesh: MeshData,
                                  flip: (SIMD3<Float>) -> SIMD3<Float>,
                                  offset: SIMD3<Float> = SIMD3<Float>(),
                                  alpha: CGFloat = 1.0) -> SCNGeometry? {
        guard !mesh.indices.isEmpty else { return nil }
        let verts = mesh.vertices.map { let p = flip($0) + offset; return SCNVector3(p.x, p.y, p.z) }
        let norms = mesh.normals.map { let n = flip($0); return SCNVector3(n.x, n.y, n.z) }
        let vSrc = SCNGeometrySource(vertices: verts)
        let nSrc = SCNGeometrySource(normals: norms)
        let el = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)

        let geom = SCNGeometry(sources: [vSrc, nSrc], elements: [el])
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: alpha)
        mat.roughness.contents = 0.36
        mat.metalness.contents = 0.0
        mat.isDoubleSided = true
        geom.materials = [mat]
        return geom
    }

    static func encodeSTL(_ mesh: MeshData) -> Data {
        let triCount = UInt32(mesh.indices.count / 3)
        var data = Data(capacity: 84 + Int(triCount) * 50)
        var header = Data("Scan3D IMLS smooth mesh (mm)".utf8)
        if header.count < 80 { header.append(Data(count: 80 - header.count)) }
        data.append(header.prefix(80))
        var countLE = triCount.littleEndian
        withUnsafeBytes(of: &countLE) { data.append(contentsOf: $0) }

        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let p0 = mesh.vertices[Int(mesh.indices[k])] * 1000
            let p1 = mesh.vertices[Int(mesh.indices[k + 1])] * 1000
            let p2 = mesh.vertices[Int(mesh.indices[k + 2])] * 1000
            let c = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(c)
            let fn = len > 1e-6 ? c / len : SIMD3<Float>(0, 0, 1)
            for var v in [fn.x, fn.y, fn.z, p0.x, p0.y, p0.z, p1.x, p1.y, p1.z, p2.x, p2.y, p2.z] {
                withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
            }
            var attr: UInt16 = 0
            withUnsafeBytes(of: &attr) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func encodeOBJ(_ mesh: MeshData) -> Data {
        var text = "# Scan3D IMLS smooth mesh (mm)\n"
        text.reserveCapacity(mesh.vertices.count * 48 + mesh.indices.count * 16)
        for v in mesh.vertices {
            let p = v * 1000
            text += "v \(p.x) \(p.y) \(p.z)\n"
        }
        for n in mesh.normals {
            text += "vn \(n.x) \(n.y) \(n.z)\n"
        }
        for k in stride(from: 0, to: mesh.indices.count, by: 3) {
            let i0 = mesh.indices[k] + 1
            let i1 = mesh.indices[k + 1] + 1
            let i2 = mesh.indices[k + 2] + 1
            text += "f \(i0)//\(i0) \(i1)//\(i1) \(i2)//\(i2)\n"
        }
        return Data(text.utf8)
    }

    static func encodeSurfelsPLY(_ allSurfels: [Surfel], binary: Bool) -> (data: Data, count: Int) {
        var pts = allSurfels.filter { $0.hits >= 3 }
        if pts.count < 200 { pts = allSurfels }
        let kind = binary ? "binary_little_endian" : "ascii"
        let props = ["x", "y", "z", "nx", "ny", "nz"].map { "property float \($0)\n" }.joined()
        var data = Data("ply\nformat \(kind) 1.0\nelement vertex \(pts.count)\n\(props)end_header\n".utf8)
        if binary {
            data.reserveCapacity(data.count + pts.count * 24)
            for s in pts {
                let p = s.pos * 1000
                let n = s.nrm
                for var v in [p.x, p.y, p.z, n.x, n.y, n.z] {
                    withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
                }
            }
        } else {
            var text = ""
            text.reserveCapacity(pts.count * 56)
            for s in pts {
                let p = s.pos * 1000
                let n = s.nrm
                text += "\(p.x) \(p.y) \(p.z) \(n.x) \(n.y) \(n.z)\n"
            }
            data.append(Data(text.utf8))
        }
        return (data, pts.count)
    }

    static func encodeSurfelsText(_ allSurfels: [Surfel]) -> (data: Data, count: Int) {
        var pts = allSurfels.filter { $0.hits >= 3 }
        if pts.count < 200 { pts = allSurfels }
        var text = ""
        text.reserveCapacity(pts.count * 32)
        for s in pts {
            let p = s.pos * 1000
            text += "\(p.x) \(p.y) \(p.z)\n"
        }
        return (Data(text.utf8), pts.count)
    }
}
