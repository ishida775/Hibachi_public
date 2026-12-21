`timescale 1ns/1ps

// VivadoでAdd moduleを行うときに,svでなく.vでないとできない.

module TopWrapper(
    // COMMON_PARAMS.svhのCLK_HZと合わせること.
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clock_in CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF axi_dcache_port:axi_icache_port:axi_fb_port" *)
    input wire clock_in,

    // axi_icache_port
    output wire axi_icache_port_awuser,
    output wire axi_icache_port_aruser,

    output wire [5:0] axi_icache_port_awid,
    output wire [48:0] axi_icache_port_awaddr,
    output wire [7:0] axi_icache_port_awlen,
    output wire [2:0] axi_icache_port_awsize,
    output wire [1:0] axi_icache_port_awburst,
    output wire axi_icache_port_awlock,
    output wire [3:0] axi_icache_port_awcache,
    output wire [2:0] axi_icache_port_awprot,
    output wire axi_icache_port_awvalid,
    input  wire axi_icache_port_awready,

    output wire [127:0] axi_icache_port_wdata,
    output wire [15:0] axi_icache_port_wstrb,
    output wire axi_icache_port_wlast,
    output wire axi_icache_port_wvalid,
    input  wire axi_icache_port_wready,

    input  wire [5:0] axi_icache_port_bid,
    input  wire [1:0] axi_icache_port_bresp,
    input  wire axi_icache_port_bvalid,
    output wire axi_icache_port_bready,

    output wire [5:0] axi_icache_port_arid,
    output wire [48:0] axi_icache_port_araddr,
    output wire [7:0] axi_icache_port_arlen,
    output wire [2:0] axi_icache_port_arsize,
    output wire [1:0] axi_icache_port_arburst,
    output wire axi_icache_port_arlock,
    output wire [3:0] axi_icache_port_arcache,
    output wire [2:0] axi_icache_port_arprot,
    output wire axi_icache_port_arvalid,
    input  wire axi_icache_port_arready,

    input  wire [5:0] axi_icache_port_rid,
    input  wire [127:0] axi_icache_port_rdata,
    input  wire [1:0] axi_icache_port_rresp,
    input  wire axi_icache_port_rlast,
    input  wire axi_icache_port_rvalid,
    output wire axi_icache_port_rready,

    output wire [3:0] axi_icache_port_awqos,
    output wire [3:0] axi_icache_port_arqos,

    // axi_dcache_port
    output wire axi_dcache_port_awuser,
    output wire axi_dcache_port_aruser,

    output wire [5:0] axi_dcache_port_awid,
    output wire [48:0] axi_dcache_port_awaddr,
    output wire [7:0] axi_dcache_port_awlen,
    output wire [2:0] axi_dcache_port_awsize,
    output wire [1:0] axi_dcache_port_awburst,
    output wire axi_dcache_port_awlock,
    output wire [3:0] axi_dcache_port_awcache,
    output wire [2:0] axi_dcache_port_awprot,
    output wire axi_dcache_port_awvalid,
    input  wire axi_dcache_port_awready,

    output wire [63:0] axi_dcache_port_wdata,
    output wire [7:0] axi_dcache_port_wstrb,
    output wire axi_dcache_port_wlast,
    output wire axi_dcache_port_wvalid,
    input  wire axi_dcache_port_wready,

    input  wire [5:0] axi_dcache_port_bid,
    input  wire [1:0] axi_dcache_port_bresp,
    input  wire axi_dcache_port_bvalid,
    output wire axi_dcache_port_bready,

    output wire [5:0] axi_dcache_port_arid,
    output wire [48:0] axi_dcache_port_araddr,
    output wire [7:0] axi_dcache_port_arlen,
    output wire [2:0] axi_dcache_port_arsize,
    output wire [1:0] axi_dcache_port_arburst,
    output wire axi_dcache_port_arlock,
    output wire [3:0] axi_dcache_port_arcache,
    output wire [2:0] axi_dcache_port_arprot,
    output wire axi_dcache_port_arvalid,
    input  wire axi_dcache_port_arready,

    input  wire [5:0] axi_dcache_port_rid,
    input  wire [63:0] axi_dcache_port_rdata,
    input  wire [1:0] axi_dcache_port_rresp,
    input  wire axi_dcache_port_rlast,
    input  wire axi_dcache_port_rvalid,
    output wire axi_dcache_port_rready,

    output wire [3:0] axi_dcache_port_awqos,
    output wire [3:0] axi_dcache_port_arqos,

    // axi_fb_port ([2026-12-19] フレームバッファ用. S_AXI_HP2_FPDへつなぐ)
    output wire axi_fb_port_awuser,
    output wire axi_fb_port_aruser,

    output wire [5:0] axi_fb_port_awid,
    output wire [48:0] axi_fb_port_awaddr,
    output wire [7:0] axi_fb_port_awlen,
    output wire [2:0] axi_fb_port_awsize,
    output wire [1:0] axi_fb_port_awburst,
    output wire axi_fb_port_awlock,
    output wire [3:0] axi_fb_port_awcache,
    output wire [2:0] axi_fb_port_awprot,
    output wire axi_fb_port_awvalid,
    input  wire axi_fb_port_awready,

    output wire [63:0] axi_fb_port_wdata,
    output wire [7:0] axi_fb_port_wstrb,
    output wire axi_fb_port_wlast,
    output wire axi_fb_port_wvalid,
    input  wire axi_fb_port_wready,

    input  wire [5:0] axi_fb_port_bid,
    input  wire [1:0] axi_fb_port_bresp,
    input  wire axi_fb_port_bvalid,
    output wire axi_fb_port_bready,

    output wire [5:0] axi_fb_port_arid,
    output wire [48:0] axi_fb_port_araddr,
    output wire [7:0] axi_fb_port_arlen,
    output wire [2:0] axi_fb_port_arsize,
    output wire [1:0] axi_fb_port_arburst,
    output wire axi_fb_port_arlock,
    output wire [3:0] axi_fb_port_arcache,
    output wire [2:0] axi_fb_port_arprot,
    output wire axi_fb_port_arvalid,
    input  wire axi_fb_port_arready,

    input  wire [5:0] axi_fb_port_rid,
    input  wire [63:0] axi_fb_port_rdata,
    input  wire [1:0] axi_fb_port_rresp,
    input  wire axi_fb_port_rlast,
    input  wire axi_fb_port_rvalid,
    output wire axi_fb_port_rready,

    output wire [3:0] axi_fb_port_awqos,
    output wire [3:0] axi_fb_port_arqos,

     // pmodのuart用入出力
    output wire rts,
    input wire cts,
    input wire rxd,
    output wire txd,

    // プルアップのアクティブローなボタンをrst用として扱う.
    input wire resetn_in2,

    // デバッグ用led
    output wire led0,
    output wire led1,
    output wire led2,

    // [2026-12-20] PSのリセット (pl_resetn0 -> proc_sys_reset_0/peripheral_aresetn).
    //   ボタンとどちらかがリセットならCPUをリセットする. ローダが kernel.bin を読み終えるまでCPUを止めておける.
    input wire pl_resetn,

    // [2026-12-20] PSのGPIO(EMIO 0..63, XGpioPsのピン78..141, bank 3,4)との接続.
    //   PSのローダがこれを見て PS UART に状態を出す.
    //   ps_status[7:0]   Hibachiが送信した文字 (FIFOの先頭)
    //   ps_status[8]     文字があるたびに反転 (ps_ack[12] が同じ値になったら次の文字)
    //   ps_status[9]     CPUがリセット解除されている
    //   ps_status[10]    リセット解除後に命令を実行した (led2)
    //   ps_status[11]    ボタン(Pin2)の生の値 (1: 離している)
    //   ps_status[12]    USB FIFO 受理トグル。ps_ack[19] が要求、[63:32] がデータ。
    //   ps_status[14:13] 最後にコミットした命令の特権レベル (0:U 1:S 3:M)
    //   ps_status[20:15] 最後のトラップの原因 (mcause/scauseの下位6bit)
    //   ps_status[21]    それが割り込みか
    //   ps_status[31:22] トラップの回数 (下位10bit)
    //   ps_status[63:32] {ps_ack[18:17],ps_ack[15:13]} で選ぶ. 0: 最後にコミットした命令のPC (下位32bit),
    //                    1: 最初のトラップを起こした命令のPC (下位32bit), 2/3: そのときのtvalの下位/上位32bit
    //   [31:13],[63:32] は ps_ack[16] の反転で取り込む。ページ4〜21は下記参照。
    //   ps_ack[12]       PSからの受け取り通知
    //   {ps_ack[18:17],ps_ack[15:13]}    ps_status[63:32] の選択
    output wire [63:0] ps_status,
    input wire [63:0] ps_ack
);



wire reset_in;
wire resetn_in2_clean;

// assign reset_in = reset_in0 | reset_in1 | !resetn_in2_clean;
// [2026-12-20] PSのリセット(pl_resetn0)でもCPUをリセットする.
assign reset_in =  !resetn_in2_clean || !pl_resetn;

// [2026-12-20] Hibachiの送信文字を PS へ渡す. PS側は ps_ack で受け取りを返す(取りこぼしなし).
//   CPUのリセットでは初期化しない (PS側とトグルの値がずれないように).
wire [7:0] dbg_tx_data;
wire dbg_tx_en;
reg [7:0] mon_fifo [0:63];
reg [5:0] mon_wp = 6'd0;
reg [5:0] mon_rp = 6'd0;
reg [7:0] mon_byte = 8'd0;
reg mon_toggle = 1'b0;
reg mon_busy = 1'b0;     // mon_byte をPSが受け取るのを待っている
reg mon_loaded = 1'b0;   // mon_byte を書いた次のサイクルにトグルする
reg [1:0] mon_ack_sync = 2'b00;
always @(posedge clock_in) begin
    mon_ack_sync <= {mon_ack_sync[0], ps_ack[12]};
    // FIFOが一杯なら捨てる.
    if (dbg_tx_en && (mon_wp + 6'd1) != mon_rp) begin
        mon_fifo[mon_wp] <= dbg_tx_data;
        mon_wp <= mon_wp + 6'd1;
    end
    if (mon_loaded) begin
        mon_toggle <= ~mon_toggle;
        mon_loaded <= 1'b0;
    end else if (mon_busy) begin
        if (mon_ack_sync[1] == mon_toggle) mon_busy <= 1'b0;
    end else if (mon_wp != mon_rp) begin
        mon_byte <= mon_fifo[mon_rp];
        mon_rp <= mon_rp + 6'd1;
        mon_busy <= 1'b1;
        mon_loaded <= 1'b1;
    end
end
// PS が bit16 を反転した瞬間の全項目を保持。ページ切替中も同じサイクルの値を返す。
wire [735:0] dbg_status;
reg [735:0] dbg_snapshot = 0;
(* ASYNC_REG = "TRUE" *) reg [5:0] dbg_sync0 = 0, dbg_sync1 = 0;
reg dbg_ack = 0;
reg [31:0] dbg_word;
always @(posedge clock_in) begin
    dbg_sync0 <= ps_ack[18:13];
    dbg_sync1 <= dbg_sync0;
    if (dbg_ack != dbg_sync1[3]) begin
        dbg_snapshot <= dbg_status;
        dbg_ack <= dbg_sync1[3];
    end
    case ({dbg_sync1[5:4],dbg_sync1[2:0]})
        0: dbg_word <= dbg_snapshot[31:0];
        1: dbg_word <= dbg_snapshot[95:64];
        2: dbg_word <= dbg_snapshot[127:96];
        3: dbg_word <= dbg_snapshot[159:128];
        4: dbg_word <= dbg_snapshot[191:160]; // AL先頭PC
        5: dbg_word <= dbg_snapshot[223:192]; // AL状態
        6: dbg_word <= dbg_snapshot[255:224]; // LDQ/STQ
        7: dbg_word <= {8'hA5, dbg_ack, dbg_snapshot[278:256]};
        // 8..15: mtvec, mepc, redirect, first/last I$ req, last I$ res, counts, stalls
        8,9,10,11,12,13,14,15: dbg_word <= dbg_snapshot[288 + 32*dbg_sync1[2:0] +: 32];
        // 16..21: ICache、MSHR 0/1、AXI 転送数、最終 ARADDR、AXI 状態
        16,17,18,19,20,21: dbg_word <= dbg_snapshot[544 + 32*dbg_sync1[2:0] +: 32];
        // 22: DTLB と PageWalker。旧ローダ用のページ7の下位ビットは維持。
        22: dbg_word <= {8'hD2, 11'd0, dbg_snapshot[287:275]};
        default: dbg_word <= 0;
    endcase
end
wire [50:0] dbg_sample = {dbg_word, dbg_snapshot[50:32]};
wire usb_ack;
assign ps_status = {dbg_sample, usb_ack, resetn_in2, led2, !reset_in, mon_toggle, mon_byte};


    resetn_release_debounce rrd(
        .clock(clock_in),
        .resetn_raw(resetn_in2),
        .resetn_clean(resetn_in2_clean)
    );



    fpga_top top(
        .usb_data(ps_ack[63:32]), .usb_toggle(ps_ack[19]), .usb_ack(usb_ack),

        .axi_icache_port_awuser(axi_icache_port_awuser),
        .axi_icache_port_aruser(axi_icache_port_aruser),

        .axi_icache_port_awid(axi_icache_port_awid),
        .axi_icache_port_awaddr(axi_icache_port_awaddr),
        .axi_icache_port_awlen(axi_icache_port_awlen),
        .axi_icache_port_awsize(axi_icache_port_awsize),
        .axi_icache_port_awburst(axi_icache_port_awburst),
        .axi_icache_port_awlock(axi_icache_port_awlock),
        .axi_icache_port_awcache(axi_icache_port_awcache),
        .axi_icache_port_awprot(axi_icache_port_awprot),
        .axi_icache_port_awvalid(axi_icache_port_awvalid),
        .axi_icache_port_awready(axi_icache_port_awready),

        .axi_icache_port_wdata(axi_icache_port_wdata),
        .axi_icache_port_wstrb(axi_icache_port_wstrb),
        .axi_icache_port_wlast(axi_icache_port_wlast),
        .axi_icache_port_wvalid(axi_icache_port_wvalid),
        .axi_icache_port_wready(axi_icache_port_wready),

        .axi_icache_port_bid(axi_icache_port_bid),
        .axi_icache_port_bresp(axi_icache_port_bresp),
        .axi_icache_port_bvalid(axi_icache_port_bvalid),
        .axi_icache_port_bready(axi_icache_port_bready),

        .axi_icache_port_arid(axi_icache_port_arid),
        .axi_icache_port_araddr(axi_icache_port_araddr),
        .axi_icache_port_arlen(axi_icache_port_arlen),
        .axi_icache_port_arsize(axi_icache_port_arsize),
        .axi_icache_port_arburst(axi_icache_port_arburst),
        .axi_icache_port_arlock(axi_icache_port_arlock),
        .axi_icache_port_arcache(axi_icache_port_arcache),
        .axi_icache_port_arprot(axi_icache_port_arprot),
        .axi_icache_port_arvalid(axi_icache_port_arvalid),
        .axi_icache_port_arready(axi_icache_port_arready),

        .axi_icache_port_rid(axi_icache_port_rid),
        .axi_icache_port_rdata(axi_icache_port_rdata),
        .axi_icache_port_rresp(axi_icache_port_rresp),
        .axi_icache_port_rlast(axi_icache_port_rlast),
        .axi_icache_port_rvalid(axi_icache_port_rvalid),
        .axi_icache_port_rready(axi_icache_port_rready),

        .axi_icache_port_awqos(axi_icache_port_awqos),
        .axi_icache_port_arqos(axi_icache_port_arqos),

        .axi_dcache_port_awuser(axi_dcache_port_awuser),
        .axi_dcache_port_aruser(axi_dcache_port_aruser),

        .axi_dcache_port_awid(axi_dcache_port_awid),
        .axi_dcache_port_awaddr(axi_dcache_port_awaddr),
        .axi_dcache_port_awlen(axi_dcache_port_awlen),
        .axi_dcache_port_awsize(axi_dcache_port_awsize),
        .axi_dcache_port_awburst(axi_dcache_port_awburst),
        .axi_dcache_port_awlock(axi_dcache_port_awlock),
        .axi_dcache_port_awcache(axi_dcache_port_awcache),
        .axi_dcache_port_awprot(axi_dcache_port_awprot),
        .axi_dcache_port_awvalid(axi_dcache_port_awvalid),
        .axi_dcache_port_awready(axi_dcache_port_awready),

        .axi_dcache_port_wdata(axi_dcache_port_wdata),
        .axi_dcache_port_wstrb(axi_dcache_port_wstrb),
        .axi_dcache_port_wlast(axi_dcache_port_wlast),
        .axi_dcache_port_wvalid(axi_dcache_port_wvalid),
        .axi_dcache_port_wready(axi_dcache_port_wready),

        .axi_dcache_port_bid(axi_dcache_port_bid),
        .axi_dcache_port_bresp(axi_dcache_port_bresp),
        .axi_dcache_port_bvalid(axi_dcache_port_bvalid),
        .axi_dcache_port_bready(axi_dcache_port_bready),

        .axi_dcache_port_arid(axi_dcache_port_arid),
        .axi_dcache_port_araddr(axi_dcache_port_araddr),
        .axi_dcache_port_arlen(axi_dcache_port_arlen),
        .axi_dcache_port_arsize(axi_dcache_port_arsize),
        .axi_dcache_port_arburst(axi_dcache_port_arburst),
        .axi_dcache_port_arlock(axi_dcache_port_arlock),
        .axi_dcache_port_arcache(axi_dcache_port_arcache),
        .axi_dcache_port_arprot(axi_dcache_port_arprot),
        .axi_dcache_port_arvalid(axi_dcache_port_arvalid),
        .axi_dcache_port_arready(axi_dcache_port_arready),

        .axi_dcache_port_rid(axi_dcache_port_rid),
        .axi_dcache_port_rdata(axi_dcache_port_rdata),
        .axi_dcache_port_rresp(axi_dcache_port_rresp),
        .axi_dcache_port_rlast(axi_dcache_port_rlast),
        .axi_dcache_port_rvalid(axi_dcache_port_rvalid),
        .axi_dcache_port_rready(axi_dcache_port_rready),

        .axi_dcache_port_awqos(axi_dcache_port_awqos),
        .axi_dcache_port_arqos(axi_dcache_port_arqos),

        .axi_fb_port_awuser(axi_fb_port_awuser),
        .axi_fb_port_aruser(axi_fb_port_aruser),

        .axi_fb_port_awid(axi_fb_port_awid),
        .axi_fb_port_awaddr(axi_fb_port_awaddr),
        .axi_fb_port_awlen(axi_fb_port_awlen),
        .axi_fb_port_awsize(axi_fb_port_awsize),
        .axi_fb_port_awburst(axi_fb_port_awburst),
        .axi_fb_port_awlock(axi_fb_port_awlock),
        .axi_fb_port_awcache(axi_fb_port_awcache),
        .axi_fb_port_awprot(axi_fb_port_awprot),
        .axi_fb_port_awvalid(axi_fb_port_awvalid),
        .axi_fb_port_awready(axi_fb_port_awready),

        .axi_fb_port_wdata(axi_fb_port_wdata),
        .axi_fb_port_wstrb(axi_fb_port_wstrb),
        .axi_fb_port_wlast(axi_fb_port_wlast),
        .axi_fb_port_wvalid(axi_fb_port_wvalid),
        .axi_fb_port_wready(axi_fb_port_wready),

        .axi_fb_port_bid(axi_fb_port_bid),
        .axi_fb_port_bresp(axi_fb_port_bresp),
        .axi_fb_port_bvalid(axi_fb_port_bvalid),
        .axi_fb_port_bready(axi_fb_port_bready),

        .axi_fb_port_arid(axi_fb_port_arid),
        .axi_fb_port_araddr(axi_fb_port_araddr),
        .axi_fb_port_arlen(axi_fb_port_arlen),
        .axi_fb_port_arsize(axi_fb_port_arsize),
        .axi_fb_port_arburst(axi_fb_port_arburst),
        .axi_fb_port_arlock(axi_fb_port_arlock),
        .axi_fb_port_arcache(axi_fb_port_arcache),
        .axi_fb_port_arprot(axi_fb_port_arprot),
        .axi_fb_port_arvalid(axi_fb_port_arvalid),
        .axi_fb_port_arready(axi_fb_port_arready),

        .axi_fb_port_rid(axi_fb_port_rid),
        .axi_fb_port_rdata(axi_fb_port_rdata),
        .axi_fb_port_rresp(axi_fb_port_rresp),
        .axi_fb_port_rlast(axi_fb_port_rlast),
        .axi_fb_port_rvalid(axi_fb_port_rvalid),
        .axi_fb_port_rready(axi_fb_port_rready),

        .axi_fb_port_awqos(axi_fb_port_awqos),
        .axi_fb_port_arqos(axi_fb_port_arqos),
        


        .clock_in(clock_in),
        .reset_in(reset_in),

        .rts(rts),
        .cts(cts),
        .rxd(rxd),
        .txd(txd),

        .led0(led0),
        .led1(led1),
        .led2(led2),

        .dbg_tx_data(dbg_tx_data),
        .dbg_tx_en(dbg_tx_en),
        .dbg_status(dbg_status)
        
    );

endmodule
