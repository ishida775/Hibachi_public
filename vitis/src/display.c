/*
 * [2026-12-19] PSのDisplayPortで,Hibachiのフレームバッファ(PS DDR上, RGB565)を表示する.
 * Vitis付属の dpdma ドライバの例 (xdpdma_video_example.c, xdppsu_interrupt.c) をもとに,
 * 割り込みを使わずポーリングで動くようにしたもの.
 */
#include "display.h"

#include "sleep.h"
#include "xavbuf.h"
#include "xavbuf_clk.h"
#include "xdpdma.h"
#include "xdppsu.h"
#include "xil_printf.h"
#include "xil_io.h"
#include "xparameters.h"
/* XTime_GetTime, COUNTS_PER_SECOND. SDT (Vitis 2024.2 の既定) の BSP では xiltimer にある. */
#ifdef SDT
#include "xiltimer.h"
#else
#include "xtime_l.h"
#endif

#define VIDEO_MODE XVIDC_VM_640x480_60_P
#define HPD_POLL_MS 100U

static XDpPsu DpPsu;
static XAVBuf AVBuf;
static XDpDma DpDma;
static XDpDma_FrameBuffer FrameBuffer;

static int initialized;
static int link_up;
static XTime next_poll;

static u32 hpd_state(void)
{
    return XDpPsu_ReadReg(DpPsu.Config.BaseAddr, XDPPSU_INTERRUPT_SIG_STATE) &
           XDPPSU_INTERRUPT_SIG_STATE_HPD_STATE_MASK;
}

/* 受信側(モニタ, STDP4320)を起こす. 1回目は失敗することがあるので2回書く. */
static void wakeup_sink(void)
{
    u8 data = 0x1;
    XDpPsu_AuxWrite(&DpPsu, XDPPSU_DPCD_SET_POWER_DP_PWR_VOLTAGE, 1, &data);
    XDpPsu_AuxWrite(&DpPsu, XDPPSU_DPCD_SET_POWER_DP_PWR_VOLTAGE, 1, &data);
}

static int train_link(void)
{
    XDpPsu_LinkConfig *link = &DpPsu.LinkConfig;

    if (XDpPsu_GetRxCapabilities(&DpPsu) != XST_SUCCESS)
        return XST_FAILURE;
    if (XDpPsu_SetEnhancedFrameMode(&DpPsu, link->SupportEnhancedFramingMode ? 1 : 0) != XST_SUCCESS)
        return XST_FAILURE;
    if (XDpPsu_SetLaneCount(&DpPsu, link->MaxLaneCount) != XST_SUCCESS)
        return XST_FAILURE;
    if (XDpPsu_SetLinkRate(&DpPsu, link->MaxLinkRate) != XST_SUCCESS)
        return XST_FAILURE;
    if (XDpPsu_SetDownspread(&DpPsu, link->SupportDownspreadControl) != XST_SUCCESS)
        return XST_FAILURE;
    return XDpPsu_EstablishLink(&DpPsu);
}

static void setup_video_stream(void)
{
    XDpPsu_SetColorEncode(&DpPsu, XDPPSU_CENC_RGB);
    XDpPsu_CfgMsaSetBpc(&DpPsu, XVIDC_BPC_8);
    XDpPsu_CfgMsaUseStandardVideoMode(&DpPsu, VIDEO_MODE);
    XAVBuf_SetPixelClock(DpPsu.MsaConfig.PixelClockHz);

    XDpPsu_WriteReg(DpPsu.Config.BaseAddr, XDPPSU_SOFT_RESET, 0x1);
    usleep(10);
    XDpPsu_WriteReg(DpPsu.Config.BaseAddr, XDPPSU_SOFT_RESET, 0x0);
    XDpPsu_SetMsaValues(&DpPsu);

    /* AV_BUF_SRST_REG */
    XDpPsu_WriteReg(DpPsu.Config.BaseAddr, 0xB124, 0x3);
    usleep(10);
    XDpPsu_WriteReg(DpPsu.Config.BaseAddr, 0xB124, 0x0);
}

