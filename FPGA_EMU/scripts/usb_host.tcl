# KV260 carrier preset (USB0 ULPI + GT Lane2)。HID は USB2 のみ。DP の GT を変更しない。
proc hibachi_enable_usb {ps} {
    if {[get_property CONFIG.PSU__USB0__PERIPHERAL__ENABLE $ps] == 1 &&
        [get_property CONFIG.PSU__USB3_0__PERIPHERAL__ENABLE $ps] == 1 &&
        [get_property CONFIG.PSU__USB3_0__PERIPHERAL__IO $ps] eq "GT Lane2" &&
        [get_property CONFIG.PSU__USB0__REF_CLK_SEL $ps] eq "Ref Clk1" &&
        [get_property CONFIG.PSU__USB0__REF_CLK_FREQ $ps] == 26} {return 0}
    set_property -dict [list \
        CONFIG.PSU__USB3_0__PERIPHERAL__ENABLE {1} \
        CONFIG.PSU__USB3_0__PERIPHERAL__IO {GT Lane2} \
        CONFIG.PSU__USB0__REF_CLK_SEL {Ref Clk1} \
        CONFIG.PSU__USB0__REF_CLK_FREQ {26} \
        CONFIG.PSU__USB0__PERIPHERAL__ENABLE {1} \
        CONFIG.PSU__USB0__PERIPHERAL__IO {MIO 52 .. 63} \
        CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__SRCSEL {IOPLL} \
        CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__FREQMHZ {250} \
        CONFIG.PSU__USB__RESET__MODE {Boot Pin} \
        CONFIG.PSU__USB0__RESET__ENABLE {1} \
        CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__SRCSEL {IOPLL} \
        CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__FREQMHZ {20}] $ps
    return 1
}
