"""Check a real Swift PCD export through STEP reimport and MCP stdio."""
import asyncio
import math
from pathlib import Path
import sys
import tempfile

from cadquery import importers
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / "Tools"))
from flange import read_pattern, build

table = Path(sys.argv[1]).resolve()
points = read_pattern(table)
assert len(points) == 4
assert all(abs(math.hypot(x, y) - 20) < 0.001 for x, y, _ in points)
volume = math.pi * (40**2 - 4*2.5**2 - 4**2) * 6
part = build(points, 80, 6, bore_mm=8, drill_mm=5)
assert math.isclose(part.val().Volume(), volume, rel_tol=1e-7)
try:
    build(points, 40, 6)
except ValueError:
    pass
else:
    raise AssertionError("Edge collision not detected")


async def verify():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "PCD.csv"
        path.write_bytes(table.read_bytes())
        params = StdioServerParameters(command=sys.executable,
                                       args=[str(root / "Tools/flange.py"), str(path), "--mcp"])
        async with stdio_client(params) as (reader, writer):
            async with ClientSession(reader, writer) as session:
                await session.initialize()
                names = {item.name for item in (await session.list_tools()).tools}
                assert names == {"pattern", "make_flange"}
                assert not (await session.call_tool("pattern", {})).isError
                result = await session.call_tool("make_flange", {
                    "outer_mm": 80, "thickness_mm": 6, "bore_mm": 8, "fillet_mm": 0.5, "drill_mm": 5
                })
                assert not result.isError, result
                [file] = list(Path(tmp).glob("_gpt_Flange_*.step"))
                solid = importers.importStep(str(file)).val()
                assert solid.isValid() and 0.98 * volume < solid.Volume() < volume
                print("Passed STEP import, volume, fillet, hole checks and both MCP calls")


asyncio.run(verify())
