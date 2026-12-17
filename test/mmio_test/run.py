"""Exercise the shared MMIO wiring with an RV64 program and a UART byte."""
from pathlib import Path
import os
import select
import shutil
import time
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
sim = root / "sim"
obj = os.environ.get("VERILATOR_OBJ_DIR", "obj_dir")
subprocess.run(["make", "-C", sim, "compile", f"VERILATOR_OBJ_DIR={obj}"], check=True)
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    (work / "log").mkdir()
    for name in ("pdtable.hex", "pdtable.mem"):
        shutil.copy(root / "src" / name, work)
    subprocess.run(["riscv64-unknown-elf-gcc", "-nostdlib", "-march=rv64i", "-mabi=lp64",
                    "-Ttext=0x80000000", "-o", work / "test.elf",
                    Path(__file__).with_name("smoke.S")], check=True)
    subprocess.run(["riscv64-unknown-elf-objcopy", "-O", "binary", work / "test.elf", work / "test.bin"], check=True)
    data = (work / "test.bin").read_bytes()
    (work / "kernel.hex").write_text("".join(
        f"{int.from_bytes(data[i:i+4], 'little'):08x}\n" for i in range(0, len(data), 4)))
    with subprocess.Popen([sim / obj / "VTop"], cwd=work, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        try:
            proc.stdin.write(b"Z")
            proc.stdin.flush()
            out = b""
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if not select.select([proc.stdout], [], [], 0.2)[0]:
                    continue
                chunk = os.read(proc.stdout.fileno(), 4096)
                if not chunk:
                    break
                out = (out + chunk)[-4096:]
                if b"OK\n" in out:
                    print("PASS UART RX/TX, PLIC claim/complete, ECDSA modular multiplication")
                    break
            else:
                raise SystemExit(f"MMIO smoke test timed out: {out[-1024:]!r}")
            if b"OK\n" not in out:
                raise SystemExit(f"MMIO smoke test failed: {out[-1024:]!r}")
        finally:
            proc.terminate()
