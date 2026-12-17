# LSUの内部構造とメモリ命令の進行

[目次](README.md)に戻る。対象は[LSU.sv](../../src/LSU.sv)と[Renamer_LSU_if.sv](../../src/Renamer_LSU_if.sv)。LSUは、命令を登録した順序と、アドレス・データが準備できた順序を別々に管理する。

## 1 全体ブロック図

```mermaid
flowchart TB
  NEW["Renamer new_instr<br/>命令の順序を先に通知"] --> ALLOC["LDQ/STQ/FENCEの枠を登録"]
  ALLOC --> MAP["al_idxとキュー位置の対応"]
  ALLOC --> LDQ["LDQ<br/>4bank × 8entry"]
  ALLOC --> STQ["STQ<br/>4bank × 8entry"]
  EX["INTPRFから実行入力<br/>rs値・即値"] --> ADD["有効アドレス計算"]
  MAP --> ADD
  ADD --> TRANS["特権・satpを使った変換要求"]
  TRANS <--> DT["DTLB"]
  TRANS --> CHECK["物理領域・保護・faultの判定"]
  CHECK --> LDQ
  CHECK --> STQ
  LDQ --> LSEL["ロード候補選択"]
  STQ --> FWD["先行ストア照合・バイト別転送元選択"]
  LSEL --> FWD
  FWD --> CACHE["DCache要求"]
  CACHE --> RESP["応答対応付け・転送値合成・拡張"]
  RESP --> RESULT["ロード結果・AMO結果"]
  RESP --> LDQ
  STQ --> SEXEC["ストア準備完了・条件付き実行"]
  SEXEC --> STQ
  COM["Renamerのコミット通知"] --> SCOM["ストアを外部へ確定"]
  STQ --> SCOM
  SCOM --> CACHE
  CHECK --> MMIO["MMIO要求経路"]
  MMIO --> RESP
  STQ --> ORDER["依存違反・先頭命令の進行可否"]
  LDQ --> ORDER
  ORDER --> REN["Renamerへ状態通知"]
```

図のCACHEはデータキャッシュとの論理的な要求・応答経路で、LSU内にキャッシュ本体がある意味ではない。

## 2 登録と実行入力を分ける理由

Renamerはリネーム時点で`new_instr`を送る。この段階ではrsの値は未到着でも、どのメモリ命令が先に存在するかは分かる。LSUは`al_idx`からLDQ/STQの位置へ対応を作り、到着待ち状態を確保する。

後にIIQが命令を発行し、INTPRFから値付き命令が来る。LSUは対応表で登録済みのエントリを探し、アドレスやストアデータを埋める。この分離があるため、まだアドレスの分からない先行ストアも順序管理上は存在できる。

発行された順にだけキューへ入れると、先行ストアがオペランド待ちの間に後続ロードが先に登録され、真のプログラム順を見失う。その問題を避ける構造である。

## 3 通常ロードの状態遷移

以下は通常ロードの代表経路で、AMO・MMIO・例外の専用状態は別に扱う。

```mermaid
stateDiagram-v2
  [*] --> LD_BEFORE_ARRIVE: リネーム時の登録
  LD_BEFORE_ARRIVE --> LD_BEFORE_TLB_REQUEST: 値付き実行入力
  LD_BEFORE_TLB_REQUEST --> LD_DURING_TLB_REQUEST: 変換要求
  LD_DURING_TLB_REQUEST --> LD_BEFORE_CACHE_REQUEST: 通常メモリの変換成功
  LD_DURING_TLB_REQUEST --> LD_PAGE_FAULT: 変換失敗
  LD_BEFORE_CACHE_REQUEST --> LD_DURING_CACHE_REQUEST: 順序条件と容量が成立
  LD_DURING_CACHE_REQUEST --> LD_DONE: 応答から結果を生成
  LD_DONE --> LD_NONE: コミットに伴う解放
  LD_PAGE_FAULT --> LD_NONE: 例外処理と回復
```

Mモードなど変換を介さない条件では、物理アドレスを直接判定する分岐がある。すべてのロードが必ずDTLB待ち状態を通るわけではない。

LDQはアドレスだけでなく、結果を返す宛先、opcode、al_idx、fault、転送元情報などを保持する。応答待ちの間も命令の身元を維持する。

## 4 通常ストアの状態遷移

```mermaid
stateDiagram-v2
  [*] --> ST_BEFORE_ARRIVE: リネーム時の登録
  ST_BEFORE_ARRIVE --> ST_BEFORE_TLB_REQUEST: アドレスとデータの到着
  ST_BEFORE_TLB_REQUEST --> ST_DURING_TLB_REQUEST: 変換要求
  ST_DURING_TLB_REQUEST --> ST_BEFORE_EXE: 変換成功
  ST_DURING_TLB_REQUEST --> ST_PAGE_FAULT: 変換失敗
  ST_BEFORE_EXE --> ST_DONE: ストアの準備完了
  ST_DONE --> ST_NONE: コミットとキャッシュ要求の処理
  ST_PAGE_FAULT --> ST_NONE: 例外処理と回復
```

