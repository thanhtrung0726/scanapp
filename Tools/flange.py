"""Generate a machined flange from one explicitly selected Scan3D PCD table."""
import argparse
import csv
import math
from pathlib import Path
from uuid import uuid4


def read_pattern(path):
    with Path(path).open(encoding="utf-8-sig", newline="") as stream:
        reader = csv.DictReader(stream)
        keys = ("x_mm", "y_mm", "diameter_mm", "pcd_x_mm", "pcd_y_mm")
        holes = []
        for row in reader:
            values = [float(row[k]) for k in keys]
            if not all(math.isfinite(x) and abs(x) < 10000 for x in values):
                raise ValueError("Invalid coordinate")
            x, y, d, cx, cy = values
            if holes and center != (cx, cy):
                raise ValueError("Inconsistent PCD center")
            center = cx, cy
            if len(holes) >= 128 or d <= 0:
                raise ValueError("Invalid hole count or diameter")
            holes.append((x - cx, y - cy, d))
    if len(holes) < 3:
        raise ValueError("Select at least three holes")
    return holes


def build(holes, outer_mm, thickness_mm, bore_mm=0, fillet_mm=0, drill_mm=0):
    """Use measured positions, optionally overriding all drill diameters."""
    import cadquery as cq

    dims = (outer_mm, thickness_mm, bore_mm, fillet_mm, drill_mm)
    if not all(math.isfinite(v) and 0 <= v <= 10000 for v in dims):
        raise ValueError("Expected dimensions in mm")
    radius = outer_mm / 2
    if radius <= fillet_mm or thickness_mm <= 2 * fillet_mm:
        raise ValueError("Invalid outer fillet or thickness")
    cuts = [(x, y, (drill_mm or d) / 2) for x, y, d in holes]
    if bore_mm:
        cuts.append((0, 0, bore_mm / 2))
    for i, (x, y, r) in enumerate(cuts):
        if math.hypot(x, y) + r >= radius - fillet_mm:
            raise ValueError("Hole reaches the outer edge or fillet")
        if any(math.hypot(x-u, y-v) <= r+s for u, v, s in cuts[:i]):
            raise ValueError("Overlapping or touching holes")
    solid = cq.Workplane("XY").circle(radius).extrude(thickness_mm)
    if fillet_mm:
        solid = solid.edges("%CIRCLE").fillet(fillet_mm)
    for x, y, r in cuts:
        tool = cq.Workplane("XY", origin=(x, y, -1)).circle(r).extrude(thickness_mm + 2)
        solid = solid.cut(tool)
    if len(solid.solids().vals()) != 1 or not solid.val().isValid():
        raise ValueError("CAD kernel rejected the solid")
    return solid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("table", type=Path)
    parser.add_argument("--outer", type=float)
    parser.add_argument("--thickness", type=float)
    parser.add_argument("--bore", type=float, default=0)
    parser.add_argument("--fillet", type=float, default=0)
    parser.add_argument("--drill", type=float, default=0)
    parser.add_argument("--mcp", action="store_true")
    args = parser.parse_args()
    holes = read_pattern(args.table)
    folder = args.table.resolve().parent

    def pattern() -> list[list[float]]:
        """Return X, Y and hole diameter in mm relative to the fitted pitch center."""
        return [list(h) for h in holes]

    def make_flange(outer_mm: float, thickness_mm: float, bore_mm: float = 0,
                    fillet_mm: float = 0, drill_mm: float = 0) -> str:
        """Write a new STEP beside the selected CSV. All dimensions in mm, drill 0 keeps measured diameters."""
        from cadquery import exporters
        solid = build(holes, outer_mm, thickness_mm, bore_mm, fillet_mm, drill_mm)
        dest = folder / f"_gpt_Flange_{uuid4().hex[:12]}.step"
        exporters.export(solid, str(dest))
        return str(dest)

    if args.mcp:
        from mcp.server.fastmcp import FastMCP
        server = FastMCP("Scan3D flange")
        server.tool()(pattern)
        server.tool()(make_flange)
        server.run(transport="stdio")
    elif args.outer is None or args.thickness is None:
        parser.error("Specify --outer and --thickness, or use --mcp")
    else:
        print(make_flange(args.outer, args.thickness, args.bore, args.fillet, args.drill))


if __name__ == "__main__":
    main()
