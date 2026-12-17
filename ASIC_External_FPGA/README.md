# ASIC_External_FPGA

ASIC 版 Hibachi（`ASIC_COMPILE`）の外部メモリリンクの相手となる、FPGA 側の回路です。
ASIC から届くメモリ要求を AXI4 に変換して DRAM を読み書きし、結果をリンクで返します。

```
 ASIC (soc_top)               FPGA
┌──────────────────┐  link   ┌─────────────────────────────────────────┐
│ CPU + I$/D$      │────────→│ LinkTarget (BlockingL2) ──AXI4──→ DRAM        │
│ ExtLink          │←────────│   (MIG の AXI / PS の S_AXI_HP など)    │
│ UART (ext_*)     │←───────→│ 外部ホストのバイト転送ポート                  │
└──────────────────┘         └─────────────────────────────────────────┘
```

## ファイル

| ファイル | 内容 |
|---|---|
| `src/LinkTarget.sv` | 本体。リンクの送受信と AXI4 マスタ |
| [BlockingL2.sv](src/BlockingL2.sv) | LinkTarget 内の命令・データ共用 L2。FPGA 合成にも含める |
| [AsyncFifo.sv](../common_modules/AsyncFifo.sv) | ASIC と外部 FPGA で共有する非同期 FIFO。外部 FPGA のビルドにもこのファイルを含める |
| `src/VgaScanout.sv` | フレームバッファを DRAM から読んで VGA（640x480@60, RGB565）に出す |
| `src/AxiReadArbiter.sv` | LinkTarget と VgaScanout の AXI 読み出しを 1 つにまとめる |

パケット形式は [ASIC/src/ExtLink.sv](../ASIC/src/ExtLink.sv) の先頭のコメントを参照してください。

## パラメータ

| パラメータ | 既定値 | 内容 |
|---|---|---|
| `W` | 16 | リンクの幅。ASIC 側の `EXT_LINK_WIDTH`（COMMON_PARAMS.svh）と同じにする |
| `ASIC_DRAM_BASE` | `0x8000_0000` | ASIC から見た DRAM の先頭 |
| `AXI_DRAM_BASE` | `0x0000_0000` | それに対応する AXI のアドレス（MIG なら 0） |
| `L2_ENABLE` | 1 | `EXTERNAL_DELAY` 定義時に有効。0 で L2 を迂回 |
| `L2_LINES` | 8192 | 32 B ライン数。2 以上の 2 のべき乗 |
| `L2_LATENCY` | 30 | L2 ヒット時の先頭ビートまでの aclk 数。2 以上 |
| `FB_AXI_ADDR` | `AXI_DRAM_BASE + 0x03f00000` | ここから先はキャッシュしない。VgaScanout と同じ値を設定 |

## L2 とシミュレーションの遅延

既定では `EXTERNAL_DELAY` は未定義。LinkTarget は L2 を迂回し、DRAM モデルは AR 受理から先頭 R、最終 W 受理から B まで各 1 AXI サイクルで応答する。
混雑時や受け取り側の停止時には待ち時間が加わる。リンク、クロックドメイン間 FIFO、VGA との調停は維持する。
実機で L2 を合成する場合も外部 FPGA のビルドに `EXTERNAL_DELAY` を定義する。

以下は `EXTERNAL_DELAY` 定義時の設定。Makefile では `EXTERNAL_DELAY=1` を指定する。
マクロは定義の有無で判定するため、無効にするときは `-DEXTERNAL_DELAY=0` を渡さない。

L2 はダイレクトマップで、既定のデータ容量は 256 KiB。読み出しでラインを確保する。
要求を 1 件受けたら、最後の R または B の転送が完了するまで次の AR/AW を受け付けない。
同時に提示された場合は書き込み優先。ASIC からの後続要求は従来のリンク FIFO で待つ。

- 書き込みはバイトマスク付きで DRAM に転送し、応答時に一致するラインを無効化する。
- フレームバッファとラインをまたぐ読み出しは元のバーストのまま通す。
  VGA は L2 の外で AXI 読み出しを調停する。他のマスタがキャッシュ対象に書き込む場合の整合性制御は含まない。
- `sim/ext_system/AxiMemModel.sv` の `MEM_LATENCY` 相当の設定は固定遅延で、実機の DRAM には適用しない。
  バンク競合やリフレッシュはモデル化していない。

受理から先頭データ転送までの時間を AXI クロックで数える。以下は後段が常に ready で、
L2 と DRAM の間に調停待ちがない場合。シミュレータでは 1 aclk は CPU の 2.5 サイクルに相当する。

