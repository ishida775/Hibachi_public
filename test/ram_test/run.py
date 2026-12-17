#!/usr/bin/env python3
"""Check RAM collision, idle output hold, and multiwriter priority."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
sources = [root / "test/ram_test/ram_hold_tb.sv"] + [
    root / "src" / name for name in
    ("LVTRAM.sv", "ram_1r1w_bram.sv", "ram_1r1w_lutram.sv")
]
with tempfile.TemporaryDirectory(prefix="hibachi-ram-") as tmp:
    for mode, flags in (("bram", ["-DFPGA_COMPILE"]), ("lutram", ["-DFPGA_COMPILE", "-GUSE_BRAM=0"]),
                        ("asic", ["-DASIC_COMPILE"])):
        obj = Path(tmp) / mode
        command = ["verilator", "--binary", "--timing", "--assert", "-j", "2",
                   "-Wno-fatal", f"-I{root / 'src'}", "--top-module", "ram_hold_tb",
                   "--Mdir", str(obj), *flags, *map(str, sources)]
        result = subprocess.run(command, cwd=root, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode:
            raise SystemExit(result.stdout)
        print(f"{mode}:", flush=True)
        for scenario in range(4):
            subprocess.run([str(obj / "Vram_hold_tb"), f"+scenario={scenario}"],
                           cwd=tmp, check=True)
    obj = Path(tmp) / "masked"
    subprocess.run(["verilator", "--binary", "--timing", "--assert", "-j", "2",
                    "-Wno-fatal", f"-I{root / 'src'}", "--top-module", "masked_hold_tb",
                    "--Mdir", str(obj), str(root / "test/ram_test/masked_hold_tb.sv"),
                    str(root / "src/LVTRAM_MASKED.sv")], cwd=root, check=True,
                   stdout=subprocess.DEVNULL)
    subprocess.run([str(obj / "Vmasked_hold_tb")], cwd=tmp, check=True)
