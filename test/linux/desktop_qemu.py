#!/usr/bin/env python3
"""Run Hibachi's OpenSBI payload and publish completed fbdev frames to Tk."""
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import tempfile

WIDTH, HEIGHT = 640, 480
FB_OFFSET = 0x83f00000 - 0x80000000


def snapshot(memory, expected):
    with memory.open("rb") as ram:
        ram.seek(FB_OFFSET)
        pixels = ram.read(WIDTH * HEIGHT * 2)
    img = bytearray(b"P6\n640 480\n255\n")
    h = 2166136261
    for (p,) in struct.iter_unpack("<H", pixels):
        h = ((h ^ p) * 16777619) & 0xffffffff
        r, g, b = p >> 11, (p >> 5) & 63, p & 31
        img.extend(((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)))
    if h != expected:
        raise ValueError(f"framebuffer {h:08x}, expected {expected:08x}")
    Path("gui.tmp").write_bytes(img)
    os.replace("gui.tmp", "gui.ppm")


def run(payload):
    with tempfile.TemporaryDirectory() as tmp:
        memory = Path(tmp) / "ram"
        cmd = ["qemu-system-riscv64", "-machine", "virt,memory-backend=ram",
               "-object", f"memory-backend-file,id=ram,size=64M,mem-path={memory},share=on",
               "-m", "64M", "-bios", payload, "-display", "none",
               "-serial", "stdio", "-monitor", "none"]
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as vm:
            try:
                for line in vm.stdout:
                    sys.stdout.buffer.write(line)
                    sys.stdout.buffer.flush()
                    if b"HIBACHI GUI FAILED" in line:
                        raise RuntimeError(line)
                    if b"HIBACHI GUI drawn hash=" in line:
                        snapshot(memory, int(line.split(b"hash=")[-1], 16))
                        command = sys.stdin.buffer.readline()
                        if not command:
                            return
                        vm.stdin.write(command)
                        vm.stdin.flush()
                raise RuntimeError("QEMU stopped")
            finally:
                vm.terminate()


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        run(sys.argv[1])
    except Exception:
        print("FAIL", file=sys.stderr)
        raise
