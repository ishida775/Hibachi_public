#include "ff.h"
#include "xil_cache.h"
#include "xil_printf.h"
#include "xil_types.h"
#include "xparameters.h"
#include "xgpiops.h"
#include "sleep.h"
#include "display.h"
#include "usb_hid.h"

#include <string.h>
// A53アプリ:
//   psu_ddr_0 の 0x00000000 から配置
// xv6:
//   PS側アドレス 0x10000000 から
//   0x10000000 + 0x0040AD60
//   = 0x1040AD60 まで使用
#define LOAD_ADDR ((UINTPTR)0x10000000U)
#define CHUNK_SIZE (64U * 1024U)
#define KERNEL_MEM_SIZE (0x0040AD60U)

/*
 * [2026-12-19] フレームバッファ (src/MemoryLayout.svh の FB_BASE).
 *   Hibachi側アドレス 0x83f00000 -> PS側アドレス 0x13f00000 (FbAxiBridge -> S_AXI_HP2_FPD)
 *   640x480 RGB565, stride 1280B (test/linux/platform.dts の simple-framebuffer と同じ)
 * kernel.bin はこの手前までに収める.
 */
#define FB_PS_ADDR ((UINTPTR)0x13f00000U)
#define FB_REGION_SIZE (1024U * 1024U)
#define FB_WIDTH 640U
#define FB_HEIGHT 480U
#define FB_STRIDE (FB_WIDTH * 2U)
#define MAX_LOAD_SIZE ((u32)(FB_PS_ADDR - LOAD_ADDR))

/*
 * KV260 / Zynq UltraScale+ MPSoC
 *
 * pl_resetn0 is controlled through PS GPIO.
 * [2026-12-20] pl_resetn0..3 は EMIO GPIO の 95..92 番 (bank 5 の bit 31..28).
 *   XGpioPs のピン番号では EMIO n = 78 + n なので,pl_resetn0 は 173.
 *   (psu_init の psu_ps_pl_reset_config も 0xFF0A0054 (DATA_5) の bit 31 を操作している.
 *    以前の 95 は EMIO 17 で,PLのリセットになっていなかった.)
 *
 * pl_resetn is active-low:
 *   0: reset assert
 *   1: reset deassert
 */
#define PL_RESETN0_GPIO_PIN 173U

/*
 * [2026-12-20] Hibachiの状態 (FPGA_EMU/src/TopWrapper.v の ps_status / ps_ack).
 *   EMIO 0..31 = XGpioPs ピン 78..109 = bank 3, EMIO 32..63 = ピン 110..141 = bank 4.
 */
#define MON_BANK 3U
#define MON_PC_BANK 4U
#define MON_ACK_PIN (78U + 12U)
#define MON_SEL0_PIN (78U + 13U) /* ps_ack[15:13]: bank 4 に出す値の選択 */
#define MON_SEL1_PIN (78U + 14U)
#define MON_SEL2_PIN (78U + 15U)
#define MON_SEL3_PIN (78U + 17U)
#define MON_SEL4_PIN (78U + 18U)
#define MON_CAPTURE_PIN (78U + 16U)
#define MON_TOGGLE (1U << 8)
#define MON_RUNNING (1U << 9)
#define MON_EXECUTED (1U << 10)
#define MON_BTN (1U << 11)

static XGpioPs Gpio;

