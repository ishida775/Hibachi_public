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

set app 2
proc sendLine {line} {
    global pipe status app
    if {$line eq "" || [.input cget -state] ne "normal"} return
    if {![regexp {^[ -~]{1,39}$} $line]} {
        set status "Use 1 to 39 printable ASCII characters."
        return
    }
    if {[regexp {^[0-3]$} $line]} {
        set app $line
    } elseif {$app != 3} {
        set status "Open Notes to enter text."
        return
    }
    puts $pipe $line
    .input delete 0 end
    .input configure -state disabled
    set status "Waiting for Linux to redraw..."
}

proc click {x y} {
    global app
    if {$y >= 412 && $y < 450 && $x >= 92 && $x < 548 && ($x-92)%114 < 110} {
        sendLine [expr {($x-92)/114}]
    } elseif {$app == 1 && $x >= 68 && $x < 305 && $y >= 190 && $y < 280} {
        sendLine [lindex {2 3 0} [expr {($y-190)/30}]]
    } elseif {$app != 0 && $x >= 306 && $x < 380 && $y >= 94 && $y < 118} {
        sendLine 0
    }
}
bind .screen <Button-1> {click %x %y}
bind .input <Return> {sendLine [.input get]}
foreach key {0 1 2 3} {
    bind . <Control-Key-$key> "sendLine $key; break"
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
            set status "Click the dock or use Ctrl+0..3. Notes: type below and press Enter."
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
