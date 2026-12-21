#!/usr/bin/env python3
"""Hibachi Linux を QEMU で動かし,ウィンドウで遊ぶ. 使い方: play_qemu.py kernel.bin

画面は QEMU のメモリにあるフレームバッファを直接読む. キーとマウスは hid_input.tcl と同じ形式の
パケットにしてシリアルへ送る. コンソールの出力はこの端末に出る. TIMEBASE=10000000 (QEMU の周波数) で作った
kernel.bin を使うこと (make linux_play)."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tkinter as tk

from PIL import Image, ImageTk

WIDTH, HEIGHT = 640, 480
FB_OFFSET = 0x83f00000 - 0x80000000


def key_packet(code, value):
    return bytes((0xff, code >> 7 & 0x7f, code & 0x7f, value))


def abs_packet(buttons, x, y):
    x, y = min(max(x, 0), WIDTH - 1), min(max(y, 0), HEIGHT - 1)
    return bytes((0xfd, buttons, x >> 7, x & 0x7f, y >> 7, y & 0x7f))


class VM:
    def __init__(self, payload, tmp, stdout=None):
        self.ram = Path(tmp) / "ram"
        self.proc = subprocess.Popen(
            ["qemu-system-riscv64", "-machine", "virt,memory-backend=ram",
             "-object", f"memory-backend-file,id=ram,size=64M,mem-path={self.ram},share=on",
             "-m", "64M", "-bios", payload, "-display", "none", "-serial", "stdio", "-monitor", "none"],
            stdin=subprocess.PIPE, stdout=stdout)

    def send(self, data):
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def pixels(self):
        try:
            with self.ram.open("rb") as f:
                f.seek(FB_OFFSET)
                d = f.read(WIDTH * HEIGHT * 2)
        except FileNotFoundError:
            return None
        return d if len(d) == WIDTH * HEIGHT * 2 else None

    def image(self):
        d = self.pixels()
        return d and Image.frombytes("RGB", (WIDTH, HEIGHT), d, "raw", "BGR;16")

    def close(self):
        self.proc.terminate()
        self.proc.wait()


def main():
    with tempfile.TemporaryDirectory() as tmp:
        vm = VM(sys.argv[1], tmp)
        root = tk.Tk()
        root.title("Hibachi Linux  |  QEMU")
        root.resizable(False, False)
        photo = ImageTk.PhotoImage("RGB", (WIDTH, HEIGHT))
        screen = tk.Label(root, image=photo, borderwidth=0)
        screen.pack()
        state = {"last": None, "buttons": 0, "motion": None}
        release = {}  # X の自動リピートは「離す,押す」の組で来る. 離すのを少し待って見分ける.

        def send(data):
            try:
                vm.send(data)
            except OSError:
                pass  # QEMU が終わった. refresh() が閉じる

        def press(e):
            code = e.keycode - 8
            if not 0 < code < 256:
                return
            pending = release.pop(code, None)
            if pending:
                root.after_cancel(pending)
            send(key_packet(code, 2 if pending else 1))

        def up(e):
            code = e.keycode - 8
            if 0 < code < 256:
                def fire():
                    release.pop(code, None)
                    send(key_packet(code, 0))
                if code in release:
                    root.after_cancel(release[code])
                release[code] = root.after(15, fire)

        def flush_motion():
            x, y = state["motion"]
            state["motion"] = None
            send(abs_packet(state["buttons"], x, y))

        def motion(e):
            if state["motion"] is None:
                root.after(20, flush_motion)
            state["motion"] = (e.x, e.y)

        def button(e, down):
            if e.num in (4, 5):  # ホイール (相対のパケット)
                if down:
                    send(bytes((0xfe, state["buttons"], 64, 64, 65 if e.num == 4 else 63)))
                return
            bit = {1: 1, 2: 4, 3: 2}.get(e.num, 0)
            state["buttons"] = state["buttons"] | bit if down else state["buttons"] & ~bit
            send(abs_packet(state["buttons"], e.x, e.y))

        def refresh():
            if vm.proc.poll() is not None:
                root.destroy()
                return
            d = vm.pixels()
            if d and d != state["last"]:
                state["last"] = d
                photo.paste(Image.frombytes("RGB", (WIDTH, HEIGHT), d, "raw", "BGR;16"))
            root.after(25, refresh)

        root.bind("<KeyPress>", press)
        root.bind("<KeyRelease>", up)
        screen.bind("<Motion>", motion)
        screen.bind("<B1-Motion>", motion)
        screen.bind("<ButtonPress>", lambda e: button(e, True))
        screen.bind("<ButtonRelease>", lambda e: button(e, False))
        refresh()
        try:
            root.mainloop()
        finally:
            vm.close()


if __name__ == "__main__":
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]):
        sys.exit(__doc__)
    main()
