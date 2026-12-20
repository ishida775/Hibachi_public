# Vivado 2024.2 の psu_init.tcl は USB0 reset 解除直後に DWC3 を読み、
# PHY の起動が遅い場合などに DAP エラーで PS 全体の初期化が途中で止まる。
# USB0 設定と DP Lane1 のロック待ちを分離する。生成ファイルは変更しない。
proc hibachi_psu_init {} {
    global psu_resetout_init_data
    set original $psu_resetout_init_data
    set rest {}
    set usb {}
    set check_dp 0
    foreach line [split $original "\n"] {
        if {[regexp -nocase {^\s*mask_write\s+0xfe20(c200|c630|c11c|c12c)\s+} $line]} {
            lappend usb [string trim $line]
        } elseif {[regexp -nocase {^\s*mask_poll\s+0xfd4063e4\s+0x0*10\s*$} $line]} {
            # KV260 の GT Lane1 は DisplayPort 専用。DDR 等の poll はそのまま残す。
            set check_dp 1
        } else {
            lappend rest $line
        }
    }
    if {![llength $usb] && !$check_dp} {
        psu_init
        return
    }
    set saved [configparams force-mem-accesses]
    try {
        set psu_resetout_init_data [join $rest "\n"]
        psu_init
        configparams force-mem-accesses 1
        if {[llength $usb]} {hibachi_init_usb0 $usb}
        if {$check_dp} {hibachi_wait_dp_pll}
    } finally {
        set psu_resetout_init_data $original
        configparams force-mem-accesses $saved
    }
}

# USB0 (ULPI) は GT Lane1 を使用しない。映像だけが遅れた場合は A53 でも再確認する。
proc hibachi_wait_dp_pll {} {
    for {set i 0} {$i < 50} {incr i} {
        set value [mrd -force -value 0xFD4063E4]
        if {$value & 0x10} {
            puts "DP: Lane1 PLL locked"
            return
        }
        after 20
    }
    puts "WARNING: DP Lane1 PLL unlocked (0xFD4063E4=$value). Continuing PS startup."
}

proc hibachi_init_usb0 {usb} {
    set attempt 0
    foreach delay {100 250 500} {
        if {[incr attempt] > 1} {
            # KV260 の USB0 PHY は MODE[1] でリセットする。Vivado の Boot Pin
            # シーケンスに合わせ、他のモードピンは変更しない。
            if {$attempt == 2} {
                puts "USB0: resetting external ULPI PHY (MODE1)"
                mask_write 0xFF5E0250 0x202 0x002
                after 5
                mask_write 0xFF5E0250 0x202 0x202
            }
            after 20
            mask_write 0xFF5E023C 0x140 0
        }
        after $delay
        if {![catch {
            foreach cmd $usb {
                mask_write {*}[lrange $cmd 1 end]
            }
            # ローダが最初に触れる GCTL と xHCI capability も確認する。
            mrd -force -value 0xFE20C110
            set cap [mrd -force -value 0xFE200000]
            if {($cap & 0xff) < 32 || $cap == 0xffffffff} {
                error "invalid USB0 capability: $cap"
            }
        } msg]} {
            puts "USB0: DWC3 ready, xHCI capability=$cap"
            return
        }
        puts "USB0: $msg"
        foreach {name reg} {reset 0xFF5E023C bus_clk 0xFF5E0060 dual_clk 0xFF5E004C boot_pin 0xFF5E0250} {
            if {![catch {mrd -force -value $reg} value]} {
                puts [format "USB0: %s=0x%08X" $name $value]
            }
        }
        # USB0 core/hibernation のみリセット。APB、USB1、DP は維持する。
        mask_write 0xFF5E023C 0x140 0x140
    }
    # usb_hid.c の start_host() が reset 検査で止まり、アクセス不能な領域を読まない。
    if {([mrd -force -value 0xFF5E023C] & 0x140) != 0x140} {
        error "USB0: cannot confirm reset, refusing to start A53 loader"
    }
    puts "WARNING: USB0 held in reset. Continuing with UART input only."
}