static int pl_reset_init(void)
{
    XGpioPs_Config *Config;
    int Status;

#if defined(XPAR_XGPIOPS_0_DEVICE_ID)
    Config = XGpioPs_LookupConfig(XPAR_XGPIOPS_0_DEVICE_ID);
#else
    /*
     * Newer SDT-based BSPs may use BASEADDR lookup.
     * If this does not compile in your environment, use the DEVICE_ID branch above.
     */
    Config = XGpioPs_LookupConfig(XPAR_XGPIOPS_0_BASEADDR);
#endif

    if (Config == NULL)
    {
        xil_printf("ERROR: XGpioPs_LookupConfig failed\r\n");
        return -1;
    }

    Status = XGpioPs_CfgInitialize(&Gpio, Config, Config->BaseAddr);
    if (Status != XST_SUCCESS)
    {
        xil_printf("ERROR: XGpioPs_CfgInitialize failed: %d\r\n", Status);
        return -1;
    }

    XGpioPs_SetDirectionPin(&Gpio, PL_RESETN0_GPIO_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, PL_RESETN0_GPIO_PIN, 1);

    /* ps_ack (EMIO 12) は出力, ほかの EMIO 0..11 は入力. */
    XGpioPs_SetDirectionPin(&Gpio, MON_ACK_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_ACK_PIN, 1);
    XGpioPs_SetDirectionPin(&Gpio, MON_SEL0_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_SEL0_PIN, 1);
    XGpioPs_SetDirectionPin(&Gpio, MON_SEL1_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_SEL1_PIN, 1);
    XGpioPs_SetDirectionPin(&Gpio, MON_SEL2_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_SEL2_PIN, 1);
    XGpioPs_SetDirectionPin(&Gpio, MON_SEL3_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_SEL3_PIN, 1);
    XGpioPs_WritePin(&Gpio, MON_SEL3_PIN, 0);
    XGpioPs_SetDirectionPin(&Gpio, MON_SEL4_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_SEL4_PIN, 1);
    XGpioPs_WritePin(&Gpio, MON_SEL4_PIN, 0);
    XGpioPs_SetDirectionPin(&Gpio, MON_CAPTURE_PIN, 1);
    XGpioPs_SetOutputEnablePin(&Gpio, MON_CAPTURE_PIN, 1);
    XGpioPs_WritePin(&Gpio, MON_CAPTURE_PIN, 0);
    XGpioPs_WritePin(&Gpio, MON_SEL2_PIN, 0);
    XGpioPs_WritePin(&Gpio, MON_SEL0_PIN, 0);
    XGpioPs_WritePin(&Gpio, MON_SEL1_PIN, 0);

    return 0;
}

/*
 * [2026-12-20] Hibachiのリセット/ボタンの変化と,Hibachiが送信した文字を PS UART に出す.
 *   文字は行頭に "hibachi| " を付けて出す.
 */
/*
 * [2026-12-20] HibachiがDDRに書いているかを見る.
 *   Hibachiのメモリ (PS 0x10000000〜0x13efffff) を 1MiB ごとに区切り,4KiBごとに1語ずつ読んだ和を比べる.
 *   (HibachiのD$はライトバックなので,キャッシュから追い出された分だけが見える.)
 */
#define MEMMON_CHUNK (1024U * 1024U)
#define MEMMON_NUM ((u32)(FB_PS_ADDR - LOAD_ADDR) / MEMMON_CHUNK)
static u32 memmon_sum[MEMMON_NUM];

static u32 memmon_chunk_sum(u32 i)
{
    u32 sum = 0;
    for (u32 off = 0; off < MEMMON_CHUNK; off += 4096U)
        sum = sum * 31U + *(volatile u32 *)(LOAD_ADDR + (UINTPTR)i * MEMMON_CHUNK + off);
    return sum;
}

static void memmon_snapshot(void)
{
    for (u32 i = 0; i < MEMMON_NUM; i++)
        memmon_sum[i] = memmon_chunk_sum(i);
}

/* 変わった区間を Hibachi のアドレスで出す. */
static void memmon_report(void)
{
    int any = 0;
    for (u32 i = 0; i < MEMMON_NUM; i++)
    {
        u32 s = memmon_chunk_sum(i);
        if (s != memmon_sum[i])
        {
            if (!any)
                xil_printf("hibachi: memory written at");
            xil_printf(" %08lx", (unsigned long)(0x80000000UL + i * MEMMON_CHUNK));
            memmon_sum[i] = s;
            any = 1;
        }
    }
    if (any)
        xil_printf(" (1MiB each)\r\n");
}

static u32 mon_prev;
static u32 mon_ack;
static int mon_line_start = 1;
static int mon_char_seen; /* 前回の cpu_report から文字が来たか */

/* TopWrapper の保持レジスタをページごとに読む。同期化と出力レジスタを待つ。 */
static u32 cpu_page(u32 sel)
{
    XGpioPs_WritePin(&Gpio, MON_SEL0_PIN, sel & 1U);
    XGpioPs_WritePin(&Gpio, MON_SEL1_PIN, (sel >> 1) & 1U);
    XGpioPs_WritePin(&Gpio, MON_SEL2_PIN, (sel >> 2) & 1U);
    XGpioPs_WritePin(&Gpio, MON_SEL3_PIN, (sel >> 3) & 1U);
    XGpioPs_WritePin(&Gpio, MON_SEL4_PIN, (sel >> 4) & 1U);
    usleep(10);
    return XGpioPs_Read(&Gpio, MON_PC_BANK);
}

