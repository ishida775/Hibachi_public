# Hibachi 主要モジュールの内部構造

[現行 ASIC 版のパイプライン全体図と段間 FF（2026-12-22）](../パイプライン全体図.md)

Hibachiの命令フェッチからコミット、キャッシュ、仮想記憶、割込みまでを、RTLの保持状態と内部データ経路から読むための解説である。既存の[CPU解説](../CPU解説.md)を入口とし、この別冊では各モジュールを内部ブロックに分解する。

対象は2026年12月5日時点のリポジトリ内のRTL。図の箱は機能上のまとまりであり、独立したSystemVerilogモジュールや1サイクルの段を必ずしも表さない。図中のFF・RAMは保持状態、矢印はデータまたは制御の流れを表す。同期RAMの読出しと、その出力後の組合せ選択は区別する。Mermaid対応のMarkdownプレビューで図を表示できる。

## 詳細解説の構成

| 章 | 主な対象 | 読むと分かること |
| --- | --- | --- |
| [1 フロントエンド](01-フロントエンド.md) | pcgen、要求振分け、Predictor、BTB、PCBypass、IFQ、Decoder、RAS | PCと予測と命令データの合流、停止、予測先への移動 |
| [2 リネームとコミット](02-リネームとコミット.md) | Renamer、FreeList、Active List | 同時リネーム、命令順管理、完了とコミット、復元 |
| [3 発行と演算](03-発行と演算.md) | IntIssueQueue、INTPRF、ALU、Divider、RAM部品 | ready判定、バンク選択、多ポートPRF、演算結果の帰還 |
| [4 LSU](04-LSU.md) | LDQ、STQ、転送、AMO、MMIO、依存違反 | 登録と実行の分離、アドレス変換、投機ロード、ストア確定 |
| [5 キャッシュと外部メモリ](05-キャッシュと外部メモリ.md) | CacheSubsystem、Cache、CacheCB、AXI変換 | ヒット、変換待ち、MSHR、補充、追出し、無効化 |
| [6 MMU](06-MMU.md) | MMU、TLB、PageWalker | 変換階層、pending管理、Sv39ウォーク、SFENCE.VMA |
| [7 CSRと周辺回路](07-CSRと周辺回路.md) | CSRUnit、CSRRF、Priv、CLINT、PLIC、UART、起動 | 副作用の確定、トラップ、タイマ、入出力、実機起動 |
| [8 モジュール間の動作例](08-動作例と読み方.md) | Topと各章の横断 | 依存命令、キャッシュミス、予測失敗を接続して理解する |

## Topから見た全体ブロック図

```mermaid
flowchart TB
  PC["pcgen<br/>PCとfetch_id"] --> FE["要求振分け・方向予測・BTB・PC保持"]
  FE --> IFQ["IFQ<br/>PC・予測・命令応答の合流"]
  IC["ICache"] --> IFQ
  IFQ --> DEC["Decoder"] --> REN["Renamer<br/>RAT・RRAT・Active List"]
  FL["FreeList"] <--> REN
  REN --> IQ["IntIssueQueue<br/>命令待機・busy管理・候補選択"]
  IQ --> RF["INTPRF<br/>物理レジスタ読出し"]
  RF --> AU["ArithmeticUnit<br/>ALU 2基・Divider 1基"]
  RF --> LSU["LSU<br/>LDQ・STQ・メモリ順序"]
  RF --> CSRU["CSRUnit"]
  AU --> RES["実行結果"]
  LSU --> RES
  CSRU --> RES
  RES --> RR["result_op2 FF<br/>feedback生成"]
  RR --> RF
  RR --> IQ
  RR --> REN
  REN --> REC["コミット・flush・世代更新"]
  REC --> PC
  REC --> IQ
  REC --> LSU
  LSU <--> DC["DCache"]
  FE --> IC
  IC <--> MMU["MMU<br/>ITLB・DTLB・L2TLB・PageWalker"]
  LSU <--> MMU
  MMU <--> DC
  IC <--> MEM["命令側・データ側の外部メモリ経路"]
  DC <--> MEM
```

現行版では、PRFの書込みとRenamerの完了記録は`result_op2`を通り、IIQのbusy解除通知は登録前の`result_op`から生成される。接続の詳細は[Top.sv](../../src/Top.sv)の`result_op`、`result_op2`、`result_feedback_rd`を追う。

## 設定と識別子

設定の根拠は[COMMON_PARAMS.svh](../../src/COMMON_PARAMS.svh)。整数幅64bit、フェッチ幅4、ROB64、物理レジスタ96、IIQは4×16、LDQ/STQは各4×8、ALU2、除算1、ロード実行2、ストア実行1である。これらは容量または上限であり、毎サイクルの実効性能ではない。

| 名前 | 意味 | 混同しやすいもの |
| --- | --- | --- |
| 論理レジスタ番号 | x0〜x31というISA上の名前 | 値を実際に保持する物理番号 |
| 物理レジスタ番号 | p0〜p95のデータ格納先 | 命令の順序番号 |
| `al_idx` | Active List上の命令識別・順序管理 | LDQ/STQ内の位置 |
| `fetch_id` | 命令取得の束と応答の対応 | 個々の実行命令の番号 |
| `generation` | flushをまたぐ要求・応答の世代 | 全モジュール共通の無条件な取消信号 |
| `id_sub` | 共有経路における要求元の区別 | すべての場所で同一の意味を持つビット |

## 読む際の基本ルール

`*_next`は次のクロックで保存する候補を計算する組合せ信号である。`for`は通常、複数サイクル処理を意味せず、同一周期に展開される回路を記述する。多サイクル処理かどうかは、状態FFとその更新を確認する。

`stall`の意味はポートごとに読む。例えば外部AXIの`valid && ready`による当周期の受理と、内部の次周期の受入れ余裕を表す信号は一致しない。`flush`もフロントエンドの予測リダイレクト、バックエンドの投機破棄、TLBの無効化を区別する。

機能ブロック図から最大周波数や配置配線後のクリティカルパスは確定できない。タイミング・資源上の論点は[RTLレビュー](../../analysis/rtl-review-2026-12-05/README.md)を参照する。
