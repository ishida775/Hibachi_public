proc hibachi_usb_log {line} {
    puts $line
    if {[info exists ::hibachi_usb_file]} {
        if {[catch {
            set fd [open $::hibachi_usb_file a]
            try {puts $fd $line} finally {close $fd}
        } msg]} {
            puts "USB0 log unavailable: $msg"
            unset ::hibachi_usb_file
        }
    }
}

proc hibachi_usb_status {phase} {
    if {[catch {mrd -force -value 0xFF5E023C} rst]} {
        hibachi_usb_log "USB0: $phase reset read failed: $rst"
    } else {
        hibachi_usb_log [format "USB0: %s reset=0x%08X USB0_mask=0x%03X" $phase $rst [expr {$rst & 0x540}]]
    }
}

# Vivado 2024.2 の psu_init.tcl は USB0 reset 解除直後に DWC3 を読み、
# PHY の起動が遅い場合などに DAP エラーで PS 全体の初期化が途中で止まる。
# USB0 設定と DP Lane1 のロック待ちを分離する。生成ファイルは変更しない。
proc hibachi_psu_init {} {
    global psu_resetout_init_data
    set original $psu_resetout_init_data
    set rest {}
    set usb {}
    set check_dp 0
    set lane2 0
    foreach line [split $original "\n"] {
        if {[regexp -nocase {^\s*mask_write\s+0xfe20(c200|c630|c11c|c12c)\s+} $line]} {
            lappend usb [string trim $line]
        } elseif {[regexp -nocase {^\s*mask_poll\s+0xfd4063e4\s+0x0*10\s*$} $line]} {
            # KV260 の GT Lane1 は DisplayPort 専用。DDR 等の poll はそのまま残す。
            set check_dp 1
        } elseif {[regexp -nocase {^\s*mask_poll\s+0xfd40a3e4\s+0x0*10\s*$} $line]} {
            set lane2 1
        } else {
            lappend rest $line
        }
    }
    if {![llength $usb] && !$check_dp} {
        psu_init
        return {}
    }
    set saved [configparams force-mem-accesses]
    try {
        set psu_resetout_init_data [join $rest "\n"]
        psu_init
        configparams force-mem-accesses 1
        return [list $usb $lane2 $check_dp]
    } finally {
        set psu_resetout_init_data $original
        configparams force-mem-accesses $saved
    }
}

# DATA は出力ラッチ、DATA_RO は入力。基板側のリセット出力そのものは読めない。
proc hibachi_mio44_sample {phase} {
    set fields {}
    foreach {name addr bit} {
        tri 0xFF180208 12 dir 0xFF0A0244 18 oe 0xFF0A0248 18
        out 0xFF0A0044 18 in 0xFF0A0064 18
    } {
        set value [expr {([mrd -force -value $addr] >> $bit) & 1}]
        lappend fields "$name=$value"
    }
    hibachi_usb_log "USB0: MIO44 $phase [join $fields]"
    return $value
}

# KV260 Rev.B の slg_delay (zynqmp-sck-kv-g-revB.dtso) は MIO44 active-low。
# PS GPIO bank1 は MIO26 から始まるため bit18。MSW の bit2 だけを書き換える。
proc hibachi_reset_usb_hub {} {
    if {[mrd -force -value 0xFF1800B0] & 0xfe} {
        error "MIO44 is not GPIO"
    }
    hibachi_mio44_sample before
    mwr -force 0xFF0A000C 0xFFFB0000
    try {
        mask_write 0xFF0A0244 0x40000 0x40000
        mask_write 0xFF0A0248 0x40000 0x40000
        # GPIO 出力有効化後に再度 Low を設定し、MIO44 のみ三態を解除。
        mask_write 0xFF180208 0x1000 0
        mwr -force 0xFF0A000C 0xFFFB0000
        after 20
        set low [hibachi_mio44_sample asserted]
    } finally {
        mwr -force 0xFF0A000C 0xFFFB0004
    }
    after 100
    set high [hibachi_mio44_sample released]
    hibachi_usb_log "USB0: MIO44 hub reset asserted=$low released=$high (expected 0/1)"
}

# PMU_GLOBAL.PWR_STATE は PS 内部の電源状態。外部ポートの VBUS とは別。
# Xilinx PMUFW の USB0S (LPD_SLCR.ISO_AIBAXI_REQ/ACK bit22) のみ対象にする。
proc hibachi_usb_path {} {
    set power [expr {([mrd -force -value 0xFFD80100] >> 20) & 1}]
    set req [expr {([mrd -force -value 0xFF413030] >> 22) & 1}]
    set ack [expr {([mrd -force -value 0xFF413040] >> 22) & 1}]
    hibachi_usb_log "USB0: PS power=$power AXI isolation req=$req ack=$ack"
    if {!$power} {
        # USB0 のみを要求する。書き込み専用の TRIG は read-modify-write しない。
        mwr -force 0xFFD80118 0x100000
        mwr -force 0xFFD80120 0x100000
        for {set i 0} {$i < 50} {incr i} {
            after 10
            if {[mrd -force -value 0xFFD80100] & 0x100000} {break}
        }
        if {$i == 50} {error "USB0 power-up timeout"}
        hibachi_usb_log "USB0: PS power on after PMU request"
        set req [expr {([mrd -force -value 0xFF413030] >> 22) & 1}]
    }
    if {$req} {
        mask_write 0xFF413030 0x400000 0
        hibachi_usb_log "USB0: cleared USB0S AXI isolation request"
    }
    if {$req || $ack || !$power} {
        for {set i 0} {$i < 50} {incr i} {
            after 10
            if {!([mrd -force -value 0xFF413040] & 0x400000)} {
                hibachi_usb_log "USB0: AXI isolation ack=0"
                return
            }
        }
        error "USB0S AXI isolation timeout"
    }
}

