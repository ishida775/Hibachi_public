# MMUとページウォーカーの内部構造

[目次](README.md)に戻る。対象は[MMU](../../src/MMU.sv)、[TLB](../../src/TLB.sv)、[PageWalker](../../src/PageWalker.sv)。本章は現RTLの構造を説明し、Sv39の全権限・例外条件を実装済みと保証するものではない。

## 1 MMUの階層と要求元の区別

```mermaid
flowchart TB
  I["ICacheの変換要求"] --> IT["L1 ITLB<br/>2way × 256set"]
  D["LSUの変換要求"] --> DT["L1 DTLB<br/>2way × 512set"]
  IT --> IM["命令側ミス要求<br/>id_sub 0"]
  DT --> DM["データ側ミス要求<br/>id_sub 1"]
  IM --> L2["共有L2TLB<br/>4way × 512set"]
  DM --> L2
  L2 --> PW["PageWalker 1基"]
  PW --> DC["DCacheへPTE読出し<br/>物理アドレス指定"]
  DC --> PW
  PW --> L2
  L2 --> IT
  L2 --> DT
  IT --> IR["命令側へ物理アドレス・fault"]
  DT --> DR["LSUへ物理アドレス・fault"]
```

同じTLBモジュールをパラメータで変えて3階層に使う。L1で変換が得られれば後段へ進まない。L2でもミスすると1基のPageWalkerへ送る。

MMUは要求元を`id_sub`で区別し、共有L2の応答を戻す。DCache側でPageWalkerとLSUを区別する`id_sub`の用途とは、接続区間が異なる。ビット名が同じでも、途中で設定し直す箇所を確認する。

## 2 TLB内の高速参照経路

```mermaid
flowchart LR
  REQ["vaddr・satp・id・generation"] --> IDX["VPNをsetとtagに分解"]
  IDX --> INFO["way別tlb_info RAM"]
  IDX --> DATA["way別tlb_data RAM<br/>物理ページ番号"]
  IDX --> V["tlb_valid FF"]
  REQ --> PREV["req_prev FF"]
  INFO --> CMP["タグ・変換コンテキストの照合"]
  V --> CMP
  PREV --> CMP
  CMP --> HIT["ヒットway選択"]
  DATA --> HIT
  HIT --> PA["物理ページ番号とoffsetを結合"]
  PA --> ORDER["応答順序とportの確認"]
  ORDER --> OUT["res_out"]
  CMP --> MISS["ミスまたは即応答不可ならpendingへ"]
```

仮想アドレスのページ内offsetは12bit。残りのVPNをsetとtagに分ける。同期RAMのメタ情報・物理ページ番号を、遅延させた要求と対応付ける。

変換情報には`vaddr`だけでなく`satp`というコンテキストも関係する。異なるページテーブルの同じ仮想アドレスを無条件に同一変換として扱えない。

置換にはPLRU管理があり、ヒットや補充に伴って更新する。TLBのL2はページ変換のキャッシュで、命令・データを保存するL2キャッシュではない。

## 3 pending bufferの分割と下位要求

```mermaid
flowchart TB
  MISS["ミス要求・順序待ちのヒット"] --> FREE["PBの空き位置を割当て"]
  FREE --> ORIG["元のid・id_sub・世代・satp・vaddr"]
  FREE --> WAIT["下位要求待ちリスト"]
  WAIT --> SEND["下位stallを確認しreq_out"]
  SEND --> LOWER["L2TLBまたはPageWalker"]
  LOWER --> RETURN["res_inのIDからPB位置を特定"]
  RETURN --> FILL["TLB補充・返却値保存"]
  FILL --> READY["paddr有効リスト"]
  ORIG --> OUT["元のIDへ戻してres_out"]
  READY --> ARB["vaddr_arbiterと出力portの調停"]
  ARB --> OUT
  OUT --> RELEASE["PB位置を空きへ返却"]
```

pending bufferは入力要求の情報、下位要求に必要な情報、下位応答の情報に分けたRAM・管理配列を持つ。この分割は、多ポートRAMを一枚で作る負担を避ける意図と結び付く。

下位へ出すIDはPB内の位置を識別する。下位応答が戻ったときに、元の上位IDを復元する。各階層でIDを付け替えるため、PageWalkerまで常にCPUの元IDがそのまま通るわけではない。

ヒットして物理アドレスが分かっても、順序条件により即座に返せない場合はPBに保持する。PBはミス専用とは限らない。

## 4 vaddr_arbiterによる順序管理

