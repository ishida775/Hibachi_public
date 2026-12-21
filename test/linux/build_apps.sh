#!/usr/bin/env bash
# initramfs に入れるプログラム (/init = gui.c, /bin/sh = sh.c) とその一覧 initramfs.list を $OUT に作る.
# build.sh と pack_apps.sh から呼ばれる. $OUT/nolibc (build.sh が作る) が要る. INIT は build.sh を見ること.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${OUT:=$here/build}"
: "${CROSS_COMPILE:=/opt/riscv/bin/riscv64-unknown-elf-}"
: "${INIT:=gui}"
cflags=(-march=rv64ima_zicsr_zifencei -mabi=lp64 -ffreestanding -nostdlib -static -Wl,--build-id=none)
nolibc=(-Wall -Wextra -fno-stack-protector -fno-builtin -I "$OUT/nolibc/sysroot/include" -I "$OUT/nolibc" -include nolibc.h)
mkdir -p "$OUT/root"
if [ "$INIT" = pattern ]; then
  "${CROSS_COMPILE}gcc" "${cflags[@]}" -O2 -Wl,--no-relax "$here/init.S" -o "$OUT/root/init"
else
  "${CROSS_COMPILE}gcc" "${cflags[@]}" -O2 "${nolibc[@]}" "$here/gui.c" -lgcc -o "$OUT/root/init"
  "${CROSS_COMPILE}gcc" "${cflags[@]}" -Os "${nolibc[@]}" "$here/sh.c" -lgcc -o "$OUT/root/sh"
fi
cat > "$OUT/initramfs.list" <<LIST
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
nod /dev/null 0666 0 0 c 1 3
nod /dev/zero 0666 0 0 c 1 5
nod /dev/tty 0666 0 0 c 5 0
nod /dev/ptmx 0666 0 0 c 5 2
nod /dev/fb0 0600 0 0 c 29 0
nod /dev/tty0 0600 0 0 c 4 0
nod /dev/tty1 0600 0 0 c 4 1
dir /dev/pts 0755 0 0
dir /dev/input 0755 0 0
nod /dev/input/event0 0600 0 0 c 13 64
nod /dev/input/event1 0600 0 0 c 13 65
dir /proc 0755 0 0
dir /tmp 0777 0 0
dir /bin 0755 0 0
file /init $OUT/root/init 0755 0 0
LIST
[ "$INIT" = pattern ] || echo "file /bin/sh $OUT/root/sh 0755 0 0" >> "$OUT/initramfs.list"
