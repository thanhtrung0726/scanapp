let z = SIMD3<Float>(0,0,1)
let plane = CADPrimitive(name: "XY", kind: .plane, origin: .zero, axis: z, uAxis: SIMD3(1,0,0),
                         radius1: 0.01, radius2: 0.01, length: 0, rmsMM: 0, inlierCount: 4)
var plate = MeshData(vertices: [SIMD3(0,0,0),SIMD3(0.02,0,0),SIMD3(0.02,0.01,0),SIMD3(0,0.01,0)],
                     normals: Array(repeating: z, count: 4), indices: [0,1,2,0,2,3])
let legacy = try BinaryS3DCodec.encode(plate)
precondition(legacy.starts(with: "S3D1".utf8))
precondition(BinaryS3DCodec.decode(legacy)?.vertices == plate.vertices)
plate.primitives = [plane]
let saved = try BinaryS3DCodec.encode(plate)
precondition(saved.starts(with: "S3D2".utf8))
precondition(BinaryS3DCodec.decode(saved)?.primitives == [plane])
precondition(BinaryS3DCodec.decode(Data(saved.dropLast())) == nil)
let edges = MeshRepair.rims(plate)
precondition(edges.count == 1 && abs(edges[0].perimeterMM - 60) < 0.001)
precondition(MeshRepair.smooth(plate, iterations: 2).vertices == plate.vertices)
var tube = MeshData()
for i in 0..<24 {
    let t = Float(i) * Float.pi / 12
    let p = SIMD3<Float>(cos(t)*0.005, sin(t)*0.005, -0.01)
    tube.vertices += [p, p + z*0.02]
    let j = Int32(i*2), k = (j+2)%48
    tube.indices += [j,k,j+1,k,k+1,j+1]
}
CADMeshEditor.recomputeNormals(&tube)
let rims = MeshRepair.rims(tube)
precondition(rims.count == 2 && rims.allSatisfy { $0.protect && $0.canFill })
for style in PatchStyle.allCases {
    let solid = MeshRepair.fill(tube, rims: rims, selected: [0,1], style: style)
    precondition(MeshRepair.rims(solid).isEmpty)
    precondition(solid.vertices.starts(with: tube.vertices))
    precondition(solid.normals.count == solid.vertices.count)
    precondition(solid.indices.allSatisfy { $0 >= 0 && Int($0) < solid.vertices.count })
}
var features = [CADPrimitive]()
for i in 0..<4 {
    let angle = Float(i) * Float.pi / 2
    var f = plane
    f.kind = .cylinder; f.id = UUID()
    f.origin = SIMD3(0.02*cos(angle)+0.001, 0.02*sin(angle)-0.003, 0)
    features.append(f)
}
let section = ScanSection.slice(tube, plane: plane, offsetMM: 0, features: features)
precondition(section.lines.count == 48)
precondition(ScanSection.slice(tube, plane: plane, offsetMM: 10, features: []).lines.count == 24)
precondition(ScanSection.slice(tube, plane: plane, offsetMM: 11, features: []).lines.isEmpty)
let pcd = PitchCircle.fit(section.holes.map(\.center))!
precondition(abs(pcd.radius*2-40) < 0.001 && pcd.rms < 0.001)
precondition(simd_distance(pcd.center, SIMD2<Float>(1,-3)) < 0.001)
precondition(PitchCircle.fit([.zero,SIMD2(1,0),SIMD2(2,0)]) == nil)
let dxf = section.dxf(selected: Set(features.map(\.id)))
precondition(dxf.contains("$INSUNITS\n70\n4") && dxf.hasSuffix("0\nEOF\n"))
precondition(dxf.components(separatedBy: "\nCIRCLE\n").count == 6)
print("Passed S3D1/2, boundaries, smoothing, three fills, section, PCD and DXF")

for reverse in [false,true] {
    let part = try ContactPart.build(plate, mask: [true,true,true,true], plane: plane,
                                     heightMM: 5, gapMM: 0.2, reverse: reverse)
    precondition(part.vertices.count == 8 && part.indices.count == 36)
    precondition(MeshRepair.rims(part).isEmpty)
    let sign: Float = reverse ? -1 : 1
    precondition(abs(part.vertices[0].z * sign - 0.0002) < 1e-7)
    precondition(abs(part.vertices[4].z * sign - 0.005) < 1e-7)
}
let invalid = try? ContactPart.build(plate, mask: [true,true,true,true], plane: plane,
                                     heightMM: 0.2, gapMM: 0.3, reverse: false)
precondition(invalid == nil)
print("Passed contact solid and axial gap checks")

let csv = section.coordinates(selected: Set(features.map(\.id)))!
precondition(csv.split(separator: "\n").count == 5)
precondition(section.coordinates(selected: []) == nil)
if let output = ProcessInfo.processInfo.environment["PCD_SAMPLE"] {
    try csv.write(toFile: output, atomically: true, encoding: .utf8)
}
