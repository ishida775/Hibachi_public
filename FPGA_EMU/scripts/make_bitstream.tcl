# 作成したプロジェクトファイル.xprからbitstream及び.xsaを作成

# [2026-12-19] どこで実行しても <ルート>/vivado/project_1 を使い, <ルート>/vivado/build/hibachi.xsa に書く.
set root_dir [file normalize [file join [file dirname [info script]] .. ..]]
set vivado_dir [file join $root_dir vivado]
open_project [file join $vivado_dir project_1 project_1.xpr]
source [file join $root_dir FPGA_EMU scripts usb_host.tcl]
open_bd_design [get_files design_1.bd]
set ps [get_bd_cells zynq_ultra_ps_e_0]
set changed [hibachi_enable_usb $ps]
if {[get_property CONFIG.PSU__CRL_APB__PL0_REF_CTRL__SRCSEL $ps] ne "RPLL" ||
    [get_property CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ $ps] != 40} {
    set_property -dict [list CONFIG.PSU__CRL_APB__PL0_REF_CTRL__SRCSEL RPLL CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ 40] $ps
    set changed 1
}
if {$changed} {
    validate_bd_design
    save_bd_design
    generate_target all [get_files design_1.bd]
}

# [2026-12-20] RTLを変えたあとに流し直してもよいように,前回の結果を消してから作る.
# [2026-12-20] Hibachi本体(TopWrapper)はブロックデザインのOOCラン(design_1_TopWrapper_0_0_synth_1)で
# 合成されるため, synth_1をリセットしただけでは古いdcpが使い回され, RTLの変更が反映されない.
# TopWrapperのOOCランも必ずリセットする.
foreach r [get_runs -quiet *TopWrapper*_synth_1] {
    puts "reset OOC run: $r"
    reset_run $r
}
reset_run synth_1
reset_run impl_1

set_property strategy Performance_Explore [get_runs impl_1]
launch_runs synth_1 -jobs 8
wait_on_run synth_1

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1

open_run impl_1

set period [get_property PERIOD [get_clocks clk_pl_0]]
if {abs($period - 25.0) > 0.001} {error "Unexpected PL0 clock period: $period ns"}
set wns [get_property SLACK [get_timing_paths -setup -max_paths 1]]
set whs [get_property SLACK [get_timing_paths -hold -max_paths 1]]
puts "PL0 period=$period ns, WNS=$wns, WHS=$whs"
if {![string is double -strict $wns] || ![string is double -strict $whs] || $wns < 0 || $whs < 0} {error "Timing failed. Do not program this bitstream."}
file mkdir [file join $vivado_dir build]

write_hw_platform \
    -fixed \
    -include_bit \
    -force \
    [file join $vivado_dir build hibachi.xsa]

# 負のスラックでも Vivado は .bit を生成できる。書き込みには検証済みの組だけを渡す。
set impl_dir [get_property DIRECTORY [get_runs impl_1]]
file copy -force [file join $impl_dir design_1_wrapper.bit] [file join $vivado_dir build hibachi.bit]
file copy -force [file join $vivado_dir project_1 project_1.gen sources_1 bd design_1 ip design_1_zynq_ultra_ps_e_0_0 psu_init.tcl] [file join $vivado_dir build psu_init.tcl]
file copy -force [file join $impl_dir design_1_wrapper_timing_summary_routed.rpt] [file join $vivado_dir build timing.rpt]
