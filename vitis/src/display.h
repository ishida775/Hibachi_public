#ifndef HIBACHI_DISPLAY_H
#define HIBACHI_DISPLAY_H

#include "xil_types.h"

/*
 * [2026-12-19] PSのDisplayPort(DPDMA)で,PS DDR上のフレームバッファを表示する.
 * KV260では,DisplayPort(J6)とHDMI(J5)はどちらもPSのDisplayPortから
 * キャリアカード上のSTDP4320を通して出力される.
 *
 * - フレームバッファの形式は RGB565 (Linuxのsimple-framebuffer r5g6b5 と同じ).
 * - DPDMAのディスクリプタはドライバがキャッシュを考えずに書くので,
 *   display_init() を呼ぶ前に D-cache を無効にしておくこと.
 * - display_poll() をメインループから繰り返し呼ぶ.
 *   ケーブルの抜き差し(HPD)を見て,つながったらリンクを張り直す.
 */
int display_init(UINTPTR fb_addr, u32 width, u32 height, u32 stride_bytes);
void display_poll(void);

#endif
