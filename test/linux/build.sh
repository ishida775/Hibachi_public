#!/usr/bin/env bash
# OpenSBI (fw_payload) + Linux (initramfs 込み) を C 拡張なしでビルドし, シミュレータが読む kernel.hex を作る.
# 使い方: test/linux/build.sh
#   ソース (LINUX_SRC, OPENSBI_SRC) を指定しなければ $OUT/src に公式 tarball を取得して展開する.
#   生成物はすべて $OUT (既定 test/linux/build, .gitignore 済み) 以下に置くので, git clean -fdX で消える.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${OUT:=$here/build}"
LINUX_VER=6.12
OPENSBI_VER=1.7
fetch() {  # fetch <url> <tarball 名> <展開後のディレクトリ名>
  local dir="$OUT/src"
  mkdir -p "$dir"
  if [ ! -d "$dir/$3" ]; then
    if [ ! -f "$dir/$2" ]; then
      curl -fL -o "$dir/$2.part" "$1"
      mv "$dir/$2.part" "$dir/$2"
    fi
    tar -xf "$dir/$2" -C "$dir"
  fi
}
if [ -z "${LINUX_SRC:-}" ]; then
  fetch "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$LINUX_VER.tar.xz" "linux-$LINUX_VER.tar.xz" "linux-$LINUX_VER"
  LINUX_SRC="$OUT/src/linux-$LINUX_VER"
fi
if [ -z "${OPENSBI_SRC:-}" ]; then
  fetch "https://github.com/riscv-software-src/opensbi/archive/refs/tags/v$OPENSBI_VER.tar.gz" "opensbi-$OPENSBI_VER.tar.gz" "opensbi-$OPENSBI_VER"
  OPENSBI_SRC="$OUT/src/opensbi-$OPENSBI_VER"
fi
: "${CROSS_COMPILE:=/opt/riscv/bin/riscv64-unknown-elf-}"
: "${JOBS:=$(nproc)}"
# [2026-12-15] FPUなし (COMMON_PARAMSのHAS_FPU=0) に合わせて F/D 拡張を使わない.
ISA=rv64ima_zicsr_zifencei
mkdir -p "$OUT/root"
# [2026-12-19] mtime は1サイクルに1進むので, timebase-frequency はCPUのクロック周波数にする.
#   既定はシミュレーション用の100MHz. KV260 では TIMEBASE=39999599 (COMMON_PARAMS の CLK_HZ) を指定する.
: "${TIMEBASE:=100000000}"
sed "s/timebase-frequency = <[0-9]*>;/timebase-frequency = <$TIMEBASE>;/" "$here/platform.dts" > "$OUT/platform.dts"
grep -q "timebase-frequency = <$TIMEBASE>;" "$OUT/platform.dts" || { echo "timebase-frequency を置き換えられない" >&2; exit 1; }
dtc -I dts -O dtb -o "$OUT/platform.dtb" "$OUT/platform.dts"
cat > "$OUT/initramfs.list" <<LIST
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
nod /dev/fb0 0600 0 0 c 29 0
nod /dev/tty0 0600 0 0 c 4 0
nod /dev/tty1 0600 0 0 c 4 1
dir /dev/input 0755 0 0
nod /dev/input/event0 0600 0 0 c 13 64
nod /dev/input/event1 0600 0 0 c 13 65
dir /proc 0755 0 0
file /init $OUT/root/init 0755 0 0
LIST
# [2026-12-19] UART経由のキーボード/マウスのドライバ (hibachi-hid.c) をカーネルに組み込む.
#   ソースツリーの drivers/input/misc にコピーし, Makefile に1行足す (何度実行しても同じ結果になる).
cp "$here/hibachi-hid.c" "$LINUX_SRC/drivers/input/misc/hibachi-hid.c"
grep -q "hibachi-hid.o" "$LINUX_SRC/drivers/input/misc/Makefile" ||
  echo 'obj-y += hibachi-hid.o' >> "$LINUX_SRC/drivers/input/misc/Makefile"
kernel=(make -C "$LINUX_SRC" O="$OUT/kernel" ARCH=riscv LLVM=1)
"${kernel[@]}" tinyconfig
"$LINUX_SRC/scripts/config" --file "$OUT/kernel/.config" \
    -e 64BIT -e MMU -d FPU -e NONPORTABLE -d EFI -d RISCV_ISA_C -d RISCV_ISA_V -d SMP \
    -e RISCV_SBI -e RISCV_SBI_V01 -e RISCV_TIMER -e PRINTK -e TTY \
    -e HVC_RISCV_SBI -e SERIAL_EARLYCON_RISCV_SBI \
    -e BINFMT_ELF -e BLK_DEV_INITRD -e DEVTMPFS -e DEVTMPFS_MOUNT \
    -d RISCV_PROBE_UNALIGNED_ACCESS -e RISCV_SLOW_UNALIGNED_ACCESS \
    -e FB -e FB_SIMPLE -e FB_DEVICE \
    -e INPUT -e INPUT_EVDEV -e INPUT_MISC \
    -e PROC_FS -e SYSFS \
    -e VT -e VT_CONSOLE -e FRAMEBUFFER_CONSOLE -e LOGO -e LOGO_LINUX_CLUT224 \
    --set-str INITRAMFS_SOURCE "$OUT/initramfs.list"
