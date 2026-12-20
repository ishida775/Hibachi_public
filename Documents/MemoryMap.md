# メモリマップ

Hibachi の物理アドレス空間の割り当て。xv6 (qemu virt) のレイアウトをベースにしている。

- 定義の本体: [src/MemoryLayout.svh](../src/MemoryLayout.svh) (`pma[]` と `get_device_name()`)
- DRAM の位置とサイズ: [src/COMMON_PARAMS.svh](../src/COMMON_PARAMS.svh) (`DRAM_BASE`, `DRAM_SIZE`)
- Linux 用デバイスツリー: [test/linux/platform.dts](../test/linux/platform.dts)

## 全体

| 開始 | 終了 (含まない) | サイズ | デバイス | 属性 | 実装 |
|---|---|---|---|---|---|
| `0x0000_1000` | `0x0100_1000` | 16 MiB | ブートローダ (Boot ROM) | MMIO | [BootLoader.sv](../src/BootLoader.sv) |
| `0x0200_0000` | `0x0201_0000` | 64 KiB | CLINT | MMIO | [CLINT.sv](../src/CLINT.sv) |
| `0x0C00_0000` | `0x1000_0000` | 64 MiB | PLIC | MMIO | [PLIC.sv](../src/PLIC.sv) |
| `0x1000_0000` | `0x1000_0100` | 256 B | UART0 (ns16550a 互換) | MMIO | [uart_device.sv](../src/uart_device.sv) |
| `0x1000_2000` | `0x1000_3000` | 4 KiB | ECDSA アクセラレータ (独自) | MMIO | [EcdsaAccelDevice.sv](../src/EcdsaAccelDevice.sv), [ecdsa_accel.v](../src/ecdsa_accel.v) |
| `0x8000_0000` | `0xC000_0000` | 1 GiB | DRAM | メモリ (キャッシュ可) | D$ / I$ 経由 |
| `0x83F0_0000` | `0x8400_0000` | 1 MiB | フレームバッファ (`ASIC_COMPILE` 時のみ) | MMIO | LSU → [ExtLink.sv](../ASIC/src/ExtLink.sv) |

上記以外の領域は `PMA_NONE` / `DN_NONE` となり、アクセスするとアクセスフォルトになる。

### 補足

- **物理アドレス幅**: `PADDR_WIDTH = $clog2(DRAM_BASE + DRAM_SIZE)`。現在の設定 (1 GiB) では `PADDR_TOP = 0xC000_0000` で 32bit。
  `DRAM_SIZE` を変えれば `PADDR_WIDTH` と PMA が追従する。
  `PADDR_WIDTH` を超える上位 bit が立ったアドレスは `to_paddr()` でアドレス 0 に置き換えられ、アクセスフォルトになる。
- **リセット後の PC**: `0x8000_0000` ([pcgen.sv](../src/pcgen.sv))。ブートローダは現状中身が無く (`TODO`)、DRAM 先頭から直接実行を始める。
- **フレームバッファ**: DRAM の内側にあるため、PMA 表では DRAM より前に置いている (`get_pma_idx()` は最初に一致したものを返す)。
  D$ を通さず外部リンクへ直接出す。DTS 上は 640x480 RGB565 (`0x96000` byte) で、`0x83F0_0000` から。
- **未使用の予約領域**: xv6 の virtio disk (`0x1000_1000`) は実装していない。

## 実機・シミュレーションでの DRAM

| 環境 | 実際の DRAM 容量 | 備考 |
|---|---|---|
| RTL シミュレーション | 64 MiB | [sim/MainMemory.sv](../sim/MainMemory.sv) の `MEM_SIZE` (64bit × 8M エントリ) |
| Linux (DTS) | `0x8000_0000` – `0x83F0_0000` (63 MiB) | 末尾 1 MiB はフレームバッファ |
| FPGA (KV260) | PS の DDR | [AXI_memory_arbiter_buf.sv](../FPGA_EMU/src/AXI_memory_arbiter_buf.sv) が `0x8000_0000` を PS 側の `AXI_BASE_ADDR` (既定 `0x1000_0000`) へずらす |

## デバイス別レジスタ

### CLINT (`0x0200_0000`)

OpenSBI の aclint-mswi / aclint-mtimer ドライバ向け。

| アドレス | 名前 | 幅 | 説明 |
|---|---|---|---|
| `0x0200_0000` | `msip` | 32 | bit0 のみ。`mip.MSIP` になる |
| `0x0200_4000` | `mtimecmp` | 64 | `mtime >= mtimecmp` で `mip.MTIP`。リセット値は全 1 |
| `0x0200_BFF8` | `mtime` | 64 | CSR `time` そのもの。書き込み可 |

