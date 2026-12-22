// メモリのレイアウト
// mmioかどうかなどの情報を保持する
// xv6 for qemuのレイアウトは以下.
// 0000 1000 -- boot ROM, provided by qemu
// 0200 0000 -- CLINT
// 0C00 0000 -- PLIC
// 1000 0000 -- uart0 
// 1000 1000 -- virtio disk 
// 1000 2000 -- ECDSAアクセラレータ (ecdsa_accel, 4KiB). このcpu独自.
// 1000 3000 -- 外部MMIOデバイス (DN_EXTDEV, 4KiB). FPGAではUartHidDevice. このcpu独自.
// 8000 0000 -- boot ROMがここにマシンモードで飛ぶ
//             -カーネルはここでカーネルをロードする
// unused RAM after 80000000.
//
// 上記以外の場所は,vacantにアクセスしたとしてチェック.
// 今はとりあえず、メモリの属性を返すことにしているが、そのうちuncachebleとかの
// フィールド単位で管理するようにする.これは,今はメモリの属性とそれらのフィールドの区分が一致しているからである.

`include "COMMON_PARAMS.svh"
`include "HART_DEFS.svh"

`ifndef MEMORY_LAYOUT_IFDEF
`define MEMORY_LAYOUT_IFDEF

package MemoryLayout;
  import COMMON_PARAMS::*;
  import HART_DEFS::*;

  // ECDSAアクセラレータ (ecdsa_accel) の配置. レジスタのオフセットは accel_defs.vh.
  localparam longint unsigned ACCEL_BASE = 64'h0000_0000_1000_2000;
  localparam longint unsigned ACCEL_SIZE = 64'h0000_0000_0000_1000;

  // ASIC単体テスト。各16 KiB、下位14ビットがCacheCB内のオフセット。
  localparam logic [PADDR_WIDTH-1:0] TEST_IMEM_BASE = 'h0000_8000;
  localparam logic [PADDR_WIDTH-1:0] TEST_DMEM_BASE = 'h0001_0000;
  localparam logic [VADDR_WIDTH-1:0] TEST_RESET_PC = VADDR_WIDTH'(TEST_IMEM_BASE) + 'h80;
  function automatic logic test_mem_hit(input logic [PADDR_WIDTH-1:0] addr, input logic instr);
    return addr[PADDR_WIDTH-1:14] == (instr ? TEST_IMEM_BASE[PADDR_WIDTH-1:14] :
                                             TEST_DMEM_BASE[PADDR_WIDTH-1:14]);
  endfunction

  // ecdsa_accel は下位12ビットだけをデコードする。
  localparam logic [PADDR_WIDTH-1:0] TEST_ACCEL_BASE = 'h0002_0000;
  function automatic device_name_e test_device(input logic [PADDR_WIDTH-1:0] addr);
    if (test_mem_hit(addr, 1'b0)) return DN_DRAM;
    if (addr[PADDR_WIDTH-1:12] == TEST_ACCEL_BASE[PADDR_WIDTH-1:12]) return DN_ACCEL;
    return DN_EXTDEV;
  endfunction

  // [2026-12-19] CoreSystemの外につなぐMMIOデバイス (DN_EXTDEV). 32bit単位でアクセスする.
  // FPGA(KV260)では FPGA_EMU/src/UartHidDevice.sv (UART経由のキーボード/マウス) がここにある.
  localparam longint unsigned EXTDEV_BASE = 64'h0000_0000_1000_3000;
  localparam longint unsigned EXTDEV_SIZE = 64'h0000_0000_0000_1000;

  // [2026-12-15] フレームバッファの領域. DRAMの中にあるが,D$を通さずにreq_to_fbへ出す(MMIO扱い).
  // ASICは外部リンク経由で外部FPGAへ, FPGA(KV260)はFbAxiBridge経由でPSのDDRへ書く.
  // [2026-12-19] KV260でもPSのDisplayPortがDDRから直接読んで表示するため,FPGAでもD$を通さないようにした.
  // test/linux/platform.dts の framebuffer, vitis/src/main.c の FB_PS_ADDR と合わせること.
  localparam longint unsigned FB_BASE = 64'h0000_0000_83f0_0000;
  localparam longint unsigned FB_SIZE = 64'h0000_0000_0010_0000;

  localparam int unsigned NUM_OF_PMA = 8;

  typedef struct packed {
    logic [PADDR_WIDTH-1:0] start_addr;
    logic [PADDR_WIDTH-1:0] size;
    logic is_mmio;
    // logic cacheble;
    // logic executable;
  } pma_t;

  localparam pma_t pma[NUM_OF_PMA] = '{
      // ブートローダ
      '{
          start_addr: PADDR_WIDTH'(unsigned'(32'h0000_1000)),
          size: PADDR_WIDTH'(unsigned'(32'h0100_0000)),
          is_mmio: 1
      },
      // CLINT
      '{
          start_addr: PADDR_WIDTH'(unsigned'(32'h0200_0000)),
          size: PADDR_WIDTH'(unsigned'(32'h0001_0000)),
          is_mmio: 1
      },
      // PLIC
      '{
          start_addr: PADDR_WIDTH'(32'h0c00_0000),
          size: PADDR_WIDTH'(32'h0400_0000),
          is_mmio: 1
      },
      // UART0
      '{
          start_addr: PADDR_WIDTH'(32'h1000_0000),
          size: PADDR_WIDTH'(32'h0000_0100),
          is_mmio: 1
      },
      // ECDSAアクセラレータ
      '{
          start_addr: PADDR_WIDTH'(ACCEL_BASE),
          size: PADDR_WIDTH'(ACCEL_SIZE),
          is_mmio: 1
      },
      // 外部MMIOデバイス
      '{
          start_addr: PADDR_WIDTH'(EXTDEV_BASE),
          size: PADDR_WIDTH'(EXTDEV_SIZE),
          is_mmio: 1
      },
      // フレームバッファ (RAMより前に置く. get_pma_idxは最初に一致したものを返す)
      '{
          start_addr: PADDR_WIDTH'(FB_BASE),
          size: PADDR_WIDTH'(FB_SIZE),
          is_mmio: 1
      },
      // RAM
      '{
          start_addr: PADDR_WIDTH'(DRAM_BASE),
          size: PADDR_WIDTH'(DRAM_SIZE),
          is_mmio: 0
      }
  };

  function automatic int unsigned get_pma_idx(input logic [PADDR_WIDTH-1:0] paddr_origin);
    for (int unsigned i = 0; i < NUM_OF_PMA; i++) begin
      // start+sizeがPADDR_WIDTHで溢れないように64bitで比較する.
      if (64'(pma[i].start_addr) <= 64'(paddr_origin) && 64'(paddr_origin) < 64'(pma[i].start_addr) + 64'(pma[i].size)) begin
        return i;
      end
    end
    return 99;
  endfunction

  // そのメモリの属性を返す.
  function automatic pma_type_e get_pma_type(input logic [PADDR_WIDTH-1:0] paddr_origin);
    int unsigned pma_idx = get_pma_idx(paddr_origin);
    if (pma_idx == 99) begin
      return PMA_NONE;
    end else begin
      if (pma[pma_idx].is_mmio) begin
        return PMA_MMIO;
      end else begin
        return PMA_MEMORY;
      end
    end
  endfunction


  // デバイス名を返す. lsuとかでどのデバイスにアクセスすればいいかの判別とかに使う.
  // function automatic device_name_e get_device_name(input logic [PADDR_WIDTH-1:0] paddr_origin);
  //   int unsigned pma_idx = get_pma_idx(paddr_origin);
  //   case (pma_idx)
  //     0: return DN_BOOTLOADER;
  //     1: return DN_CLINT;
  //     2: return DN_PLIC;
  //     3: return DN_UART;
  //     4: return DN_DRAM;
  //     default: return DN_NONE;
  //   endcase
  // endfunction

    function automatic device_name_e get_device_name(
      input logic [PADDR_WIDTH-1:0] paddr_origin
  );

    // bootloader:
    // start = 0x0000_1000
    // size  = 0x0100_0000
    // end   = 0x0100_1000
    if (PADDR_WIDTH'(64'h0000_0000_0000_1000) <= paddr_origin &&
        paddr_origin < PADDR_WIDTH'(64'h0000_0000_0100_1000)) begin
      return DN_BOOTLOADER;
    end

    // CLINT:
    // start = 0x0200_0000
    // size  = 0x0001_0000
    // end   = 0x0201_0000
    else if (PADDR_WIDTH'(64'h0000_0000_0200_0000) <= paddr_origin &&
             paddr_origin < PADDR_WIDTH'(64'h0000_0000_0201_0000)) begin
      return DN_CLINT;
    end

    // PLIC:
    // start = 0x0c00_0000
    // size  = 0x0400_0000
    // end   = 0x1000_0000
    else if (PADDR_WIDTH'(64'h0000_0000_0c00_0000) <= paddr_origin &&
             paddr_origin < PADDR_WIDTH'(64'h0000_0000_1000_0000)) begin
      return DN_PLIC;
    end

    // UART0:
    // start = 0x1000_0000
    // size  = 0x0000_0100
    // end   = 0x1000_0100
    else if (PADDR_WIDTH'(64'h0000_0000_1000_0000) <= paddr_origin &&
             paddr_origin < PADDR_WIDTH'(64'h0000_0000_1000_0100)) begin
      return DN_UART;
    end

    // ECDSAアクセラレータ:
    // start = ACCEL_BASE (0x1000_2000)
    // size  = ACCEL_SIZE (0x0000_1000)
    // end   = 0x1000_3000
    else if (ACCEL_BASE <= 64'(paddr_origin) && 64'(paddr_origin) < ACCEL_BASE + ACCEL_SIZE) begin
      return DN_ACCEL;
    end

    // 外部MMIOデバイス:
    // start = EXTDEV_BASE (0x1000_3000)
    // size  = EXTDEV_SIZE (0x0000_1000)
    else if (EXTDEV_BASE <= 64'(paddr_origin) && 64'(paddr_origin) < EXTDEV_BASE + EXTDEV_SIZE) begin
      return DN_EXTDEV;
    end

    // フレームバッファ (DRAMの中にあるので,DRAMより先に判定する)
    else if (FB_BASE <= 64'(paddr_origin) && 64'(paddr_origin) < FB_BASE + FB_SIZE) begin
      return DN_FB;
    end

    // RAM:
    // start = DRAM_BASE (0x8000_0000)
    // size  = DRAM_SIZE
    // end   = PADDR_TOP
    // PADDR_TOPはPADDR_WIDTHで表現できない(2^PADDR_WIDTHになりうる)ので64bitで比較する.
    else if (DRAM_BASE <= 64'(paddr_origin) && 64'(paddr_origin) < PADDR_TOP) begin
      return DN_DRAM;
    end

    else begin
      return DN_NONE;
    end

  endfunction


endpackage

`endif
