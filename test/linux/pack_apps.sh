#!/usr/bin/env bash
# ビルド済みのカーネルを使い, /init (gui.c) と /bin/sh (sh.c) だけを新しくした kernel.bin を作る.
# カーネルはコンパイルしないので clang は要らない. 一度 make linux_hex (build.sh) を実行してあること.
# 使い方: TIMEBASE=39999599 test/linux/pack_apps.sh   -> $OUT/apps/39999599/kernel.bin (と kernel.hex)
#   新しい initramfs は fw_payload.bin の後ろの INITRD 番地に置き, dtb の chosen で場所を知らせる.
#   カーネルに組み込み済みの initramfs の後に展開されるので,同じ名前のファイルは新しい方になる.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${OUT:=$here/build}"
: "${TIMEBASE:=100000000}"
: "${JOBS:=$(nproc)}"
: "${OPENSBI_SRC:=$OUT/src/opensbi-1.7}"
INITRD=0x80800000 # カーネル (0x80200000 から約3MiB) と dtb (0x82200000) の間
image="$OUT/kernel/arch/riscv/boot/Image"
gen="$OUT/kernel/usr/gen_init_cpio"
for f in "$image" "$gen" "$OUT/nolibc/font_8x16.h" "$OPENSBI_SRC/Makefile"; do
  [ -e "$f" ] || { echo "$f が無い. 先に make linux_hex を実行してください" >&2; exit 1; }
done
if [ -z "${CROSS_COMPILE:-}" ]; then
  for p in /opt/riscv/bin/riscv64-unknown-elf- riscv64-unknown-elf- riscv64-linux-gnu-; do
    if command -v "${p}gcc" >/dev/null; then CROSS_COMPILE=$p; break; fi
  done
fi
export OUT CROSS_COMPILE
export INIT=gui
"$here/build_apps.sh"
dir="$OUT/apps/$TIMEBASE"
mkdir -p "$dir"
"$gen" "$OUT/initramfs.list" > "$dir/initrd.cpio"
size=$(stat -c %s "$dir/initrd.cpio")
hex() { printf '<0x0 0x%x>' "$1"; }
sed -e "s/timebase-frequency = <[0-9]*>;/timebase-frequency = <$TIMEBASE>;/" \
    -e "s/^    chosen {/&\n        linux,initrd-start = $(hex $((INITRD)));\n        linux,initrd-end = $(hex $((INITRD + size)));/" \
    "$here/platform.dts" > "$dir/platform.dts"
grep -q "timebase-frequency = <$TIMEBASE>;" "$dir/platform.dts" && grep -q "linux,initrd-end" "$dir/platform.dts" ||
  { echo "platform.dts を書き換えられない" >&2; exit 1; }
dtc -I dts -O dtb -o "$dir/platform.dtb" "$dir/platform.dts"
# OpenSBI は PIE でリンクするので, Linux 用のツールチェーンか LLVM を使う.
if command -v riscv64-linux-gnu-gcc >/dev/null; then tool=(CROSS_COMPILE=riscv64-linux-gnu-); else tool=(LLVM=1); fi
env -u CROSS_COMPILE make -C "$OPENSBI_SRC" O="$dir/opensbi" -j"$JOBS" PLATFORM=generic "${tool[@]}" \
    PLATFORM_RISCV_ISA=rv64ima_zicsr_zifencei FW_TEXT_START=0x80000000 \
    FW_FDT_PATH="$dir/platform.dtb" FW_PAYLOAD_PATH="$image" > "$dir/opensbi.log" 2>&1 ||
  { tail -20 "$dir/opensbi.log" >&2; exit 1; }
python3 - "$dir/opensbi/platform/generic/firmware/fw_payload.bin" "$dir/initrd.cpio" "$dir" $((INITRD - 0x80000000)) <<'PY'
import os, struct, sys
fw, cpio = (open(p, 'rb').read() for p in sys.argv[1:3])
out, off = sys.argv[3], int(sys.argv[4])
# カーネルの大きさ (bss を含む) は Image のヘッダにある. 0x200000 は payload の位置.
end = 0x200000 + struct.unpack_from('<Q', fw, 0x200000 + 16)[0]
assert len(fw) <= off and end <= off, 'カーネルが initramfs の場所に重なる'
d = fw.ljust(off, b'\0') + cpio
assert len(d) <= 0x2200000, 'initramfs が dtb の場所に重なる'
d += b'\0' * (-len(d) % 4)
for name, data in (('kernel.bin', d),
                   ('kernel.hex', ''.join(f'{w:08x}\n' for (w,) in struct.iter_unpack('<I', d)).encode())):
    with open(f'{out}/{name}.tmp', 'wb') as f:
        f.write(data)
    os.replace(f'{out}/{name}.tmp', f'{out}/{name}')
PY
echo "kernel.bin: $dir/kernel.bin ($(stat -c %s "$dir/kernel.bin") bytes, TIMEBASE=$TIMEBASE)"
