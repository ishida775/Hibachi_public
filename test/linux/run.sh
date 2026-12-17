#!/usr/bin/env bash
# RTL シミュレータで Linux を起動する. 使い方: test/linux/run.sh [最大サイクル]  (OUT, OBJ で出力先を変更可. 生成物は既定で test/linux/build 以下)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
: "${OUT:=$here/build}"
: "${OBJ:=$OUT/obj}"
limit=${1:-400000000}
if [ ! -x "$OBJ/VTop" ]; then
  verilator --cc --exe --build -j "$(nproc)" --threads 2 -O3 -CFLAGS "-O3 -march=native -DNDEBUG" \
    --x-assign fast --x-initial fast --noassert -Wall -Wno-fatal -Wno-UNDRIVEN -Wno-BLKSEQ -Wno-UNUSED \
    -I"$root/src" -DFPGA_COMPILE -DVERILATOR_COMPILE --top-module SimTop --prefix VTop --Mdir "$OBJ" \
    "$root"/src/*.sv "$root/src/ecdsa_accel.v" "$root"/sim/{SimTop,SimUart,MainMemory}.sv "$root/test/coremark/sim.cpp" > "$OUT/rtl_build.log" 2>&1
fi
mkdir -p "$OUT/run"
cp "$OUT/kernel.hex" "$root/src/pdtable.hex" "$root/src/pdtable.mem" "$OUT/run/"
cd "$OUT/run"
"$OBJ/VTop" "$limit" > console.log 2> simulation.log || true
tail -3 simulation.log
