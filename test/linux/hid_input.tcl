# [2026-12-19] PC のキーボード/マウスを Hibachi (KV260) へ UART で送る入力パッド.
#
#   wish test/linux/hid_input.tcl /dev/ttyUSB0          (KV260 の pl 側 UART, 38400bps)
#   wish test/linux/hid_input.tcl /dev/ttyUSB0 115200
#   wish test/linux/hid_input.tcl --exec <コマンド...>   (シミュレータなど,標準入出力がUARTのもの)
#
# 黒い 640x480 の枠が Hibachi の画面 (HDMI) に対応する. 枠をクリックしてからキーを打つと
# キーボード,枠の中でマウスを動かす/押すとマウスとして送る (絶対座標).
# 下の欄はコンソールへそのまま文字を送る (picocom の代わり). UART の出力は右に表示する.
#
# パケットの形式は FPGA_EMU/src/UartHidDevice.sv を見ること.

namespace eval hid {
    variable fd
    variable buttons 0
    variable mx 0
    variable my 0
    variable motion_pending 0
    variable sent 0
}

# ---------------- パケット ----------------
proc hid::byte {v} { return [binary format c [expr {$v & 0xff}]] }

proc hid::clamp {v lo hi} { expr {$v < $lo ? $lo : ($v > $hi ? $hi : $v)} }

# キーボード: FF c1 c0 v  (code は Linux の KEY_* の番号, v = 0:離す 1:押す 2:リピート)
proc hid::key_packet {code v} {
    return "[byte 0xFF][byte [expr {($code >> 7) & 0x7f}]][byte [expr {$code & 0x7f}]][byte $v]"
}
# マウス(絶対): FD b x1 x0 y1 y0
proc hid::abs_packet {b x y} {
    set x [clamp $x 0 4095]
    set y [clamp $y 0 4095]
    return "[byte 0xFD][byte [expr {$b & 7}]][byte [expr {($x >> 7) & 0x1f}]][byte [expr {$x & 0x7f}]][byte [expr {($y >> 7) & 0x1f}]][byte [expr {$y & 0x7f}]]"
}
# マウス(相対): FE b dx dy wh  (各 -64..63)
proc hid::rel_packet {b dx dy wh} {
    set dx [clamp $dx -64 63]
    set dy [clamp $dy -64 63]
    set wh [clamp $wh -64 63]
    return "[byte 0xFE][byte [expr {$b & 7}]][byte [expr {$dx + 64}]][byte [expr {$dy + 64}]][byte [expr {$wh + 64}]]"
}

# tclsh hid_input.tcl --selftest で,パケットの形を確かめる (UartHidDevice の試験と同じ値).
proc hid::selftest {} {
    set cases [list \
        [key_packet 30 1] {ff 00 1e 01} \
        [key_packet 0x1234 2] {ff 24 34 02} \
        [rel_packet 1 -5 7 -1] {fe 01 3b 47 3f} \
        [rel_packet 4 100 -100 0] {fe 04 7f 00 40} \
        [abs_packet 2 639 479] {fd 02 04 7f 03 5f} \
    ]
    set ng 0
    foreach {got exp} $cases {
        binary scan $got H* h
        set h [regsub -all {(..)} $h {\1 }]
        if {[string trim $h] ne $exp} { puts "NG got=$h exp=$exp"; incr ng }
    }
    puts [expr {$ng ? "SELFTEST NG" : "SELFTEST OK"}]
    exit [expr {$ng ? 1 : 0}]
}

# ---------------- 送受信 ----------------
proc hid::send {data} {
    variable fd
    variable sent
    if {[catch {puts -nonewline $fd $data; flush $fd} err]} {
        .status configure -text "送信できません: $err"
        return
    }
    incr sent [string length $data]
}

proc hid::on_readable {} {
    variable fd
    if {[catch {read $fd} data] || ([eof $fd] && $data eq "")} {
        fileevent $fd readable {}
        .status configure -text "接続が切れました"
        return
    }
    if {$data eq ""} return
    set text [encoding convertfrom utf-8 $data]
    set text [string map [list "\r" ""] $text]
    .log insert end $text
    .log see end
    if {[.log count -lines 1.0 end] > 2000} { .log delete 1.0 500.0 }
}

proc hid::open_port {argv} {
    variable fd
    if {[lindex $argv 0] eq "--exec"} {
        set cmd [lrange $argv 1 end]
        set fd [open |[concat $cmd [list 2>@stderr]] r+]
        set what "exec: $cmd"
    } else {
        set dev [lindex $argv 0]
        set baud [expr {[llength $argv] > 1 ? [lindex $argv 1] : 38400}]
        set fd [open $dev {RDWR NOCTTY NONBLOCK}]
        fconfigure $fd -mode $baud,n,8,1 -handshake none
        set what "$dev ($baud bps)"
    }
    fconfigure $fd -translation binary -encoding binary -blocking 0 -buffering none
    fileevent $fd readable hid::on_readable
    return $what
}

