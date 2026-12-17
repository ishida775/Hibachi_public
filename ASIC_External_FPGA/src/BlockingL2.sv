`timescale 1ns / 1ps
// LinkTarget 専用の AXI4 サブセット。64-bit INCR、読み出しは 1/2/4 ビート、
// 書き込みは 1 ビートまたは 32 B 境界の 4 ビート。ID はそのまま返す。
// 直列処理。B または最後の R を受理するまで次の AR/AW は受け付けない。
// 書き込みは DRAM に直送し、該当ラインを無効化する (no-write-allocate)。
module BlockingL2 #(
    parameter int unsigned LINES = 8192,
    parameter int unsigned HIT_LATENCY = 30,
    parameter int unsigned ADDR_WIDTH = 32, ID_WIDTH = 4,
    parameter logic [ADDR_WIDTH-1:0] FB_BASE = ADDR_WIDTH'(32'h03f0_0000)
) (
    input logic aclk, arst,
    input logic [ID_WIDTH-1:0] s_awid, s_arid,
    input logic [ADDR_WIDTH-1:0] s_awaddr, s_araddr,
    input logic [7:0] s_awlen, s_arlen,
    input logic s_awvalid, s_arvalid,
    output logic s_awready, s_arready,
    input logic [63:0] s_wdata,
    input logic [7:0] s_wstrb,
    input logic s_wlast, s_wvalid,
    output logic s_wready,
    output logic [ID_WIDTH-1:0] s_bid, s_rid,
    output logic [1:0] s_bresp, s_rresp,
    output logic s_bvalid, s_rvalid, s_rlast,
    output logic [63:0] s_rdata,
    input logic s_bready, s_rready,

    output logic [ID_WIDTH-1:0] m_awid, m_arid,
    output logic [ADDR_WIDTH-1:0] m_awaddr, m_araddr,
    output logic [7:0] m_awlen, m_arlen,
    output logic m_awvalid, m_arvalid,
    input logic m_awready, m_arready,
    output logic [63:0] m_wdata,
    output logic [7:0] m_wstrb,
    output logic m_wlast, m_wvalid,
    input logic m_wready,
    input logic [ID_WIDTH-1:0] m_bid, m_rid,
    input logic [1:0] m_bresp, m_rresp,
    input logic m_bvalid, m_rvalid, m_rlast,
    input logic [63:0] m_rdata,
    output logic m_bready, m_rready,

    output logic hit_event, miss_event
);
  localparam int IW = $clog2(LINES);
  localparam int TW = ADDR_WIDTH - 5 - IW;
  localparam int CW = $clog2(HIT_LATENCY + 1);
  initial begin
    if (LINES < 2 || (LINES & (LINES-1)) != 0) $error("LINES must be a power of two >= 2");
    if (HIT_LATENCY < 2) $error("HIT_LATENCY must be >= 2");
    if (FB_BASE[4:0] != 0) $error("FB_BASE must be line aligned");
  end

  typedef enum logic [2:0] {IDLE, LOOKUP, SEND_AR, FILL, REPLY, BYPASS, WRITE} state_t;
  state_t state;
  // Keep groups of valid bits in RAM. One resettable bit per group marks
  // whether the mask has been initialized since reset. No startup sweep.
  localparam int OFFSET = IW > 5 ? 5 : IW - 1;
  localparam int GROUP_SIZE = 1 << OFFSET;
  localparam int GROUPS = LINES / GROUP_SIZE;
  logic [GROUPS-1:0] initialized;
  logic [GROUP_SIZE-1:0] masks [GROUPS];
  logic [GROUP_SIZE-1:0] mask_q;
  logic [TW-1:0] tags [LINES];
  logic [255:0] lines [LINES];
  logic [TW-1:0] tag_q;
  logic [255:0] line_q, refill;
  logic [ADDR_WIDTH-1:0] addr;
  logic [7:0] len;
  logic [ID_WIDTH-1:0] id;
  logic [1:0] beat, fill_error;
  logic [CW-1:0] ticks;
  logic bypass, aw_pending, w_done, refill_used;
  wire [IW-1:0] index_q = addr[5+:IW];
  wire [IW-1:0] read_index = s_araddr[5+:IW];
  wire [TW-1:0] tag = addr[ADDR_WIDTH-1-:TW];
  wire [IW-OFFSET-1:0] group_q = index_q[IW-1:OFFSET];
  wire [GROUP_SIZE-1:0] slot = GROUP_SIZE'(1) << index_q[OFFSET-1:0];
  wire [GROUP_SIZE-1:0] live = initialized[group_q] ? mask_q : '0;
  wire hit = |(live & slot) && tag_q == tag;
  wire accept_read = s_arvalid && s_arready;
  wire accept_write = s_awvalid && s_awready;
  wire fill_valid = state == FILL && m_rvalid;
  wire install = fill_valid && m_rlast && !(|fill_error) && !(|m_rresp);
  wire [255:0] filled_line = {m_rdata, refill[255:64]};
  wire [1:0] word_sel = addr[4:3] + beat;

  // 同期読み出し。リセット対象はグループの初期化フラグのみ。
  always_ff @(posedge aclk) begin
    if (accept_read) begin
      line_q <= lines[read_index];
      tag_q <= tags[read_index];
      mask_q <= masks[read_index[IW-1:OFFSET]];
    end
    if (accept_write) begin
      tag_q <= tags[s_awaddr[5+:IW]];
      mask_q <= masks[s_awaddr[5+OFFSET+:IW-OFFSET]];
    end
    if (install) masks[group_q] <= live | slot;
    else if (state == WRITE && m_bvalid && s_bready && hit) masks[group_q] <= live & ~slot;
    if (install) begin
      lines[index_q] <= filled_line;
      tags[index_q] <= tag;
    end
  end

  assign hit_event  = state == LOOKUP && ticks == 1 && hit;
  assign miss_event = state == LOOKUP && ticks == 1 && !hit;
  assign s_awready = state == IDLE && !arst;
  assign s_arready = state == IDLE && !arst && !s_awvalid;

  // AW と W は独立にハンドシェイクする。W のマスクもそのまま通す。
  assign m_awid = id;
  assign m_awaddr = addr;
  assign m_awlen = len;
  assign m_awvalid = state == WRITE && aw_pending;
  assign m_wdata = s_wdata;
  assign m_wstrb = s_wstrb;
  assign m_wlast = s_wlast;
  assign m_wvalid = state == WRITE && !w_done && s_wvalid;
  assign s_wready = state == WRITE && !w_done && m_wready;
  assign s_bid = m_bid;
  assign s_bresp = m_bresp;
  assign s_bvalid = state == WRITE && m_bvalid;
  assign m_bready = state == WRITE && s_bready;

  assign m_arid = id;
  assign m_araddr = bypass ? addr : {addr[ADDR_WIDTH-1:5], 5'b0};
  assign m_arlen = bypass ? len : 8'd3;
  assign m_arvalid = state == SEND_AR;
  assign m_rready = state == FILL || (state == BYPASS && s_rready);
  assign s_rvalid = state == REPLY || (state == BYPASS && m_rvalid);
  assign s_rid = state == BYPASS ? m_rid : id;
  assign s_rlast = state == BYPASS ? m_rlast : beat == len[1:0];
  assign s_rresp = state == BYPASS ? m_rresp : fill_error;
  assign s_rdata = state == BYPASS ? m_rdata :
                   (refill_used ? refill[word_sel*64+:64] : line_q[word_sel*64+:64]);

  always_ff @(posedge aclk) begin
    if (arst) begin
      state <= IDLE;
      initialized <= '0;
    end else begin
      case (state)
        IDLE: begin
          if (accept_write) begin
            addr <= s_awaddr;
            len <= s_awlen;
            id <= s_awid;
            aw_pending <= 1;
            w_done <= 0;
            state <= WRITE;
          end else if (accept_read) begin
            // A 16 B fetch at offset 24 spans two lines. Forward it unchanged.
            automatic logic skip = s_araddr >= FB_BASE ||
                                   (9'(s_araddr[4:3]) + 9'(s_arlen) >= 4);
            addr <= s_araddr;
            len <= s_arlen;
            id <= s_arid;
            bypass <= skip;
            refill_used <= 0;
            fill_error <= 0;
            beat <= 0;
            ticks <= CW'(HIT_LATENCY - 1);
            state <= skip ? SEND_AR : LOOKUP;
          end
        end
        LOOKUP: begin
          ticks <= ticks - 1'b1;
          if (ticks == 1) state <= hit ? REPLY : SEND_AR;
        end
        SEND_AR: if (m_arready) begin
          state <= bypass ? BYPASS : FILL;
        end
        FILL: if (m_rvalid) begin
          refill <= filled_line;
          fill_error <= fill_error | m_rresp;
          if (m_rlast) begin
            if (install) initialized[group_q] <= 1;
            refill_used <= 1;
            state <= REPLY;
          end
        end
        REPLY: if (s_rready) begin
          if (s_rlast) state <= IDLE;
          else beat <= beat + 1'b1;
        end
        BYPASS: if (m_rvalid && s_rready && m_rlast) state <= IDLE;
        WRITE: begin
          if (m_awready) aw_pending <= 0;
          if (m_wvalid && m_wready && m_wlast) w_done <= 1;
          if (m_bvalid && s_bready) begin
            state <= IDLE;
          end
        end
        default: state <= IDLE;
      endcase
    end
  end
endmodule
