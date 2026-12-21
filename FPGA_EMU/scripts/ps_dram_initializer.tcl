# 制作したappをkv260に書き込むスクリプト

# [2026-12-19] どこで実行しても,<ルート>/vivado/project_1 と <ルート>/vitis/ws を使う.
set root_dir [file normalize [file join [file dirname [info script]] .. ..]]

connect

# [2026-12-20] 前回のローダ(A53)が動いたまま psu_init でDDRやクロックを設定し直すと,
# A53がメモリアクセスの途中で固まって stop できなくなる. 先にA53をリセットしておく.
# (電源投入直後はA53が動いていないので失敗してもよい)
targets -set -nocase -filter {name =~ "Cortex-A53 #0"}
if {[catch {rst -processor -clear-registers} msg]} { puts "A53: initial reset: $msg" }
after 500

targets -set -nocase -filter {name =~ "PSU"}

source [file join $root_dir vivado build psu_init.tcl]

source [file join $root_dir FPGA_EMU scripts usb_init.tcl]
set ::hibachi_usb_file [file join $root_dir vivado usb_init.log]
hibachi_usb_log "=== [clock format [clock seconds]] ==="
set usb_settings [hibachi_psu_init]
hibachi_usb_status after_psu_init
after 1000

psu_ps_pl_isolation_removal
after 1000

psu_ps_pl_reset_config
after 1000

psu_post_config
after 1000
hibachi_finish_usb $usb_settings
hibachi_usb_status after_post_config

# A53 #0 を選ぶ。ここを1行で入力する
targets -set -nocase -filter {name =~ "Cortex-A53 #0"}

# 念のため現在target確認
targets

# A53を停止/リセット (止められなくてもリセットで止まるので続ける)
if {[catch {stop} msg]} { puts "stop: $msg (continue with reset)" }
after 1000
rst -processor -clear-registers
after 1000

# 通常は XSDB のキャッシュ同期を使う。EDITR 経由の同期だけが失敗した場合に限り、
# コアを再度リセットして停止状態に保ち、実行前に ELF 全体を転送し直す。
set elf [file join $root_dir vitis ws app_component build app_component.elf]
if {[catch {dow $elf} msg opts]} {
    if {![string match -nocase "*Cannot flush CPU cache*EDITR timeout*" $msg]} {
        return -options $opts $msg
    }
    puts "A53: EDITR timeout during cache sync. Resetting halted CPU and retrying ELF download."
    rst -processor -stop -clear-registers
    after 1000
    dow -bypass-cache-sync $elf
}
hibachi_usb_status before_loader
con
puts "A53: loader started. Check PS UART at 115200 baud."