TLBの応答順が変わると、CacheのTMBで待つ先行要求より後続要求が先に処理される可能性がある。RTLは`vaddr_arbiter`のグループごとに待機順を管理し、先頭条件を満たすものを返す。

`paddr_valid`の先頭に候補があっても、arbiterの先頭でなければ出力せず、候補リストを回す処理がある。したがって、物理アドレスが分かった時刻だけでは応答時刻は決まらない。

これは同一ページのミスをすべて一つの要求へ統合するMSHR方式とは異なる。PB容量やグループ内の順序制約によって、多数の要求が集中すると待ちが増える。

## 5 PageWalkerのSv39探索

```mermaid
flowchart TD
  REQ["要求を保存<br/>VPN2・VPN1・VPN0・offset・satp"] --> ROOT["satp.PPNからrootを得る"]
  ROOT --> P2["PTE2アドレス = root + VPN2×8"]
  P2 --> R2["DCacheで64bit PTEを読む"]
  R2 --> C2["無効 / leaf / non-leafを判定"]
  C2 --> BAD["page fault応答"]
  C2 --> GIGA["leafなら1GiBページのアドレス合成"]
  C2 --> P1["non-leafならPTE.PPN + VPN1×8"]
  P1 --> R1["DCacheでPTE1を読む"]
  R1 --> C1["無効 / leaf / non-leafを判定"]
  C1 --> BAD
  C1 --> MEGA["leafなら2MiBページのアドレス合成"]
  C1 --> P0["non-leafならPTE.PPN + VPN0×8"]
  P0 --> R0["DCacheでPTE0を読む"]
  R0 --> C0["leafなら4KiBページのアドレス合成"]
  R0 --> BAD
  GIGA --> OUT["元の変換要求へ応答"]
  MEGA --> OUT
  C0 --> OUT
```

PTEは8byteなので、各階層のindexを3bit左へずらしてPTEの物理アドレスを作る。non-leafのPPNを次階層のテーブルベースにする。leafが上位階層で見つかれば、下位VPNをページ内アドレスの一部へ組み込む。

PTE読出し要求はすでに物理アドレスを持つため、この要求自身を再びDTLBで変換して無限に再帰する構成ではない。ただしDCacheのミス処理と外部メモリ待ちは発生する。

## 6 PageWalkerの状態と制約

| 状態群 | 役割 |
| --- | --- |
| `IDLE` | 新しい変換要求を受け、要求情報を保存 |
| `BEFORE_REQEST_LEVEL2` | 最上位PTEの要求前。RTLではREQESTという綴り |
| `WAITING_RESPONSE_LEVEL2` | PTE2の応答待ちと解析 |
| `BEFORE_REQUEST_LEVEL1` / `WAITING_RESPONSE_LEVEL1` | 第2階層の要求と待機 |
| `BEFORE_REQUEST_LEVEL0` / `WAITING_RESPONSE_LEVEL0` | 最下位階層の要求と待機 |

要求前はDCacheの空き条件を待ち、応答待ちでは対応するPTEが来るまで状態を保持する。1基で一つの探索を進める構造なので、ウォークの並列性には限りがある。

現在のPTE判定には`V`、`R/W`の不正組合せ、`R || X`によるleaf判定などがある。一方、有効なleafの返却ではPTEの実際のA/Dを渡さず`pte_a=1`、`pte_d=1`とする箇所がある。A/Dの更新や全アクセス権限確認を完備した一般的なSv39ウォーカーとして読み替えない。大ページ境界や予約bitなども個別の検証が必要な項目である。

## 7 SFENCE.VMAの無効化

```mermaid
stateDiagram-v2
  [*] --> TLB_IDLE
  TLB_IDLE --> TLB_WAITING_FLUSH: flush_tlb
  TLB_WAITING_FLUSH --> TLB_WAITING_FLUSH: pending bufferに残りあり
  TLB_WAITING_FLUSH --> TLB_IDLE: PBが空になりflush_exe
```

無効化要求で新規受入れを抑え、PBの処理が空になるのを待つ。その後`flush_exe`でvalidを無効化する。通常の分岐回復とは独立した経路である。

内部の`tlb_generation`とCPU命令列の`generation`も区別する。前者はTLB内の更新・無効化管理、後者は上位要求の世代識別に関係する。両方を単一のグローバル取消番号として解釈しない。

## 8 変換が詰まる場合の見方

ITLB/DTLBのヒット率だけでなく、PBの空き、下位要求待ち、paddr有効リスト、arbiter先頭、PageWalker状態、DCacheの空きを見る。命令フェッチ停止でも、実際にはページテーブル読出し用DCacheが詰まっている場合がある。
