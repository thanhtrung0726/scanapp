"""Run production geometry with Swift on macOS without a camera or a simulator."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
def part(path, start, end):
    source = (root / "App" / path).read_text()
    i = source.index(start)
    return source[i:source.index(end, i)]

cad = "CADPrep/CADPrepEngine.swift"
parts = [
    "import Foundation\nimport simd",
    part("Scanning/Mesher.swift", "struct MeshData", "struct TSDFSnapshot"),
    part(cad, "enum CADPrimitiveKind", "// MARK: - Region Selector"),
    part(cad, "enum CADRegionSelector", "static func findNearestVertex") + "}",
    part(cad, "enum CADMeshEditor", "private static func projectPoint"),
    part(cad, "static func featurePreservingSmooth", "static func alignWorld") + "}",
    part("Library/ScanLibrary.swift", "private enum BinaryS3DCodec", "@MainActor"),
    (root / "App/MeshTools/Repair.swift").read_text(),
    (root / "App/CADPrep/Section.swift").read_text(),
    (root / "App/CADPrep/ContactPart.swift").read_text(),
    (root / "App/Scanning/ScanQuality.swift").read_text(),
    part("Scanning/Mesher.swift", "struct SparseTSDFSnapshot", "final class TSDFMesher"),
    "enum TSDFMesher {",
    part("Scanning/Mesher.swift", "private static let cubeEdges", "    init()"),
    part("Scanning/Mesher.swift", "static func extractSparseMesh(from", "static func makeSceneGeometry") + "}",
    "enum MeshMergeEngine {" + (root / "App/MeshTools/MeshTools.swift").read_text().split("enum MeshMergeEngine {", 1)[1],
    part(cad, "enum CADPrimitiveFitter", "    static func fitSphere") + "}",
    part("MeshTools/MeshTools.swift", "struct AlignmentResult", "enum MeshTrimEngine"),
    part("MeshTools/MeshTools.swift", "enum MeshAlignEngine", "enum MeshMergeEngine"),
    (root / "App/MeshTools/MergeGuide.swift").read_text(),
    (root / "App/Library/LocalRaster.swift").read_text(),
    (root / "Tests/MergeChecks.swift").read_text(),
    (root / "Tests/GeometryChecks.swift").read_text(),
    (root / "Tests/ScanChecks.swift").read_text(),
]
with tempfile.TemporaryDirectory() as folder:
    main = Path(folder) / "main.swift"
    main.write_text("\n".join(parts))
    subprocess.run(["swift", str(main)], check=True)
