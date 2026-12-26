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
    (root / "Tests/GeometryChecks.swift").read_text(),
]
with tempfile.TemporaryDirectory() as folder:
    main = Path(folder) / "main.swift"
    main.write_text("\n".join(parts))
    subprocess.run(["swift", str(main)], check=True)