static void cpu_report(void)
{
    if (!(XGpioPs_Read(&Gpio, MON_BANK) & MON_RUNNING))
        return;
    /* 前回の応答を反転して要求。PSだけ再起動した場合にも対応する。 */
    u32 token = 1U ^ ((cpu_page(7) >> 23) & 1U);
    XGpioPs_WritePin(&Gpio, MON_CAPTURE_PIN, token);
    u32 progress = 0;
    for (int retry = 0; retry < 10; retry++)
    {
        progress = cpu_page(7);
        if ((progress >> 23) == ((0xA5U << 1) | token))
            break;
    }
    if ((progress >> 23) != ((0xA5U << 1) | token))
    {
        xil_printf("hibachi: debug snapshot timeout (check bitstream/ELF)\r\n");
        return;
    }
    u32 pc = cpu_page(0);
    u32 st = XGpioPs_Read(&Gpio, MON_BANK);
    u32 head = cpu_page(4), al = cpu_page(5), q = cpu_page(6);
    static const char priv_name[4] = {'U', 'S', '?', 'M'};
    u32 traps = (st >> 22) & 0x3FFU;
    xil_printf("hibachi: pc=%08lx priv=%c traps=%lu last trap: %s cause=%lu\r\n",
               (unsigned long)pc, priv_name[(st >> 13) & 3U], (unsigned long)traps,
               ((st >> 21) & 1U) ? "interrupt" : "exception", (unsigned long)((st >> 15) & 0x3FU));
    if (traps != 0U)
    {
        u32 tpc = cpu_page(1), tval_lo = cpu_page(2), tval_hi = cpu_page(3);
        xil_printf("hibachi: first trap at pc=%08lx tval=%08lx%08lx\r\n",
                   (unsigned long)tpc, (unsigned long)tval_hi, (unsigned long)tval_lo);
    }
    /* 配列の添字は LSU.sv の ld_state_t / st_state_t。15 は該当エントリなし。 */
    static const char *const ld[16] = {
        "arrival","pre_tlb","tlb","pre_cache","pre_amo","pre_mmio","cache_wait","amo_wait",
        "mmio_wait","done","page_fault","access_fault","none","?","?","-"};
    static const char *const store[16] = {
        "arrival","pre_tlb","pre_sc_tlb","tlb","sc_tlb","amo_rs2","pre_sc","pre_mmio",
        "pre_exec","done","done_no_out","page_fault","access_fault","none","?","-"};
    unsigned valid = (al >> 25) & 1U;
    xil_printf("hibachi: AL head=%08lx valid=%u done=%u ld=%u st=%u rp=%u wp=%u used=%u commit_cycles=%u\r\n",
               (unsigned long)head, valid, (al >> 26) & 1U, (al >> 27) & 1U, (al >> 28) & 1U,
               al & 255U, (al >> 8) & 255U, (al >> 16) & 255U, progress & 65535U);
    xil_printf("hibachi: LDQ=%u STQ=%u head_ld=%s head_st=%s cache_wait=%u dc_full=%u dc_resp=%u mmio_full=%u alloc_stall=%u fence_block=%u\r\n",
               q & 255U, (q >> 8) & 255U, valid ? ld[(q >> 24) & 15U] : "-",
               valid ? store[q >> 28] : "-", (q >> 16) & 255U, (al >> 29) & 1U,
               (progress >> 18) & 1U, (al >> 30) & 1U, (progress >> 16) & 1U, (progress >> 17) & 1U);
    u32 mmu = cpu_page(22);
    if ((mmu >> 24) == 0xD2U) {
        static const char *const walk[] = {"idle", "send2", "wait2", "send1", "wait1", "send0", "wait0", "?"};
        xil_printf("hibachi: DTLB stall=%u flush=%u no_room=%u draining=%u PW=%s src=%s seen_since_commit dt_req=%u dt_res=%u dt_walk=%u pw_req=%u pw_res=%u\r\n",
                   mmu & 1U, (mmu >> 1) & 1U, (mmu >> 2) & 1U, (mmu >> 3) & 1U,
                   walk[(mmu >> 4) & 7U], !(mmu & 0x70U) ? "-" : ((mmu & 128U) ? "D" : "I"),
                   (mmu >> 8) & 1U, (mmu >> 9) & 1U, (mmu >> 10) & 1U,
                   (mmu >> 11) & 1U, (mmu >> 12) & 1U);
    }
    u32 axi = cpu_page(21);
    if ((axi >> 24) == 0xC2U)
    {
        u32 ic = cpu_page(16), transfers = cpu_page(19), addr = cpu_page(20);
        static const char *const state[] = {"normal","drain","invalidate","?"};
        static const char *const source[] = {"input","wb","replay","tmb","is","aq","idle","?"};
        static const char *const block[] = {"alloc","allocating","pre_wb","wb","pre_req","waiting","updated","none"};
        xil_printf("hibachi: IC aq=%u state=%s src=%s mshr_full=%u tmb_full=%u way_full=%u\r\n",
                   ic & 15U, state[(ic >> 4) & 3U], source[(ic >> 9) & 7U],
                   (ic >> 6) & 1U, (ic >> 7) & 1U, (ic >> 8) & 1U);
        for (u32 i = 0; i < 2; i++)
        {
            u32 m = ic >> (12 + 10*i);
            if (m & 512U)
                xil_printf("hibachi: MSHR%u line=%08lx queued=%u blocks=%s/%s\r\n", i,
                           (unsigned long)cpu_page(17+i), (m >> 6) & 7U, block[m & 7U], block[(m >> 3) & 7U]);
            else
                xil_printf("hibachi: MSHR%u idle queued=%u\r\n", i, (m >> 6) & 7U);
        }
        xil_printf("hibachi: IAXI ar=%u r=%u addr=%08lx arvalid=%u arready=%u rvalid=%u rready=%u err=%u\r\n",
                   transfers & 65535U, transfers >> 16, (unsigned long)addr, axi & 1U, (axi >> 1) & 1U,
                   (axi >> 2) & 1U, (axi >> 3) & 1U, (axi >> 4) & 3U);
    }
    u32 fe = cpu_page(15);
    if ((fe >> 24) == 0xF1U)
    {
        u32 mtvec = cpu_page(8), mepc = cpu_page(9), redirect = cpu_page(10);
        u32 first = cpu_page(11), last = cpu_page(12), response = cpu_page(13), counts = cpu_page(14);
        xil_printf("hibachi: FE now=%c mtvec=%08lx mepc=%08lx redirect=%08lx first_va=%08lx last_va=%08lx last_pa=%08lx\r\n",
                   priv_name[fe & 3U], (unsigned long)mtvec, (unsigned long)mepc, (unsigned long)redirect,
                   (unsigned long)first, (unsigned long)last, (unsigned long)response);
        xil_printf("hibachi: I$ seen=%u req=%u res=%u ic_stall=%u pc_stall=%u s3=%u s4=%u s5=%u s6=%u itlb_stall=%u mem_ready=%u\r\n",
                   (fe >> 2) & 1U, counts & 65535U, counts >> 16, (fe >> 3) & 1U, (fe >> 4) & 1U,
                   (fe >> 5) & 1U, (fe >> 6) & 1U, (fe >> 7) & 1U, (fe >> 8) & 1U,
                   (fe >> 9) & 1U, (fe >> 10) & 1U);
    }
    else
        xil_printf("hibachi: FE monitor unavailable (check bitstream)\r\n");
}