/* HPDがつながっているときに,リンクを張って映像を出す. */
static void start_output(void)
{
    xil_printf("display: monitor detected (HPD), training link\r\n");
    XDpPsu_EnableMainLink(&DpPsu, 0);
    wakeup_sink();

    for (int retry = 0; retry < 3; retry++) {
        usleep(100000);
        u32 st = train_link();
        if (st == XST_DEVICE_NOT_FOUND) {
            xil_printf("display: no response on AUX channel\r\n");
            break;
        }
        if (st != XST_SUCCESS) {
            xil_printf("display: training attempt %d failed (%lu)\r\n", retry + 1, (unsigned long)st);
            continue;
        }
        xil_printf("display: link trained (lanes=%d, rate=0x%02x), starting video\r\n",
                   DpPsu.LinkConfig.LaneCount, DpPsu.LinkConfig.LinkRate);

        XDpDma_DisplayGfxFrameBuffer(&DpDma, &FrameBuffer);
        setup_video_stream();
        XDpPsu_EnableMainLink(&DpPsu, 1);
        if (XDpPsu_CheckLinkStatus(&DpPsu, DpPsu.LinkConfig.LaneCount) == XST_SUCCESS) {
            link_up = 1;
            xil_printf("display: link up (lanes=%d, rate=0x%02x), 640x480@60\r\n",
                       DpPsu.LinkConfig.LaneCount, DpPsu.LinkConfig.LinkRate);
            return;
        }
    }
    xil_printf("display: link training failed (retry on next HPD poll)\r\n");
}

int display_init(UINTPTR fb_addr, u32 width, u32 height, u32 stride_bytes)
{
    /* psu_init.tcl の L1_PLL_STATUS_READ_1。未ロック時に DP PHY の初期化で
     * 待ち続けると、同じ A53 で動く USB と UART のポーリングも止まる。 */
    if (!(Xil_In32(0xFD4063E4U) & 0x10U)) {
        xil_printf("display: DP Lane1 PLL unlocked, skipping video\r\n");
        return XST_FAILURE;
    }

    XDpPsu_Config *dp_cfg;
    XDpDma_Config *dma_cfg;

#ifndef SDT
    dp_cfg = XDpPsu_LookupConfig(XPAR_PSU_DP_DEVICE_ID);
    dma_cfg = XDpDma_LookupConfig(XPAR_XDPDMA_0_DEVICE_ID);
#else
    dp_cfg = XDpPsu_LookupConfig(XPAR_XDPPSU_0_BASEADDR);
    dma_cfg = XDpDma_LookupConfig(XPAR_XDPDMA_0_BASEADDR);
#endif
    if (dp_cfg == NULL || dma_cfg == NULL) {
        xil_printf("display: DisplayPort is not enabled in the hardware design\r\n");
        return XST_FAILURE;
    }

    xil_printf("display: init (DP 0x%08lx, DPDMA 0x%08lx)\r\n",
               (unsigned long)dp_cfg->BaseAddr, (unsigned long)dma_cfg->BaseAddr);
    XDpPsu_CfgInitialize(&DpPsu, dp_cfg, dp_cfg->BaseAddr);
#ifndef SDT
    XAVBuf_CfgInitialize(&AVBuf, DpPsu.Config.BaseAddr, XPAR_PSU_DP_DEVICE_ID);
#else
    XAVBuf_CfgInitialize(&AVBuf, DpPsu.Config.BaseAddr);
#endif
    XDpDma_CfgInitialize(&DpDma, dma_cfg);

    xil_printf("display: initialize DP TX (PHY)\r\n");
    if (XDpPsu_InitializeTx(&DpPsu) != XST_SUCCESS) {
        xil_printf("display: XDpPsu_InitializeTx failed\r\n");
        return XST_FAILURE;
    }

    xil_printf("display: configure AV buffer / DPDMA\r\n");
    /* グラフィックス(非ライブ)チャネルだけを使い,RGB565をそのまま出す. */
    if (XDpDma_SetGraphicsFormat(&DpDma, RGB565) != XST_SUCCESS ||
        XAVBuf_SetInputNonLiveGraphicsFormat(&AVBuf, RGB565) != XST_SUCCESS) {
        xil_printf("display: RGB565 is not supported\r\n");
        return XST_FAILURE;
    }
    XDpDma_SetQOS(&DpDma, 11);
    XAVBuf_EnableGraphicsBuffers(&AVBuf, 1);
    XAVBuf_SetOutputVideoFormat(&AVBuf, RGB_8BPC);
    XAVBuf_InputVideoSelect(&AVBuf, XAVBUF_VIDSTREAM1_NONE, XAVBUF_VIDSTREAM2_NONLIVE_GFX);
    XAVBuf_ConfigureGraphicsPipeline(&AVBuf);
    XAVBuf_ConfigureOutputVideo(&AVBuf);
    /* RGB565には画素ごとのαが無いので,グローバルαで不透明にする. */
    XAVBuf_SetBlenderAlpha(&AVBuf, 0xFF, 1);
    XDpPsu_CfgMsaEnSynchClkMode(&DpPsu, 0);
    XAVBuf_SetAudioVideoClkSrc(&AVBuf, XAVBUF_PS_CLK, XAVBUF_PS_CLK);
    XAVBuf_SoftReset(&AVBuf);

    FrameBuffer.Address = (INTPTR)fb_addr;
    FrameBuffer.Stride = stride_bytes; /* 256Bの倍数であること */
    FrameBuffer.LineSize = width * 2U;
    FrameBuffer.Size = stride_bytes * height;

    /* DPDMAの開始(trigger)はVSYNCの割り込み処理の中で行われる. 割り込みはつながず,
     * display_poll() から XDpDma_InterruptHandler() を呼んでISRを見る. */
    XDpDma_InterruptEnable(&DpDma, XDPDMA_IEN_VSYNC_INT_MASK);

    initialized = 1;
    link_up = 0;
    XTime_GetTime(&next_poll);
    xil_printf("display: framebuffer 0x%08lx %lux%lu stride %lu, waiting for monitor (HPD)\r\n",
               (unsigned long)fb_addr, (unsigned long)width, (unsigned long)height,
               (unsigned long)stride_bytes);
    return XST_SUCCESS;
}