| 区間 | 既定の aclk 数 |
|---|---:|
| DRAM の AR 受理から最初の R、または最終 W 受理から B | 100 |
| L2 ヒット | 30 |
| L2 ミス | 134（検索 30 + DRAM 100 + 残り 3 ビート + 応答登録 1） |
| L2 を通るキャッシュ対象外の読み出し | 101 |

実際の CPU の待ち時間には AXI 調停、リンク転送、FIFO 待ちなども加わる。

## ボードに組み込むときの接続

| LinkTarget | 接続先 |
|---|---|
| `link_clk` | `data_clk_out`（クロック入力ピンから BUFG へ） |
| `link_req_data` / `link_req_valid` / `link_req_first` | `cpu_status_out[15:0]` / `obs_out` / `data_out_first` |
| `link_rsp_clk` | `data_clk_in` |
| `link_rsp_data` / `link_rsp_valid` / `link_rsp_first` | `data_in[15:0]` / `data_in_valid` / `data_in_first` |
| `rst` | ASIC と共通のリンクリセット `!rstn_in || (!ext_mem_mode_in && !cpu_rstn_in)` |
| `aclk` / `m_axi_*` | MIG の `ui_clk` と AXI スレーブ、または PS の S_AXI_HP |
| `axi_error` | LED など |

UART は [ホスト側 UART ポート](../Documents/MemoryMap.md#asic-のホスト側-uart-ポート) を使います。
`LinkTarget` は DRAM 用です。USB-UART などを使う場合には、外部ホスト側でシリアル変換が必要です。

### 転送とリセット

両方向とも 16 bit、下位から順に送り、先頭の有効ビートだけ first を立てます。
ASIC は要求をクロックの立ち下がりに合わせて更新します。FPGA は立ち上がりで要求を取り込み、
応答を更新します。反転したクロックを返し、ASIC はその立ち上がりで応答を取り込みます。
実装時は両方向のクロックとデータの遅延差を制約し、FPGA の転送クロックには専用出力回路を使用してください。

応答が無効のとき、`data_in[0]=1` は要求 FIFO の 1 枠の付与を表します。
FPGA は付与からパケット全体の格納までその枠を予約します。
ASIC は先頭で 1 枠を消費するため、途中で停止する必要はありません。
リセット時は両側の予約数を同時にクリアします。モードの変更は共通リセット中に行います。

テストモードでは CPU を停止します。`ext_rdata_out[0]` が 1 のとき、
`ext_mem_en_in && ext_we_in` で DRAM 先頭からのワード番号 `ext_addr_in` と
32 bit の `ext_wdata_in` を受け付けます。受理は DRAM への書き込み完了を保証しません。

### 注意

- MIG のメモリサイズは Linux のデバイスツリー（`test/linux/platform.dts` の memory、現在 64MB）以上にしてください。
- L2 無効時は AXI に複数要求を発行できます。同一ラインへの読み書きが競合した場合は先行要求の完了を待ちます。
- `m_axi_wstrb` を使います。フレームバッファへの書き込み（cmd 11）は 8B のうち一部の byte だけを書くためです。
- フレームバッファは ASIC から見て `0x83F0_0000`〜（1MB、`src/MemoryLayout.svh` の `FB_BASE`）です。
  CPU はこの範囲を D$ を通さずにリンクへ直接書くので、VgaScanout は DRAM を読むだけで最新の画面を出せます。
  Linux の memory はこの手前（`0x03F0_0000` バイト）までです。VgaScanout の `FB_AXI_ADDR` はこれに対応する AXI のアドレスにしてください。
- リンクの入出力にはタイミング制約が必要です。基準は ASIC の出力する `link_clk` です。
- ASIC が AXI トランザクションの途中でリセットされると、AXI の規約に違反する場合があります。リセットは CPU を止めてから行ってください。

## シミュレーション

ASIC 側の soc_top、LinkTarget、DRAM の代わりの AXI メモリモデルをつないだ全体シミュレーションです。

```
$ make -C sim/ext_system test-fast-dram test-l2  # 両モードを単体検証
$ make linux_hex           # sim/kernel.hex に Linux を置く
$ make -C sim/ext_system desktop-ipc  # Linux 起動、Notes、文字入力の VGA ハッシュを照合
$ make -C sim/ext_system desktop-ipc EXTERNAL_DELAY=1 OBJ=obj_delay RUN=run_delay
$ make desktop-rtl EXTERNAL_DELAY=1   # Tk で遅延モデルを対話操作
```

`EXTERNAL_DELAY=1` のときは `MEM_LATENCY=100 L2_LATENCY=30 L2_LINES=8192 L2_ENABLE=1` が既定値です。
`simulation.log` のヒット率は、キャッシュ対象の読み出し要求のみを分母にします。
コンソール出力は `sim/ext_system/run/console.log` に保存されます。