`ST_DONE`は「キャッシュに書込み済み」ではなく、通常はコミット待ちである。アドレスとデータが揃っても、誤投機なら破棄しなければならない。コミット側の通知と受入れ条件を満たしてから、通常メモリへのストア要求を出す。

実際にはSC、MMIO、AMO、出力を伴わない状態などの分岐があり、上図は全状態の完全な一覧ではない。状態名は`ld_state_t`と`st_state_t`を参照する。

## 5 ストアからロードへの転送

```mermaid
flowchart TB
  LD["ロードの物理アドレス・al_idx"] --> CMP["STQ全32件と照合"]
  ST["ST_DONE・物理アドレス・al_idx"] --> CMP
  CMP --> MASK["ロードより古い・同じ8byte領域の候補"]
  MASK --> PACK["bypass_infoへ最大4件を圧縮"]
  PACK --> OVER["候補超過・同周期ストア等の競合確認"]
  PACK --> BYTE["8byteそれぞれで覆う最新ストアを選択"]
  BYTE --> ADDR["転送用データRAMの読出し位置"]
  ADDR --> DATA["ストアデータ"]
  DATA --> MERGE["キャッシュ応答とバイト単位で合成"]
  CACHE["キャッシュ由来データ"] --> MERGE
  MERGE --> EXT["LB/LH/LW等の抽出・符号拡張"]
  EXT --> OUT["ロード結果"]
  OVER --> HOLD["競合なら今回の実行を見合わせ"]
```

候補条件は、ストアが準備済み、ロードより古い、8byte整列アドレスが同じ、という組合せである。アドレスが同じでも、そのストアがロードより新しければ使わない。

部分ストアではバイトごとに最新の書込みが異なる。例えば古いSWと、その後のSBが同じ領域へ重なる場合、該当1byteはSB、その他はSWまたはキャッシュから取得する。単一の「最後のストア」だけ選ぶ方式ではない。

`BYPASS_MAX=4`は圧縮後の上限であり、最初の32件照合が4件になる意味ではない。同周期に準備完了するストアや、直前のキャッシュ送出との重なりも別途確認する。

## 6 未確定アドレスと依存違反

先行ストアのアドレスが未確定でも、ロードが投機的に進むことがある。その後ストアのアドレスが確定し、先に実行したロードと重なると、ロードは古い値を使った可能性がある。

LSUはこの種のメモリRAW依存違反をRenamer側の回復判断へ伝え、IIQにもロード投機抑制の学習情報を返す。ロードがPRFへ値を書いたことだけでは、命令列の正しさは確定しない。コミットまでの順序確認が必要である。

メモリ順序の比較はROBの周回も考慮する必要がある。単純に`al_idx`の大小だけで新旧を決めず、使用する年齢比較関数を確認する。

## 7 AMOとLR/SC

```mermaid
flowchart LR
  AMO["AMO入力"] --> L["ロード側で旧メモリ値を取得"]
  L --> CALC["amo_calc<br/>旧値とrs2から新値を計算"]
  CALC --> STQ["対応するSTQの書込みデータ更新"]
  L --> RD["旧値をrdの結果として返す"]
  STQ --> WAIT["順序・コミット条件を確認"]
  WAIT --> STORE["新値のストア処理"]
```

AMOはロード結果と書込みデータを結び付ける対応情報を持つ。STQには`ST_AMO_WAITING_RS2`があり、旧メモリ値から新しい書込み値が作られるのを待つ。

LR/SCでは予約状態とSCの実行可否が関係する。Renamerは予約情報を管理し、LSUへ条件付き実行に必要な情報を渡す。SCの成功・失敗によって、メモリへ出すかと返す結果が変わる。

この図は本RTLの処理の分担を示す。外部の別マスタまで含めた原子性や、すべての予約無効化条件が成立することを示す規格適合証明ではない。

## 8 MMIOとFENCE

MMIOはデバイス名で振り分け、PLIC/UARTなどへ要求する。読出しにもFIFO消費やclaimなどの副作用があるため、通常ロードと同じ自由度で投機実行しない。先頭条件や専用許可と組み合わせる。

FENCEは先行・後続のメモリ順序を管理する。現在のRenamerはFENCE登録時にsi/so/sr/swをすべて有効にしており、即値の細かい指定をそのまま使う実装ではない。FENCE.Iによるキャッシュ無効化はRenamerとCache側の専用経路で扱う。

## 9 flushと観測点

flushでは投機中のキュー状態を取り消す。ただし外部要求と応答の取消しは同義ではない。キュー位置の再利用と、遅れて戻る応答の世代・IDを対応させる部分が重要になる。

ロード停止を調べる際は、登録済みか、実行入力待ちか、DTLB待ちか、キャッシュ要求前か、応答待ちかを状態で切り分ける。ストア停止では`ST_DONE`とコミット通知、キャッシュ空き、MMIO側FIFOの容量を確認する。LSUとRenamerの状態通知には組合せループを切るFFがあるため、通知と内部状態が同じ周期に変化するとは限らない。
