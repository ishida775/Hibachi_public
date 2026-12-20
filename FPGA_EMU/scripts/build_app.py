# [2026-12-19] Vitis の画面を使わずに,PS (A53) のローダ app を作る.
#
#   $ vitis -s FPGA_EMU/scripts/build_app.py [xsa] [workspace]   (どこで実行してもよい)
#
#   xsa       : 既定は <ルート>/vivado/build/hibachi.xsa (make_bitstream.tcl の出力)
#   workspace : 既定は <ルート>/vitis/ws
#
# platform (standalone, psu_cortexa53_0, xilffs 入り, PMU firmware 付き) と,
# vitis/src の ローダ / 表示 / USB HID ソース を入れた app_component を作ってビルドする.
# 出来た ELF は <workspace>/app_component/build/app_component.elf (ps_dram_initializer.tcl が読む).
# workspace の platform と app_component は毎回作り直す.
import os
import shutil
import sys

import vitis

repo = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
xsa = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.join(repo, "vivado", "build", "hibachi.xsa")
ws = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else os.path.join(repo, "vitis", "ws")
src = os.path.join(repo, "vitis", "src")
PLATFORM = "platform"
APP = "app_component"
DOMAIN = "standalone_psu_cortexa53_0"

if not os.path.isfile(xsa):
    sys.exit(f"XSA not found: {xsa} (make_bitstream.tcl を先に実行する)")

os.makedirs(ws, exist_ok=True)
for name in (PLATFORM, APP):
    path = os.path.join(ws, name)
    if os.path.isdir(path):
        print(f"remove old {path}")
        shutil.rmtree(path)

client = vitis.create_client()
try:
    client.set_workspace(ws)

    platform = client.create_platform_component(
        name=PLATFORM,
        hw_design=xsa,
        os="standalone",
        cpu="psu_cortexa53_0",
        domain_name=DOMAIN,
        is_pmufw_req=True,
    )
    # SDカードの kernel.bin を読むのに xilffs (FatFs) を使う. DisplayPort のドライバ
    # (dppsu / dpdma / avbuf) は XSA から自動で BSP に入る.
    platform.get_domain(DOMAIN).set_lib("xilffs")
    platform.build()

    xpfm = client.find_platform_in_repos(PLATFORM)
    app = client.create_app_component(name=APP, platform=xpfm, domain=DOMAIN, template="empty_application")
    app.import_files(from_loc=src, files=["main.c", "display.c", "display.h", "usb_hid.c", "usb_hid.h", "hid_report.h"], dest_dir_in_cmp="src")
    app.build()
finally:
    vitis.dispose()

elf = os.path.join(ws, APP, "build", APP + ".elf")
if not os.path.isfile(elf):
    sys.exit(f"build failed: {elf} not found")
print(f"OK: {elf}")