# ---------------- キーボード ----------------
# X11 (evdev) のキーコードは Linux の KEY_* + 8.
# 押し続けたときの X の自動リピートは「離す,押す」の組で届く. ゲームで押したままと連打を区別できるように,
# 離したことは少し待ってから送り,その間にまた押されたらリピート (2) として送る.
proc hid::on_key {keycode v} {
    variable release
    set code [expr {$keycode - 8}]
    if {$code <= 0 || $code > 0x2ff} return
    if {[info exists release($code)]} {
        after cancel $release($code)
        unset release($code)
        if {$v} { send [key_packet $code 2]; return }
    }
    if {$v} { send [key_packet $code 1]; return }
    set release($code) [after 15 [list hid::key_up $code]]
}
proc hid::key_up {code} {
    variable release
    unset -nocomplain release($code)
    send [key_packet $code 0]
}

# ---------------- マウス ----------------
proc hid::send_motion {} {
    variable motion_pending 0
    variable buttons
    variable mx
    variable my
    send [abs_packet $buttons $mx $my]
}

proc hid::on_motion {x y} {
    variable mx
    variable my
    variable motion_pending
    set mx [clamp $x 0 639]
    set my [clamp $y 0 479]
    # 38400bps では1秒に3800byteほどしか送れないので,動きは 20ms ごとにまとめる.
    if {!$motion_pending} {
        set motion_pending 1
        after 20 hid::send_motion
    }
}

proc hid::on_button {button down x y} {
    variable buttons
    variable mx
    variable my
    # Tk: 1=左 2=中 3=右. パケット: bit0=左 bit1=右 bit2=中.
    set bit [dict get {1 1 2 4 3 2} $button]
    if {$down} { set buttons [expr {$buttons | $bit}] } else { set buttons [expr {$buttons & ~$bit}] }
    set mx [clamp $x 0 639]
    set my [clamp $y 0 479]
    send [abs_packet $buttons $mx $my]
}

proc hid::on_wheel {delta} {
    variable buttons
    send [rel_packet $buttons 0 0 $delta]
}

# ---------------- 画面 ----------------
proc hid::build_ui {what} {
    wm title . "Hibachi input  |  $what"
    frame .left
    canvas .pad -width 640 -height 480 -background black -highlightthickness 2 \
        -highlightcolor "#4fe0b0" -highlightbackground "#555555" -cursor crosshair -takefocus 1
    .pad create text 320 240 -fill "#888888" -justify center \
        -text "クリックするとキーボード/マウスを Hibachi へ送ります\n(枠が緑のときキーボードが有効)\nCtrl+0..6: アプリを開く  Esc: 手前のウィンドウをしまう"
    label .status -anchor w -text "接続: $what"
    frame .line
    label .line.l -text "コンソールへ送る:"
    entry .line.e
    pack .line.l -side left
    pack .line.e -side left -fill x -expand 1
    pack .pad .status .line -in .left -fill x
    text .log -width 60 -height 30 -background "#111111" -foreground "#dddddd" -font TkFixedFont
    pack .left -side left -fill y
    pack .log -side left -fill both -expand 1

    bind .pad <Button-1> {focus .pad}
    bind .pad <KeyPress> {hid::on_key %k 1; break}
    bind .pad <KeyRelease> {hid::on_key %k 0; break}
    bind .pad <Motion> {hid::on_motion %x %y}
    foreach b {1 2 3} {
        bind .pad <ButtonPress-$b> "+hid::on_button $b 1 %x %y"
        bind .pad <ButtonRelease-$b> "hid::on_button $b 0 %x %y"
    }
    bind .pad <Button-4> {hid::on_wheel 1}
    bind .pad <Button-5> {hid::on_wheel -1}
    bind .pad <MouseWheel> {hid::on_wheel [expr {%D > 0 ? 1 : -1}]}
    bind .line.e <Return> {hid::send "[.line.e get]\n"; .line.e delete 0 end}
}

if {[lindex $argv 0] eq "--selftest"} {
    hid::selftest
}
if {[llength $argv] == 0} {
    puts stderr "usage: wish hid_input.tcl /dev/ttyUSB0 \[baud\] | --exec <command...> | --selftest"
    exit 2
}
package require Tk
set what [hid::open_port $argv]
hid::build_ui $what
