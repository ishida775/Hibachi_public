# bitstreamをkv260のpl側に書き込む

set script_dir [file normalize [file dirname [info script]]]
# [2026-12-19] プロジェクトは <ルート>/vivado/project_1 (make_project.tcl が作る場所).
set project_dir [file normalize [file join $script_dir .. .. vivado]]
set bitstream [file join $project_dir project_1 project_1.runs impl_1 design_1_wrapper.bit]

if {![file exists $bitstream]} {
	error "Bitstream not found: $bitstream"
}

open_hw_manager
connect_hw_server -url localhost:3121
open_hw_target

set hw_devices [get_hw_devices]
if {[llength $hw_devices] == 0} {
	error "No FPGA device found. Check the KV260 JTAG connection."
}

set hw_device [lindex $hw_devices 0]
current_hw_device $hw_device
refresh_hw_device $hw_device
set_property PROGRAM.FILE $bitstream $hw_device
program_hw_devices $hw_device
refresh_hw_device $hw_device

puts "Programmed $bitstream to $hw_device"

close_hw_target
disconnect_hw_server
close_hw_manager
