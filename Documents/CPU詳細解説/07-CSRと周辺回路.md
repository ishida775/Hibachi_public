# CSRと割込みと周辺回路の内部構造

[目次](README.md)に戻る。対象は[CSRUnit](../../src/CSRUnit.sv)、[CSRRF](../../src/CSRRF.sv)、[CSRInit](../../src/CSRInit.sv)、[Priv](../../src/Priv.sv)、[CLINT](../../src/CLINT.sv)、[PLIC](../../src/PLIC.sv)、[uart_device](../../src/uart_device.sv)、[uart_debug](../../FPGA_EMU/src/uart_debug.sv)、[BootLoader](../../src/BootLoader.sv)。

## 1 CSR操作の仮実行と確定

CSRには通常の整数レジスタと異なる副作用がある。CSRUnitは旧値をrdへ返す段階と、CSRへ新値を書き込む段階を分ける。

```mermaid
flowchart TB
  IN["INTPRFからCSR命令"] --> Q["CSRQ 8entry<br/>opcode・rs値・al_idx・状態"]
  Q --> READ["先頭命令のCSRアドレスで読出し"]
  RF["CSRRF"] --> OLD["old_csr_val"]
  READ --> RF
  EXEC["Renamer executable_csr<br/>対象al_idx一致"] --> TEMP["BEFORE_DONEからDONEへ"]
  OLD --> TEMP
  Q --> TEMP
  TEMP --> OUT["旧CSR値をrdの結果として返す"]
  COM["Renamer committed_instr"] --> CALC["write/set/clearと即値版の演算"]
  Q --> CALC
  OLD --> CALC
  CALC --> WRITE["CSR write_req・CSRQ解放"]
  WRITE --> RF
```

CSRQには`BEFORE_DONE`と`DONE`があり、DONEはコミット済みの意味ではない。旧値を返す仮実行を済ませた後、コミット通知で新しいCSR値を反映する。

CSRRWは置換、CSRRSはOR、CSRRCはANDと反転maskによるクリアを行う。即値版ではuimmを使う。規格上の書込み抑止条件や権限条件を評価するときは、命令のデコード・コミット判定・CSRマスクも合わせて確認する。

CSRQが埋まりそうならIIQへstallを返す。flushでは投機中のCSR命令を破棄する。キューの存在と、複数のCSR副作用を自由に並列確定できることは別である。

## 2 CSRRFの複数更新元

```mermaid
flowchart TB
  INIT["CSRInit<br/>リセット値"] --> RF["csr_regs FF配列"]
  REN["Renamer<br/>トラップ・復帰・retired数"] --> RF
  CL["CLINT<br/>time・タイマpending"] --> RF
  PL["PLIC<br/>外部割込みpending"] --> RF
  CSRU["CSRUnit<br/>コミット済みCSR書込み"] --> MASK["書込みmask・別名の扱い"]
  MASK --> RF
  CYC["cycleカウンタ更新"] --> RF
  RF --> READ["読出しmask・専用インターフェース"]
  READ --> REN
  READ --> CL
  READ --> CSRU
```

CSR番号を内部配列indexへ変換して保持し、読出し・書込みmaskを適用する。Renamer用にはmstatus、例外委譲、トラップ先、PMP、satpなどを個別の信号として配る。

同じCSRやフィールドに複数の更新元があるため、`always_ff`内の代入順序と、フィールド代入・全体代入の重なりが意味を持つ。図は独立portを持つ理想RAMを意味しない。CSRへの書込みを増やす改造では、同周期のタイマ・割込み・カウンタ更新との整合も見る。

## 3 トラップと特権状態

```mermaid
flowchart LR
  IRQ["pending・enable・委譲設定"] --> REN["Renamerの先頭側判定"]
  EX["命令取得/実行fault・ECALL等"] --> REN
  REN --> CAUSE["epc・cause・tval・statusを更新"]
  REN --> PRIV["Priv FF<br/>M/S/Uの現在状態"]
  REN --> TARGET["トラップ先またはxRET復帰先"]
  TARGET --> FLUSH["投機状態をflushしPC再開"]
```

Privは現在の特権レベルを保持する小さなモジュールで、リセット時はMモード。トラップの優先順位や委譲をPriv自身が判定するわけではなく、Renamerが`priv_w`で更新を指示する。

MRET/SRETでは保存された復帰先とstatusを使って再開する。例外を検出した命令以降の投機結果を、先行する確定状態と混ぜないようにすることが重要である。

## 4 CLINTの実際のタイマ経路

