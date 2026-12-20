# 作成したプロジェクトファイル.xprからbitstream及び.xsaを作成

# [2026-12-19] どこで実行しても <ルート>/vivado/project_1 を使い, <ルート>/vivado/build/hibachi.xsa に書く.
set root_dir [file normalize [file join [file dirname [info script]] .. ..]]
set vivado_dir [file join $root_dir vivado]
open_project [file join $vivado_dir project_1 project_1.xpr]
source [file join $root_dir FPGA_EMU scripts usb_host.tcl]
open_bd_design [get_files design_1.bd]
if {[hibachi_enable_usb [get_bd_cells zynq_ultra_ps_e_0]]} {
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

launch_runs synth_1 -jobs 8
wait_on_run synth_1

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1

open_run impl_1

file mkdir [file join $vivado_dir build]

write_hw_platform \
    -fixed \
    -include_bit \
    -force \
    [file join $vivado_dir build hibachi.xsa]