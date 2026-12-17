#!/usr/bin/env python3
"""[2026-12-09] F/D拡張のシステムテスト.

fp_test.c を QEMU(qemu-system-riscv64 -machine virt) と RTL(Verilator) で実行し,出力を比べる.
RTLのシミュレータは test/coremark/sim.cpp を使う(COREMARK_EXIT の行で終了する).

例:
  python3 test/fp_test/run_fp_test.py --obj-dir /tmp/fp_obj --output /tmp/fp_out
  python3 test/fp_test/run_fp_test.py --obj-dir /tmp/fp_obj --output /tmp/fp_out --no-rtl-build
"""
import argparse
import difflib
import subprocess
import sys
from pathlib import Path

# リポジトリの最上位.
ROOT = Path(__file__).resolve().parents[2]
# ツールチェイン.
CC = "/opt/riscv/bin/riscv64-unknown-elf-gcc"
OBJCOPY = "/opt/riscv/bin/riscv64-unknown-elf-objcopy"
OBJDUMP = "/opt/riscv/bin/riscv64-unknown-elf-objdump"
QEMU = "qemu-system-riscv64"


def run(cmd, log, cwd=None):
    """コマンドを実行し,出力をlogへ追記する."""
    with open(log, "a") as f:
        f.write("$ " + " ".join(map(str, cmd)) + "\n")
        f.flush()
        subprocess.run(list(map(str, cmd)), cwd=cwd, stdout=f, stderr=subprocess.STDOUT, check=True)


def main():
    # 引数.
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--output", type=Path, default=Path("/tmp/suiu_fp_test"))
    ap.add_argument("--obj-dir", type=Path, default=Path("/tmp/suiu_fp_test_obj"))
    ap.add_argument("--rtl-dir", type=Path, default=ROOT / "src")
    ap.add_argument("--no-rtl-build", action="store_true", help="obj-dir の既存シミュレータを使う")
    ap.add_argument("--max-cycles", type=int, default=200000000)
    ap.add_argument("--n-per-rm", type=int, default=120, help="命令・丸めモードごとの試行回数")
    ap.add_argument("--verbose", action="store_true", help="全ての結果を出力する(-DVERBOSE)")
    ap.add_argument("--skip-ops", action="store_true", help="命令ごとのテストを飛ばす(-DSKIP_OPS)")
    ap.add_argument("--verbose-op", type=int, help="n番目の命令の結果だけを出力する(-DVERBOSE_OP=n)")
    args = ap.parse_args()

    # 作業ディレクトリ.
    out = args.output.resolve()
    (out / "log").mkdir(parents=True, exist_ok=True)
    src = ROOT / "test/fp_test"
    rtl_dir = args.rtl_dir.resolve()
    build_log = out / "build.log"
    build_log.write_text("")

    # テストプログラムのビルド(QEMU用とRTL用は終了処理だけが違う).
    flags = ["-O2", "-march=rv64imafd_zicsr_zifencei", "-mabi=lp64d", "-mcmodel=medany", "-ffreestanding",
             "-fno-builtin", "-fno-common", "-fno-pic", "-fno-stack-protector", "-mno-relax", "-nostdlib", "-g",
             "-Wl,--no-relax", "-Wl,-T," + str(src / "link.ld"), f"-DN_PER_RM={args.n_per_rm}"]
    if args.verbose:
        flags.append("-DVERBOSE")
    if args.skip_ops:
        flags.append("-DSKIP_OPS")
    if args.verbose_op is not None:
        flags.append(f"-DVERBOSE_OP={args.verbose_op}")
    for kind in ["qemu", "rtl"]:
        extra = ["-DQEMU"] if kind == "qemu" else []
        run([CC, *flags, *extra, "-o", out / f"fp_{kind}.elf", src / "start.S", src / "fp_test.c", "-lgcc"],
            build_log)
    with open(out / "fp_rtl.disasm", "w") as f:
        subprocess.run([OBJDUMP, "-d", out / "fp_rtl.elf"], stdout=f, check=True)
    run([OBJCOPY, "-O", "binary", out / "fp_rtl.elf", out / "fp_rtl.bin"], build_log)
    data = (out / "fp_rtl.bin").read_bytes()
    (out / "kernel.hex").write_text("".join(
        f"{int.from_bytes(data[i:i+4].ljust(4, bytes([0])), 'little'):08x}\n" for i in range(0, len(data), 4)))
    for name in ["pdtable.hex", "pdtable.mem"]:
        if (rtl_dir / name).is_file():
            (out / name).write_bytes((rtl_dir / name).read_bytes())

    # QEMU.
    print("Running QEMU", flush=True)
    q = subprocess.run([QEMU, "-machine", "virt", "-bios", "none", "-nographic", "-m", "128M",
                        "-kernel", str(out / "fp_qemu.elf")], stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, timeout=600)
    qemu_text = q.stdout.decode(errors="replace").replace("\r", "")
    (out / "qemu.log").write_text(qemu_text)

    # RTL.
    if not args.no_rtl_build:
        print("Building RTL simulator", flush=True)
        rtl_sources = sorted(rtl_dir.glob("*.sv")) + [rtl_dir / "ecdsa_accel.v"]
        rtl_sources += [ROOT / "sim" / name for name in ("SimTop.sv", "SimUart.sv", "MainMemory.sv")]
        run(["verilator", "--cc", "--exe", "--build", "-j", "8", "--threads", "2", "-O3",
             "-CFLAGS", "-O3 -march=native -mtune=native -DNDEBUG", "--x-assign", "fast",
             "--x-initial", "fast", "--noassert", "-Wall", "-Wno-fatal", "-Wno-UNDRIVEN",
             "-Wno-BLKSEQ", "-Wno-UNUSED", "-I" + str(rtl_dir), "-DFPGA_COMPILE", "-DVERILATOR_COMPILE",
             "--top-module", "SimTop", "--prefix", "VTop", "--Mdir", str(args.obj_dir.resolve()),
             *map(str, rtl_sources), str(ROOT / "test/coremark/sim.cpp")], out / "rtl_build.log")
    print("Running RTL", flush=True)
    with open(out / "rtl.log", "w") as console, open(out / "simulation.log", "w") as log:
        status = subprocess.run([str(args.obj_dir.resolve() / "VTop"), str(args.max_cycles)], cwd=out,
                                stdout=console, stderr=log).returncode
    rtl_text = (out / "rtl.log").read_text(errors="replace")

    # 比較(テストの出力行だけ).
    def lines(t):
        keep = ("FP_TEST", "OP ", "LDST_CSR", "CHAIN", "FS_OFF", "COREMARK_EXIT", "TRAP")
        if args.verbose or args.verbose_op is not None:
            return [x for x in t.splitlines() if x.strip() and not x.startswith("[")]
        return [x for x in t.splitlines() if x.startswith(keep)]
    ql, rl = lines(qemu_text), lines(rtl_text)
    diff = list(difflib.unified_diff(ql, rl, "qemu", "rtl", lineterm=""))
    (out / "diff.txt").write_text("\n".join(diff) + "\n")
    ok = not diff and status == 0 and any(x.startswith("FP_TEST done") for x in rl)
    print(f"qemu lines={len(ql)} rtl lines={len(rl)} rtl_exit={status} diff_lines={len(diff)}")
    print("PASS" if ok else "FAIL")
    print("Logs:", out)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