static void hibachi_monitor_init(void)
{
    u32 st = XGpioPs_Read(&Gpio, MON_BANK);
    /* PL側に残っている文字は捨てて,トグルを合わせる. */
    mon_ack = (st & MON_TOGGLE) ? 1U : 0U;
    XGpioPs_WritePin(&Gpio, MON_ACK_PIN, mon_ack);
    mon_prev = st;
    xil_printf("hibachi: %s, button %s\r\n",
               (st & MON_RUNNING) ? "running (reset released)" : "in reset",
               (st & MON_BTN) ? "released" : "pressed");
}

static void hibachi_monitor_poll(void)
{
    u32 st = XGpioPs_Read(&Gpio, MON_BANK);
    u32 diff = st ^ mon_prev;

    if (diff & MON_BTN)
        xil_printf("\r\nhibachi: button %s\r\n", (st & MON_BTN) ? "released" : "pressed");
    if (diff & MON_RUNNING)
    {
        xil_printf("\r\nhibachi: %s\r\n", (st & MON_RUNNING) ? "reset released, CPU starts" : "reset asserted");
        mon_line_start = 1;
    }
    if ((diff & MON_EXECUTED) && (st & MON_EXECUTED))
        xil_printf("\r\nhibachi: CPU is executing instructions\r\n");

    /* 文字が来ていれば1文字受け取る. */
    u32 tog = (st & MON_TOGGLE) ? 1U : 0U;
    if (tog != mon_ack)
    {
        char c = (char)(st & 0xFFU);
        if (mon_line_start)
        {
            xil_printf("hibachi| ");
            mon_line_start = 0;
        }
        if (c == '\n')
        {
            xil_printf("\r\n");
            mon_line_start = 1;
        }
        else if (c != '\r')
        {
            outbyte(c);
        }
        mon_ack = tog;
        XGpioPs_WritePin(&Gpio, MON_ACK_PIN, mon_ack);
        mon_char_seen = 1;
    }
    mon_prev = st;
}