"${kernel[@]}" olddefconfig
grep -q "^CONFIG_RISCV_ISA_C=y" "$OUT/kernel/.config" && { echo "RISCV_ISA_C が有効のまま" >&2; exit 1; }
grep -q "^CONFIG_FPU=y" "$OUT/kernel/.config" && { echo "FPU が有効のまま" >&2; exit 1; }
# [2026-12-15] PROC_FSが無いとfbmem_init(fb_init_procfs)が失敗し,/dev/fb0のopenがENXIOになる.
for c in FB FB_SIMPLE FB_DEVICE PROC_FS SYSFS VT FRAMEBUFFER_CONSOLE LOGO INPUT INPUT_EVDEV INPUT_MISC SIFIVE_PLIC; do
  grep -q "^CONFIG_$c=y" "$OUT/kernel/.config" || { echo "CONFIG_$c が有効になっていない" >&2; exit 1; }
done
# [2026-12-15] /init は INIT=gui (既定) なら gui.c (fbconのコンソールの後にGUI画面を描く),
#   INIT=pattern なら init.S (テスト模様を書くだけ).
: "${INIT:=gui}"
if [ "$INIT" = pattern ]; then
  "${CROSS_COMPILE}gcc" -march=$ISA -mabi=lp64 -O2 -ffreestanding -nostdlib -static \
      -Wl,--build-id=none -Wl,--no-relax "$here/init.S" -o "$OUT/root/init"
else
  # カーネル付属の nolibc (libc無しでLinuxのシステムコールを呼ぶヘッダ) とuapiヘッダを置く.
  # (headers_standalone はソースツリー内でmakeするので使わず, uapiヘッダはO=のビルドディレクトリから入れる)
  mkdir -p "$OUT/nolibc"
  make -C "$LINUX_SRC/tools/include/nolibc" ARCH=riscv OUTPUT="$OUT/nolibc/" headers >/dev/null
  "${kernel[@]}" headers_install INSTALL_HDR_PATH="$OUT/nolibc/sysroot" >/dev/null
  # 文字はカーネルの 8x16 フォントを使う.
  python3 - "$LINUX_SRC/lib/fonts/font_8x16.c" "$OUT/nolibc/font_8x16.h" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
src = re.sub(r'/\*.*?\*/', '', src, flags=re.S)  # コメント中の 0x.. を除く
body = src[src.index('fontdata_8x16 = {'):]
body = body[body.index('FONTDATAMAX, 0 }'):]
b = re.findall(r'0x[0-9a-fA-F]{2}', body)[:4096]
assert len(b) == 4096
open(sys.argv[2], 'w').write('static const unsigned char font_8x16[4096] = {' + ','.join(b) + '};\n')
PY
  "${CROSS_COMPILE}gcc" -march=$ISA -mabi=lp64 -Os -ffreestanding -fno-stack-protector -fno-builtin \
      -nostdlib -static -Wl,--build-id=none -I "$OUT/nolibc/sysroot/include" -I "$OUT/nolibc" \
      -include nolibc.h "$here/gui.c" -lgcc -o "$OUT/root/init"
fi
"${kernel[@]}" -j"$JOBS" Image
make -C "$OPENSBI_SRC" O="$OUT/opensbi" -j"$JOBS" PLATFORM=generic LLVM=1 \
    PLATFORM_RISCV_ISA=$ISA FW_TEXT_START=0x80000000 \
    FW_FDT_PATH="$OUT/platform.dtb" FW_PAYLOAD_PATH="$OUT/kernel/arch/riscv/boot/Image"
bin="$OUT/opensbi/platform/generic/firmware/fw_payload.bin"
python3 - "$bin" "$OUT/kernel.hex" <<'PY'
import sys
d = open(sys.argv[1], 'rb').read()
open(sys.argv[2], 'w').write(''.join(f"{int.from_bytes(d[i:i+4].ljust(4, b'\0'), 'little'):08x}\n"
                                     for i in range(0, len(d), 4)))
PY
echo "kernel.hex: $OUT/kernel.hex ($(stat -c %s "$bin") bytes)"
