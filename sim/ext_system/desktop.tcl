# Tk is only the VGA viewer and UART input. Linux renders the entire desktop.
lassign $argv simulator argument
set env(HIBACHI_DESKTOP) 1
set pipe [open [list | $simulator $argument > console.log 2> simulation.log] w]
fconfigure $pipe -buffering line -encoding ascii -translation lf

wm title . "Hibachi Linux  |  VGA"
wm resizable . 0 0
image create photo vga -width 640 -height 480
label .screen -image vga -borderwidth 0 -background black
pack .screen
set status "Booting Linux..."
label .status -textvariable status -anchor w
pack .status -fill x
entry .input -state disabled
pack .input -fill x

# 1行送るごとに,Linux が画面を1枚描いてハッシュを返す. 画面の配置は Linux (gui.c) だけが知っている.
#   :N 画面の切り替え  @x,y クリック  それ以外は表示中の画面への入力
proc sendLine {line} {
    global pipe status
    if {$line eq "" || [.input cget -state] ne "normal"} return
    if {![regexp {^[ -~]{1,119}$} $line]} {
        set status "Use 1 to 119 printable ASCII characters."
        return
    }
    puts $pipe $line
    .input delete 0 end
    .input configure -state disabled
    set status "Waiting for Linux to redraw..."
}

bind .screen <Button-1> {sendLine "@%x,%y"}
bind .input <Return> {sendLine [.input get]}
foreach key {0 1 2 3 4 5 6} {
    bind . <Control-Key-$key> "sendLine :$key; break"
}

set lastFrame {}
proc updateFrame {} {
    global lastFrame status
    if {[file exists gui.ppm]} {
        file stat gui.ppm info
        set stamp [list $info(ino) $info(mtime)]
        if {$stamp ne $lastFrame} {
            vga read gui.ppm -format ppm
            set lastFrame $stamp
            set status "Click the dock or use Ctrl+0..6. Notes / Terminal / Games: type below and press Enter."
            .input configure -state normal
            focus .input
        }
    }
    if {[file exists simulation.log]} {
        set f [open simulation.log]
        set log [read $f]
        close $f
        if {[regexp {(^|\n)(PASS|FAIL)\n} $log _ _ result]} {
            set status "Simulation ended: $result (see simulation.log)"
            .input configure -state disabled
            return
        }
        if {$lastFrame eq {} && [string match *core_cycles=* $log]} {
            set status "Booting Linux... [lindex [regexp -all -inline {core_cycles=[0-9]+} $log] end]"
        }
    }
    after 400 updateFrame
}
wm protocol . WM_DELETE_WINDOW {
    foreach child [pid $pipe] { catch {exec kill -TERM $child} }
    catch {close $pipe}
    destroy .
}
updateFrame