# PS-PL isolation 解除と post_config が完了してから GT と USB を確認する。
proc hibachi_finish_usb {settings} {
    if {![llength $settings]} {return}
    lassign $settings usb lane2 check_dp
    set saved [configparams force-mem-accesses]
    try {
        configparams force-mem-accesses 1
        if {$check_dp} {hibachi_wait_dp_pll}
        if {[llength $usb]} {
            if {[catch {hibachi_usb_path} msg]} {
                hibachi_usb_log "USB0: power/isolation check failed: $msg"
                mask_write 0xFF5E023C 0x140 0x140
                if {([mrd -force -value 0xFF5E023C] & 0x140) != 0x140} {error "USB0 reset failed"}
                return
            }
            if {[catch {hibachi_reset_usb_hub} msg]} {
                hibachi_usb_log "USB0: hub reset failed: $msg"
            }
            hibachi_init_usb0 $usb $lane2
        }
    } finally {
        configparams force-mem-accesses $saved
    }
}

# USB0 (ULPI) は GT Lane1 を使用しない。映像だけが遅れた場合は A53 でも再確認する。
proc hibachi_wait_dp_pll {} {
    for {set i 0} {$i < 50} {incr i} {
        set value [mrd -force -value 0xFD4063E4]
        if {$value & 0x10} {
            hibachi_usb_log "DP: Lane1 PLL locked"
            return
        }
        after 20
    }
    puts "WARNING: DP Lane1 PLL unlocked (0xFD4063E4=$value). Continuing PS startup."
}

proc hibachi_init_usb0 {usb {lane2 0}} {
    set attempt 0
    set fallback 0
    foreach delay {100 250 500} {
        incr attempt
        set stage reset
        if {![catch {
            if {$attempt > 1} {
                # 3回目は生成された psu_resetin/resetout の USB0 部分を再実行。
                # APB リセットで消える 構成ごとの PIPE 設定をコア解除前に戻す。
                if {$attempt == 3} {
                    if {$fallback} {
                        hibachi_usb_log "USB0: Lane2 unlocked, trying USB2 suspend clock"
                        set lane2 0
                    }
                    hibachi_usb_log "USB0: retry with APB reset and PIPE setup"
                    mask_write 0xFF5E023C 0x540 0x540
                    after 5
                    mask_write 0xFF5E023C 0x400 0
                    after 5
                    set stage PIPE
                    # USB3 は GT Lane2、USB2 専用構成は suspend clock。
                    foreach addr {0xFF9D0080 0xFF9D007C} value [list 1 [expr {!$lane2}]] {
                        mask_write $addr 1 $value
                        if {([mrd -force -value $addr] & 1) != $value} {
                            error "PIPE readback failed at $addr"
                        }
                    }
                }
                # KV260 の USB0 PHY は MODE[1] でリセットする。Vivado の Boot Pin
                # シーケンスに合わせ、他のモードピンは変更しない。
                set stage PHY
                hibachi_usb_log "USB0: resetting external ULPI PHY (MODE1)"
                mask_write 0xFF5E0250 0x202 0x002
                after 5
                mask_write 0xFF5E0250 0x202 0x202
                after 20
                mask_write 0xFF5E023C 0x140 0
            }
            after $delay
            set stage reset_readback
            set rst [mrd -force -value 0xFF5E023C]
            if {$rst & 0x540} {error [format "reset still asserted: 0x%08X" $rst]}
            if {$lane2} {
                set stage Lane2_PLL
                set pll [mrd -force -value 0xFD40A3E4]
                if {!($pll & 0x10)} {error "USB PLL unlocked ($pll)"}
            }
            set stage xHCI
            set cap [mrd -force -value 0xFE200000]
            if {($cap & 0xff) < 32 || $cap == 0xffffffff} {
                error "invalid USB0 capability: $cap"
            }
            foreach cmd $usb {
                set stage [lindex $cmd 1]
                if {$fallback && !$lane2 && $stage == 0xFE20C11C} {
                    # USB2 用の生成値。USB3 用に設定された bit9 もクリアする。
                    mask_write $stage 0x600 0x400
                } else {
                    mask_write {*}[lrange $cmd 1 end]
                }
            }
            set stage GCTL
            mrd -force -value 0xFE20C110
        } msg]} {
            hibachi_usb_log "USB0: DWC3 ready, xHCI capability=$cap"
            return
        }
        if {$attempt == 2 && $stage eq "Lane2_PLL" && [string match "USB PLL unlocked*" $msg]} {
            set fallback 1
        }
        hibachi_usb_log "USB0: attempt=$attempt stage=$stage error=$msg"
        foreach {name reg} {reset 0xFF5E023C bus_clk 0xFF5E0060 dual_clk 0xFF5E004C boot_pin 0xFF5E0250} {
            if {![catch {mrd -force -value $reg} value]} {
                hibachi_usb_log [format "USB0: %s=0x%08X" $name $value]
            }
        }
        # USB0 core/hibernation のみリセット。APB、USB1、DP は維持する。
        mask_write 0xFF5E023C 0x140 0x140
    }
    # usb_hid.c の start_host() が reset 検査で止まり、アクセス不能な領域を読まない。
    if {([mrd -force -value 0xFF5E023C] & 0x140) != 0x140} {
        error "USB0: cannot confirm reset, refusing to start A53 loader"
    }
    hibachi_usb_log "WARNING: USB0 held in reset. Continuing with UART input only."
}