static void pl_reset_assert(void)
{
    XGpioPs_WritePin(&Gpio, PL_RESETN0_GPIO_PIN, 0);

    __asm__ volatile("dsb sy");
    __asm__ volatile("isb");

    usleep(10);
}

static void pl_reset_deassert(void)
{
    XGpioPs_WritePin(&Gpio, PL_RESETN0_GPIO_PIN, 1);

    __asm__ volatile("dsb sy");
    __asm__ volatile("isb");

    usleep(10);
}

int main(void)
{
    FATFS fatfs;
    FIL fil;
    FRESULT fr;
    UINT br;
    u32 total = 0U;

    static u8 io_buf[CHUNK_SIZE] __attribute__((aligned(64)));

    xil_printf("\r\nloader start\r\n");

    if (pl_reset_init() != 0)
    {
        xil_printf("ERROR: PL reset init failed\r\n");
        return -1;
    }

    /*
     * まず PL を reset に入れる。
     * pl_resetn0 は active-low なので 0 で reset assert。
     */
    pl_reset_assert();
    xil_printf("PL reset asserted\r\n");
    hibachi_monitor_init();

    fr = f_mount(&fatfs, "0:/", 1);
    if (fr != FR_OK)
    {
        xil_printf("ERROR: f_mount failed: %d\r\n", fr);
        return -1;
    }

    fr = f_open(&fil, "0:/kernel.bin", FA_READ);
    if (fr != FR_OK)
    {
        xil_printf("ERROR: f_open 0:/kernel.bin failed: %d\r\n", fr);
        return -1;
    }

    FSIZE_t file_size = f_size(&fil);

    if (file_size == 0U)
    {
        xil_printf("ERROR: kernel.bin size is zero\r\n");
        f_close(&fil);
        return -1;
    }

    /* Linux (fw_payload.bin) も載せられるよう,上限はフレームバッファの手前まで. */
    if (file_size > MAX_LOAD_SIZE)
    {
        xil_printf("ERROR: kernel.bin too large (overlaps framebuffer)\r\n");
        xil_printf("kernel.bin size = %u bytes, max = %u bytes\r\n",
                   (u32)file_size, MAX_LOAD_SIZE);
        f_close(&fil);
        return -1;
    }

    xil_printf("kernel.bin size = %u bytes\r\n", (u32)file_size);
    xil_printf("max image size  = %u bytes\r\n", MAX_LOAD_SIZE);
    xil_printf("load address    = 0x%08lx\r\n", (unsigned long)LOAD_ADDR);

    while (total < (u32)file_size)
    {
        UINT req = CHUNK_SIZE;

        if (((u32)file_size - total) < CHUNK_SIZE)
        {
            req = (UINT)((u32)file_size - total);
        }

        fr = f_read(&fil, io_buf, req, &br);
        if (fr != FR_OK)
        {
            xil_printf("ERROR: f_read failed: %d\r\n", fr);
            f_close(&fil);
            return -1;
        }

        if (br == 0U)
        {
            xil_printf("ERROR: unexpected EOF\r\n");
            f_close(&fil);
            return -1;
        }

        memcpy((void *)(LOAD_ADDR + total), io_buf, br);
        total += br;
    }

    f_close(&fil);

    /*
     * [2026-12-20] イメージの後ろからフレームバッファの手前まで,Hibachiのメモリをすべて0にする.
     *   (シミュレーションと同じ状態にする. 以前は xv6 の .bss 分 (KERNEL_MEM_SIZE) だけだった.
     *    DDRには前回の内容が残っているので,0を前提にした領域があると実機でだけおかしくなる.)
     */
    u32 image_size = MAX_LOAD_SIZE;
    if (total < image_size)
    {
        u32 zero_size = image_size - total;
        memset((void *)(LOAD_ADDR + (UINTPTR)total), 0, zero_size);
        xil_printf("zeroed memory after the image = %u bytes\r\n", zero_size);
    }

    /*
     * [2026-12-20] フレームバッファにカラーバー(8色)を描いておく.
     * これが映ればDisplayPort側はOK. Hibachiが描き始めると上書きされる
     * (xv6はフレームバッファを使わないので,xv6ではカラーバーのまま).
     */
    memset((void *)FB_PS_ADDR, 0, FB_REGION_SIZE);
    {
        static const u16 bars[8] = {
            0xFFFF, 0xFFE0, 0x07FF, 0x07E0, 0xF81F, 0xF800, 0x001F, 0x0000,
        }; /* 白 黄 シアン 緑 マゼンタ 赤 青 黒 (RGB565) */
        for (u32 y = 0; y < FB_HEIGHT; y++)
        {
            u16 *line = (u16 *)(FB_PS_ADDR + (UINTPTR)y * FB_STRIDE);
            for (u32 x = 0; x < FB_WIDTH; x++)
                line[x] = bars[x / (FB_WIDTH / 8U)];
        }
    }

    /*
     * CPU が DDR に書いた内容を PL から見えるようにする。
     * raw binary には ELF の .bss が含まれないため、0埋めした範囲もflushする。
     */
    Xil_DCacheFlushRange((INTPTR)LOAD_ADDR, image_size);
    Xil_DCacheFlushRange((INTPTR)FB_PS_ADDR, FB_REGION_SIZE);

    __asm__ volatile("dsb sy");
    __asm__ volatile("isb");

    xil_printf("loaded %u bytes to 0x%08lx\r\n",
               total, (unsigned long)LOAD_ADDR);
    xil_printf("D-cache flushed %u bytes\r\n", image_size);

    /*
     * kernel.bin のロードと flush が終わったので PL reset 解除。
     * ここで PL 側 CPU が動き始める。
     * [2026-12-20] DisplayPort の初期化より先に解除する (DisplayPort で止まっても CPU は動くように).
     */
    sleep(1);
    memmon_snapshot();
    // xHCI と DPDMA が DDR 上の記述子を直接読む。USB 初期化中は CPU をリセットに保つ。
    Xil_DCacheDisable();
    usb_hid_init(&Gpio);
    pl_reset_deassert();

    xil_printf("PL reset deasserted\r\n");
    xil_printf("loader done\r\n");
    hibachi_monitor_poll();

    /*
     * [2026-12-19] DisplayPort出力 (KV260 の HDMI(J5) / DisplayPort(J6)).
     * DPDMAドライバはディスクリプタをキャッシュ操作なしで書くので,先にD-cacheを切る.
     * 失敗してもCPUの動作には影響しない.
     */
    if (display_init(FB_PS_ADDR, FB_WIDTH, FB_HEIGHT, FB_STRIDE) != XST_SUCCESS)
    {
        xil_printf("WARNING: display init failed, continuing without video\r\n");
    }

    /* [2026-12-20] Hibachiがフレームバッファに書いたかを知らせる (D-cacheは切ってあるのでDDRを直接読む). */
    u32 fb_sum_prev = 0;
    u32 poll_count = 0;
    while (1)
    {
        /* VSYNCごとのDPDMA再起動と,ケーブル抜き差し(HPD)の監視. */
        display_poll();
        usb_hid_poll();
        hibachi_monitor_poll();

        if (++poll_count >= 2000000U)
        {
            poll_count = 0;
            u32 sum = 0;
            for (u32 off = 0; off < FB_STRIDE * FB_HEIGHT; off += 4096U)
                sum = sum * 31U + *(volatile u32 *)(FB_PS_ADDR + off);
            if (sum != fb_sum_prev)
            {
                xil_printf("fb: contents changed (sample sum 0x%08lx)\r\n", (unsigned long)sum);
                fb_sum_prev = sum;
            }
            memmon_report();
            /* 約3回に1回 (文字が来ていなければ) PCを出す. */
            static u32 report_tick;
            if (++report_tick >= 3U)
            {
                report_tick = 0;
                if (!mon_char_seen)
                    cpu_report();
                mon_char_seen = 0;
            }
        }
    }

    return 0;
}