```mermaid
flowchart LR
  TIME["CSR TIME"] --> INC["TMが抑止しなければ毎周期+1"]
  INC --> TIME
  TIME --> MCMP["mtimecmpとの比較"]
  MCMP --> MTIP["MIP.MTIP"]
  TIME --> SCMP["STIMECMPとの比較"]
  STCE["MENVCFG.STCE"] --> SCMP
  SCMP --> STIP["MIP.STIP"]
```

このCLINTにはMMIO要求portがない。一般的なCLINTのmtime/mtimecmp/MSIP一式をそのまま実装している図ではない。`mtime`はCSRのTIMEの別名で、`mtimecmp`はリセット時に全bit1となり、その後の書換え処理はない。

Sモード向けタイマは`menvcfg.STCE`が有効で、TIMEがSTIMECMP以上ならSTIPを立てる。TIMEは本RTLではCPUクロックごとに増えるので、CPU周波数を変えるとソフトウェアから見た時間の進み方にも影響する。

## 5 PLICとUARTの接続

```mermaid
flowchart TB
  LSU["LSU MMIO要求"] --> DECODE["Top内のデバイスアドレス判定"]
  DECODE --> REG["priority・pending・enable・threshold"]
  DECODE --> MMIO["CoreSystem"]
  MMIO --> UART["uart_device<br/>UARTレジスタ・送受信FIFO"]
  UART --> IRQ["UART irq"]
  IRQ --> PEND["pending・in_service管理"]
  REG --> SELECT["有効な割込みの優先順位選択"]
  PEND --> SELECT
  SELECT --> SEIP["CSR MIP.SEIP"]
  DECODE --> CLAIM["claim読出し・complete書込み"]
  CLAIM --> PEND
  REG --> RES["MMIO応答"]
  UART --> RES
  CLAIM --> RES
  RES --> LSU
```

CoreSystemがUARTとECDSAを接続し、UART割込みをTopの外部割込み入力のビット10に渡す。割込み管理では16bitのpending/enable等を使い、claim対象は1〜15のIDから選ぶ。標準的な多数コンテキストのPLIC全体が存在すると読み替えない。

claim読出しでは有効な最大優先順位の割込みIDを返し、pendingを落としてin_serviceを立てる。complete書込みでは対象のin_serviceを落とす。対象がなければclaimは0を返す。これは読出しにも副作用があるMMIOの具体例である。

現在のPLICはMモード向け外部割込み`mip_meip`を0にしている。Sモード向け通知と同じように両方が実装されているとは考えない。

## 6 uart_deviceと物理UARTの分担

```mermaid
flowchart LR
  STORE["MMIO送信レジスタ書込み"] --> TXQ["THR FIFO<br/>16要素の配列"]
  TXQ --> TX["FPGAのuart_debug / ASICのホストポート"]
  RX["実機の受信文字"] --> RXQ["RHR FIFO<br/>16要素の配列"]
  RXQ --> LOAD["MMIO受信レジスタ読出し"]
  TXQ --> STAT["LSR・ISR・IERに応じた状態とirq"]
  RXQ --> STAT
  TXQ --> FULL["tx_fifo_full<br/>コミット抑制に使用"]
```

uart_deviceはソフトウェアに見せるレジスタと文字FIFOを担当する。送受信FIFOは16要素の配列だが、ポインタの次位置で満杯を判定する方式なので、16文字をすべて格納できると容量を解釈しない。

FPGAではfpga_topのuart_debug、ASICではsoc_topの外部ホストポートを使う。VerilatorではDPI-Cの`print_char_verilator`と`scan_char_verilator`を使う経路がある。ソフトウェアに見えるMMIO部分と、実際にビット列へ変換する通信部分を分けて読む。

UARTはCPUより遅く、送信FIFOが満杯になり得る。ストアのコミットを抑える信号が上流へ返り、外部出力を失わないようにする。出力命令が進まないときは、LSUだけでなくUARTの満杯状態と送出側stallも確認する。

## 7 起動経路と未実装ブロック

```mermaid
flowchart LR
  PS["PS側ソフトウェア<br/>DRAM初期化・カーネル配置"] --> RAM["CPUから見えるRAM"]
  RESET["CPUのreset解除"] --> PC["pcgen<br/>0x80000000から開始"]
  PC --> FETCH["ICache経由で命令取得"]
  RAM --> FETCH
```

BootLoader.svは現在応答をゼロにする雛形で、カーネルのロードを実行しない。実機起動はREADMEのPS側ソフトウェアとDRAM初期化手順に依存する。Topの`cpu_clock`と`cpu_reset`はそれぞれ外部の`clock_in`、`reset_in`へ接続される。

RASとBootLoaderはファイルが存在していても、完成した実行経路として説明できる状態ではない。機能を追加する場合は、データ構造だけでなくTopの接続、reset/flush、ソフトウェアからの利用方法まで揃える必要がある。