void display_poll(void)
{
    XTime now;

    if (!initialized)
        return;

    XDpDma_InterruptHandler(&DpDma);

    XTime_GetTime(&now);
    if (now < next_poll)
        return;
    next_poll = now + (XTime)COUNTS_PER_SECOND * HPD_POLL_MS / 1000U;

    u32 hpd = hpd_state();
    u32 intr = XDpPsu_ReadReg(DpPsu.Config.BaseAddr, XDPPSU_INTR_STATUS);
    XDpPsu_WriteReg(DpPsu.Config.BaseAddr, XDPPSU_INTR_STATUS, intr);

    if (!hpd) {
        /* モニタが見つからない間は5秒ごとに知らせる (最初の1分だけ). */
        static unsigned waits;
        waits++;
        if (!link_up && waits % 50 == 0 && waits <= 600)
            xil_printf("display: still waiting for monitor (HPD=0, intr=0x%08lx)\r\n", (unsigned long)intr);
        if (link_up) {
            XDpPsu_EnableMainLink(&DpPsu, 0);
            link_up = 0;
            xil_printf("display: disconnected\r\n");
        }
        return;
    }

    if (!link_up) {
        start_output();
    } else if ((intr & (XDPPSU_INTR_HPD_IRQ_MASK | XDPPSU_INTR_HPD_EVENT_MASK)) &&
               XDpPsu_CheckLinkStatus(&DpPsu, DpPsu.LinkConfig.LaneCount) != XST_SUCCESS) {
        /* モニタ側からリンクの張り直しを求められた. */
        xil_printf("display: link lost, retraining\r\n");
        link_up = 0;
        start_output();
    }
}