- アクセス幅の情報が無いため、アドレス bit2 = 1 なら上位 32bit、0 なら 64bit 全体へのアクセスとみなす。
- S モードのタイマ割り込み (`mip.STIP`) は Sstc 拡張 (`stimecmp` CSR) で生成する。

### PLIC (`0x0C00_0000`)

xv6 と同じ配置。割り込み ID は 0–15 のみ保持 (UART = 10)。アクセスは 32bit 単位が前提。

| オフセット | 名前 | 説明 |
|---|---|---|
| `0x00_0000` – `0x00_0FFF` | priority | ID ごとの優先度 (`paddr[5:2]` で選択) |
| `0x00_1000` – `0x00_107F` | pending | 保留中の割り込み (読み出しのみ。書き込みは無視) |
| `0x00_2080` – `0x00_20FF` | senable | S モードの割り込み許可 (hart0 S コンテキスト) |
| `0x20_1000` | spriority | S モードのしきい値 |
| `0x20_1004` | sclaim | 読み: claim (最高優先度の ID。無ければ 0) / 書き: complete |

### UART0 (`0x1000_0000`)

ns16550a のサブセット。DLAB は持たず、`+0` への書き込みは常に送信になる。

| オフセット | 読み | 書き |
|---|---|---|
| `+0` | RHR (受信) | THR (送信) |
| `+1` | IER | IER |
| `+2` | ISR | FCR |
| `+3` | LCR | LCR |
| `+4` | — | MCR (無視) |
| `+5` | LSR | — |
| `+7` | — | SCR (無視) |

送受信とも 16 段の FIFO を持つ。割り込みは PLIC の ID 10。

### ECDSA アクセラレータ (`0x1000_2000`)

モジュラ乗算 `R = A * B mod MOD` を行う独自デバイス。定義は [src/accel_defs.vh](../src/accel_defs.vh)。
MOD / A / B / R は 112bit で、32bit × 4 ワード (`+0` が最下位、`+0xC` は下位 16bit のみ使用)。

| オフセット | 名前 | R/W | 説明 |
|---|---|---|---|
| `0x00` | CTRL | W | bit0 START (演算開始), bit1 SQR (B の代わりに A を使う) |
| `0x04` | STATUS | R | bit0 DONE (START で 0 に戻る) |
| `0x10` – `0x1C` | MOD | RW | 法 m |
| `0x20` – `0x2C` | A | RW | オペランド a |
| `0x30` – `0x3C` | B | RW | オペランド b |
| `0x40` – `0x4C` | R | R | 結果 |

## アクセス経路

- **DRAM (`DN_DRAM`)**: LSU → D$ / I$ → AXI (FPGA) または ExtLink (ASIC)。
- **CLINT (`DN_CLINT`)**: LSU から CLINT へ直接。
- **PLIC (`DN_PLIC`)** は [Top](../src/Top.sv) 内で LSU から直接アクセスする。
- **UART / アクセラレータ (`DN_UART`, `DN_ACCEL`)** は `Top.mmio_req_out` から [CoreSystem](../src/CoreSystem.sv) へ渡す。CoreSystem がレジスタアドレスで振り分け、読み出し結果を ID 付きで返す。どちらも ASIC ではチップ内にある。UART の IRQ は `external_irq_in[10]` に接続する。
- **フレームバッファ (`DN_FB`)**: LSU → ExtLink (キャッシュを通さない)。
- **ブートローダ (`DN_BOOTLOADER`)**: M モードの命令フェッチのみ ([Icache_req_arbiter.sv](../src/Icache_req_arbiter.sv))。LSU からの書き込みは無視される。


## ASIC のホスト側 UART ポート

以下は [soc_top](../ASIC/src/soc_top.sv) の外部端子の仕様。CPU から見える UART0 のアドレスは変わらない。
通常モードで `clk_in` の立ち上がりに転送し、外部側も同じクロックに同期させる。
別クロックから接続するときは外部側でクロックドメインを変換する。

| 信号 | 意味 |
|---|---|
| `ext_rdata_out[9]` | CPU の受信 FIFO に空きがある |
| `ext_rdata_out[8]` | CPU の送信 FIFO に文字がある |
| `ext_rdata_out[7:0]` | 送信 FIFO 先頭の文字。有効な文字がなければ 0 |

`ext_addr_in=0` かつ `ext_mem_en_in=1` で 1 バイトを転送する。
`ext_we_in=1` では bit 9 が 1 のときだけ `ext_wdata_in[7:0]` を受信する。
`ext_we_in=0` では bit 8 が 1 のときだけ先頭の文字を取り出す。
状態だけを確認するときは `ext_mem_en_in=0` にする。イネーブルを維持すると毎サイクル転送する。
`ext_mem_mode_in=1` のテストモードでは従来の DRAM 書き込みポートとして動作する。
