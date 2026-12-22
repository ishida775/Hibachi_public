#!/usr/bin/env python3
"""Check RAM collision, idle output hold, and multiwriter priority."""
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import ThreadPoolExecutor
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
                    "--Mdir", str(obj), "-DFPGA_COMPILE", str(root / "test/ram_test/masked_hold_tb.sv"),
                    str(root / "src/ram_1r1w_bram.sv")], cwd=root, check=True,
                   stdout=subprocess.DEVNULL)
    subprocess.run([str(obj / "Vmasked_hold_tb")], cwd=tmp, check=True)

    # ASIC で SRAM マクロに差し替わる大きさ (幅, 深さ, マスク付きか, 使うはずのマクロ).
    def check_sram(case):
        width, depth, masked, macro = case
        obj = Path(tmp) / f"sram_{width}_{depth}_{masked}"
        common = ["verilator", "-Wno-fatal", f"-I{root / 'src'}", "-DASIC_COMPILE",
                  "--top-module", "sram_swap_tb", "--timing", "--assert",
                  f"-GW={width}", f"-GD={depth}", f"-GUSE_MASKED={masked}", "--Mdir", str(obj),
                  *map(str, [root / "test/ram_test/sram_swap_tb.sv", *sorted((root / "ASIC/src").glob("sram_*.sv")),
                             root / "src/ram_1r1w_bram.sv", root / "src/LVTRAM_MASKED.sv",
                             *sources[1:2], root / "src/ram_1r1w_lutram.sv"])]
        subprocess.run([*common, "--binary", "--trace", "-j", "1"], cwd=root, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if macro and not any(f"g_{macro}" in f.read_text(errors="ignore") for f in obj.glob("*.cpp")):
            raise SystemExit(f"{width}x{depth} does not use {macro}")
        return subprocess.run([str(obj / "Vsram_swap_tb")], cwd=tmp, check=True, text=True,
                              stdout=subprocess.PIPE).stdout.splitlines()[0] + f" {macro}"

    cases = [(19, 8, 1, ""), (50, 64, 1, ""),
             (64, 96, 0, "sram_64_128"), (64, 96, 1, "sram_64_128"),
             (64, 160, 0, "sram_64_256"), (64, 160, 1, "sram_64_256"),
             (64, 1024, 0, "sram_64_1024"), (50, 256, 0, "sram_64_256"), (20, 128, 0, "sram_64_128"),
             (19, 256, 1, "sram_32_256"), (50, 256, 1, "sram_64_256"),
             (19, 256, 0, "sram_32_256"), (26, 256, 0, "sram_32_256"),
             (64, 1024, 1, "sram_64_1024"), (128, 256, 1, "sram_64_256"), (64, 128, 1, "sram_64_128")]
    with ThreadPoolExecutor(4) as pool:
        for line in pool.map(check_sram, cases):
            print(line)
