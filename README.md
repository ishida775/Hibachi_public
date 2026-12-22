# Hibachi

## 目次

- [概要](#概要)
- [環境](#環境)
- [ディレクトリ構造](#ディレクトリ構造)
- [xv6のコンパイル及び実行形式の変換方法](#xv6のコンパイル及び実行形式の変換方法)
- [verilator上での実行方法](#verilator上での実行方法)
- [yosysでの論理合成・面積・クリティカルパスの測定方法](#yosysでの論理合成面積クリティカルパスの測定方法)
- [kv260上での実行方法](#kv260上での実行方法)
  - [最短手順](#最短手順)
  - [FPGAの面積とクリティカルパスの確認](#fpgaの面積とクリティカルパスの確認)
- [kv260でのqspiへの書き込み](#kv260でのqspiへの書き込み)
- [ディレクトリ構造](#ディレクトリ構造)


## 概要
 以下のような特徴を持つSystemVerilogで書かれたプロセッサです。<br>
 - RV64IMAに対応
 - xv6の動作可能
 - OoOな命令実行
 - 4命令同時フェッチ
 - Sv39によるアドレス変換
 - ノンブロッキングキャッシュ
 - ノンブロッキングTLB
 - 1ld+1stのlsu

 HibachiはエミュレーションをVerilatorで,実機動作をKV260上で行います。
 実機での動作においては,KV260のpmod端子をuart接続として使用することで,外部とxv6間の文字の入出力を可能にしています。
 そのため,Basys3を用いた,ps/2及びvgaとuart入出力の変換用モジュールHibachiIO()を用いることで,画面への出力やキーボードからの入力が可能になります。また,usbとuartの変換モジュール(https://akizukidenshi.com/catalog/g/g111007/ など)を使用することで,VGAによる画面への出力やps/2接続のキーボードを用いる代わりにPC上のターミナルから入出力を行うこともできます。


 Kazan2(https://github.com/ishida775/Kazan2 )をベースに,ASIC用に改造したプロセッサです。


## 環境
```
$ cat /etc/os-release 
PRETTY_NAME="Ubuntu 24.04.4 LTS"
NAME="Ubuntu"
VERSION_ID="24.04"
VERSION="24.04.4 LTS (Noble Numbat)"
VERSION_CODENAME=noble
ID=ubuntu
ID_LIKE=debian
HOME_URL="https://www.ubuntu.com/"
SUPPORT_URL="https://help.ubuntu.com/"
BUG_REPORT_URL="https://bugs.launchpad.net/ubuntu/"
PRIVACY_POLICY_URL="https://www.ubuntu.com/legal/terms-and-policies/privacy-policy"
UBUNTU_CODENAME=noble
LOGO=ubuntu-logo

$ verilator --version
Verilator 5.020 2024-01-01 rev (Debian 5.020-1)

$ /tools/Xilinx/Vivado/2024.2/bin/vivado -version
vivado v2024.2 (64-bit)
Tool Version Limit: 2024.11
SW Build 5239630 on Fri Nov 08 22:34:34 MST 2024
IP Build 5239520 on Sun Nov 10 16:12:51 MST 2024
SharedData Build 5239561 on Fri Nov 08 14:39:27 MST 2024
Copyright 1986-2022 Xilinx, Inc. All Rights Reserved.
Copyright 2022-2024 Advanced Micro Devices, Inc. All Rights Reserved.

```




## xv6のコンパイル及び実行形式の変換方法
 以下のコマンドでコンパイル&メモリで読み込む位置にhexファイルにして配置.
```
$ make kernel_hex
```

## Linuxのコンパイル及び実行形式の変換方法
OpenSBI (fw_payload) + Linux 6.12 (tinyconfig, initramfs込み) をビルドし,xv6と同じくsim/kernel.hexに置きます。
ソースは初回にtest/linux/build/srcへ取得され,生成物もすべてtest/linux/build以下に置かれます。
```
$ make linux_hex
```
### Linux デスクトップを開く

リポジトリのルートで次のどれかを実行します。どれも Linux イメージを作り、ウィンドウを開きます。X ディスプレイが必要です。

- `make linux_play` は QEMU でデスクトップとゲームを普通に操作する場合に使います（Python の `tkinter` と `PIL` が必要）。キーボードとマウスがそのまま届きます。カーネルは `make linux_hex` で一度ビルドしたものを使います。

- `make desktop` は QEMU（`qemu-system-riscv64`）で操作する場合に使います。
- `make desktop-rtl` は Verilator で Hibachi の ASIC コア、外部 FPGA、VGA 出力を検証する場合に使います。起動に十数分、切り替えにも時間がかかります。

Linux の `/init`（`test/linux/gui.c`）が 640×480 の RGB565 画像を `/dev/fb0` に描きます。`make desktop` と `make desktop-rtl` のビューアは、クリックやキー入力をシリアルコンソールの行コマンドに変換し、1行ごとに描画ハッシュを照合した画面を表示します。

アプリはそれぞれウィンドウで開きます。

| 操作 | 動作 |
|---|---|
| タスクバーをクリック / Ctrl+0〜6 | アプリを開く（0 は全部しまう）。手前のアプリをもう一度クリックするとしまう |
| 題名の帯をドラッグ | ウィンドウを動かす |
| ウィンドウをクリック | 手前に出す。キーボードは手前のウィンドウに届く |
| 題名の右の `_` / `□` / `x` | しまう / ゲームを全画面にする / 閉じる |
| Esc | 全画面をやめる、ゲームを閉じる、またはウィンドウをしまう |

- **Files**（エクスプローラー）: ダブルクリックでフォルダやファイルを開きます。ファイルの中身は先頭 64 KB までをテキストか 16 進で表示します。フォルダの作成、名前の変更、削除ができます（フォルダは空のときだけ削除可）。
- **Terminal**: 小さなシェル（`test/linux/sh.c`）が動きます。パイプ、`>` `>>` `<`、`;` `&&` `||` `&`、変数、Ctrl+C、上下キーの履歴が使えます。コマンドは `help` で一覧を出します。`if` や `for` などの制御構文、ワイルドカードはありません。
- **Notes**: 直近 6 行をメモリ上に保持します。Clear ボタンか `:clear` で消します。
- **Games**: 一覧をクリックするか、Terminal で `play tetris` のように打ちます。P で一時停止、R でやり直し、F で全画面です。手前にないゲームは止まります。

| ゲーム | `play` の名前 | キーボード | マウス |
|---|---|---|---|
| Tetris | `tetris` | 左右 移動、上 / Z 回転、下 加速、Space 落とす、C ホールド | 動かして列を選ぶ、左 回転、右 落とす |
| 2048 | `2048` | 矢印 | 寄せたい向きへドラッグ |
| Minesweeper | `mines` | 矢印 / WASD 移動、Space / Enter 開ける、X 旗、1 / 2 / 3 難しさ | 左 開ける（開いた数字の上では、旗の数が合えば周りをまとめて開ける）、右 旗。上のボタンで難しさ、顔でやり直し |
| Pinball | `pinball` | Space をためて離すと発射、左右 フリッパー、上 揺らす | 左を長押しして発射、左右ボタン フリッパー |
| Racing | `race` | 上 アクセル、下 ブレーキ、左右 ハンドル | 左を押して加速、右 ブレーキ、押したまま左右でハンドル |
| Hockey | `hockey` | 矢印 | マレットが付いてくる。7 点先取 |

ファイルはすべてメモリ上にあり、電源を切ると消えます。

行コマンド（`make desktop` の入力欄、またはシリアル端末）では、`:N` でアプリを開き、`:x` で手前を閉じ、`@x,y` でクリック、`@x,y,x2,y2` でドラッグします。それ以外の行は手前のウィンドウへ送ります。ゲームでは 1 文字を 1 つのキーとして約 0.13 秒（大文字は 1 秒）押し、ゲームの時間はその分だけ進みます。

画面は QEMU では `test/linux/build/desktop/gui.ppm`、RTL では `sim/ext_system/desktop_run/gui.ppm` に保存されます。
ウィンドウを開かずに最初の画面を検証する場合は `make linux_hex && make -C sim/ext_system run` を使います。

### デスクトップの IPC 測定

`make linux_hex` で GUI 版を作成後、以下を実行します。比較時は同じ `sim/kernel.hex` を使い、構成ごとに `RUN` と `OBJ` を分けてください。

```sh
make -C sim/ext_system desktop-ipc RUN=run_ipc OBJ=obj_ipc EXTRA_VFLAGS="--threads 1"
```

リセット解除からシステム情報、メモ帳、`Hello Hibachi` 入力後の VGA 照合完了までを測定します。
`sim/ext_system/run_ipc/simulation.log` に各画面のハッシュ、総サイクル数、リタイア命令数、平均 IPC が出ます。
VGA のフレーム待ち時間も含みます。

通常は L2 を迂回し、DRAM が 1 AXI サイクルで応答します。リンクと VGA の調停は残ります。
`EXTERNAL_DELAY=1` を指定すると、DRAM 100 AXI サイクル、外部 FPGA のブロッキング L2 は 256 KiB、ヒット時 30 AXI サイクルになります。

```sh
make -C sim/ext_system desktop-ipc EXTERNAL_DELAY=1 OBJ=obj_delay RUN=run_delay
```

[遅延の定義と L2 の設定](ASIC_External_FPGA/README.md)を参照してください。`make -C sim/ext_system test-fast-dram test-l2` で単体検証できます。

遅延モデル（L2 30、DRAM 100）で Linux 6.12.0 の起動から Notes への入力後までを測定した結果です。

| リタイア命令数 | サイクル数 | IPC | L2 読み出しヒット | L2 読み出しミス | ヒット率 |
|---:|---:|---:|---:|---:|---:|
| 99,570,495 | 747,681,001 | 0.133172 | 479,544 | 809,071 | 37.21% |

3 画面の VGA 画素ハッシュが一致し、アンダーフローは 0 件でした。
DRAM の遅延と要求の並行処理数も変更しているため、以前の測定との差にはこれらの影響も含まれます。

以下は L2 導入前の測定例です。外部リンク 16 bit、分周 2、旧 DRAM モデルの設定値 8 で Linux 6.12.0 を実行しました。

| ASIC 構成 | リタイア命令数 | サイクル数 | IPC |
|---|---:|---:|---:|
| 変更前 | 93,202,062 | 226,881,001 | 0.410797 |
| Active List 32、LDQ/STQ 各バンク 8、D キャッシュ 64 KiB、FB 書き込み結合 | 93,212,648 | 184,881,001 | 0.504176 |

## CPU と周辺回路

`src/Top.sv` は CPU、キャッシュ、PLIC、CLINT を含みます。`src/CoreSystem.sv` が UART と ECDSA を接続します。
メモリと UART の外部接続は次のラッパーが担当します。

| 構成 | ラッパー | メモリ | UART |
|---|---|---|---|
| KV260 | `FPGA_EMU/src/TopWrapper.v` → `fpga_top.sv` | AXI | `uart_debug` |
| ASIC | `ASIC/src/soc_top.sv` | `ASIC/src/ExtLink.sv` | [外部ホストポート](Documents/MemoryMap.md#asic-のホスト側-uart-ポート) |
| 通常の RTL シミュレーション | `sim/SimTop.sv` | `MainMemory` | `SimUart` |

`python3 test/mmio_test/run.py` で UART の送受信、PLIC の claim/complete、ECDSA の剰余乗算を検証できます。

## verilator上での実行方法
ビルド時に `FPGA_COMPILE` と `ASIC_COMPILE` の片方だけを指定します。未指定または同時指定はエラーになります。
`sim/Makefile` は `FPGA_COMPILE`、`sim/ext_system/Makefile` は `ASIC_COMPILE` を指定し、両方とも `VERILATOR_COMPILE` を追加します。
simに移動し,make runで実行されます (kernel.hexはmake kernel_hexまたはmake linux_hexがsimに置きます)。ただし,実機での実行に比べてかなり重いです。
```
$ cd sim
$ make run
```

## 生成物の削除

最上位ディレクトリで `make clean` を実行すると、シミュレーション、xv6、SRTテーブル、Vivado/Vitis、論理合成・ベンチマーク解析の生成物を削除します。`sim/kernel.hex`、`analysis/reports` の測定結果や保存されたRTL、Vitisワークスペース全体も削除対象です。必要な結果やワークスペース内で編集したソースは事前に退避してください。`/tmp` やオプションで指定したリポジトリ外の出力先は対象外です。

```bash
$ make clean
```

## yosysでの論理合成・面積・クリティカルパスの測定方法

ASIC 構成（`ASIC_COMPILE`）を標準セルに割り当て、面積と、FF 間の組み合わせ回路の遅延を見積もります。
FPGA での値は [Vivado のレポート](#fpgaの面積とクリティカルパスの確認)を見てください。

### 準備

- slang プラグイン入りの Yosys。[OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build/releases) に含まれます。以下は `/opt/oss-cad-suite` に展開した場合の例です。
- 標準セルの Liberty ファイル（`.lib`）。例: [Nangate45](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts/tree/master/flow/platforms/nangate45/lib) の `NangateOpenCellLibrary_typical.lib` を `analysis_lib/` に置きます（git の管理対象外）。

リポジトリのルートで、以降のコマンドと同じシェルから実行します。

```bash
source /opt/oss-cad-suite/environment
export LIB="$PWD/analysis_lib/NangateOpenCellLibrary_typical.lib"
export TOP=Multiplier      # 測定するモジュール。全体は soc_top
export PERIOD_PS=2000      # 目標周期 [ps]
export OUT=analysis/reports/$TOP
mkdir -p "$OUT"
make asic_filelist         # file.f と src/pdtable_rom.svh を生成
yosys -m slang -p "help read_slang" | head   # プラグインの確認
```

最初は `Multiplier`、`Divider`、`ALU` など小さいモジュールで試してください。`soc_top` は時間とメモリを多く使います。
`Top` は interface のポートを持つため、全体を測るときは `soc_top` を指定します。

### 面積

階層を残して合成し、モジュールごとの面積を出します。

```bash
yosys -m slang -l "$OUT/area.log" -p "
  read_liberty -lib $LIB;
  read_slang --single-unit --allow-use-before-declare --relax-enum-conversions --top $TOP --best-effort-hierarchy -f file.f;
  blackbox *ram_1r1w_*;
  synth -top $TOP;
  dfflibmap -liberty $LIB;
  abc -liberty $LIB;
  opt_clean;
  tee -o $OUT/area.rpt stat -liberty $LIB;
  check -mapped
"
grep -E "Chip area|is unknown" "$OUT/area.rpt"
```

- `Chip area for module` はモジュール単位、`Chip area for top module` は下位を含む合計です。単位は Liberty に従い、Nangate45 では µm² です。
- NAND2 換算のゲート数は、合計を `NAND2_X1` の面積（Nangate45 では 0.798 µm²）で割って求めます。
- 参考値: 2026-12-21 のソースで `soc_top` は 866,435 µm²（NAND2 換算 約 109 万ゲート、うち順序回路 35.7%）です。キャッシュなどの RAM マクロ 59 個（約 50 KiB）、配置配線、クロックツリーは含みません。内訳は CacheSubsystem 16.3%、INTPRF 13.5%、Renamer 13.2%、LSU 11.7%、MMU 9.8%、ExtLink 8.9% です。
- 参考値: FF 間の組み合わせ遅延は `soc_top` 全体で 9.46 ns です（目標 2000 ps で合成、FPU 削除前のソース）。始点は LSU の `fenceq_rp` です。RAM のアクセス時間、FF のセットアップ時間と出力遅延、配線遅延は含みません。
- `ram_1r1w_bram`、`ram_1r1w_lutram` は SRAM マクロに置き換える前提でブラックボックスにしています。`is unknown` と出るセルの面積は合計に**含まれません**。SRAM の面積はメモリコンパイラの値などを別に加えてください。
- 配線、クロックツリー、配置密度の影響は含みません。

`read_slang` のオプションには次の意味があります。

- `--single-unit`: 全ファイルを 1 つのコンパイル単位で読みます。ないと共通ヘッダのパッケージが二重定義になります。
- `--allow-use-before-declare`、`--relax-enum-conversions`: `soc_top` の宣言前の参照と、enum を含む構造体の `'{default: 0}` を許可します。
- `--best-effort-hierarchy`: 可能な範囲で階層を残します。続く `blackbox` で RAM だけを中身のない部品にします。
  `--blackboxed-module` は、幅の違う RAM が 1 つの定義を共有して信号が切り詰められ、面積と遅延が小さく出るため使いません。

### クリティカルパス

階層をまたぐパスも見るため、平坦化してから ABC の `stime -p` で最長パスを表示します。

```bash
cat > "$OUT/abc.constr" <<'EOF'
set_driving_cell BUF_X1
set_load 10.0 [all_outputs]
EOF
yosys -m slang -l "$OUT/timing.log" -p "
  read_liberty -lib $LIB;
  read_slang --single-unit --allow-use-before-declare --relax-enum-conversions --top $TOP --best-effort-hierarchy -f file.f;
  blackbox *ram_1r1w_*;
  synth -top $TOP -flatten;
  dfflibmap -liberty $LIB;
  abc -liberty $LIB -constr $OUT/abc.constr -D $PERIOD_PS;
  opt_clean;
  tee -o $OUT/timing_area.rpt stat -liberty $LIB;
  write_verilog -noattr $OUT/netlist.v
"
grep -E "Delay *=|Path *[0-9]+ --" "$OUT/timing.log"
```

`BUF_X1` は Nangate45 のセル名です。別のライブラリでは、そのバッファ名に変えてください。

- `Delay = ... ps` が最長パスの遅延、`Path` の行が始点から終点までのセルと累積遅延です。
- ABC が見るのは **FF と FF の間の組み合わせ回路だけ**です。FF の clk-to-Q とセットアップ時間、クロックスキュー、配線遅延、SRAM のアクセス時間は入りません。
  `1000000 / Delay[ps]` は周波数 [MHz] の楽観的な上限で、動作周波数の保証にはなりません。
- 比較するときは、同じ Yosys の版、Liberty、`PERIOD_PS` を使ってください。`PERIOD_PS` を小さくすると、遅延を優先して面積が増えることがあります。

FF の遅延とセットアップ時間も含める場合は、出力したネットリストを [OpenSTA](https://github.com/parallaxsw/OpenSTA) で解析します（別途インストールが必要です）。

```bash
cat > "$OUT/sta.tcl" <<'EOF'
read_liberty $::env(LIB)
read_verilog $::env(OUT)/netlist.v
link_design $::env(TOP)
# クロックのポート名は soc_top では clk_in、Multiplier などでは clock
set clk [expr {$::env(TOP) eq "soc_top" ? "clk_in" : "clock"}]
create_clock -name clk -period [expr {$::env(PERIOD_PS) / 1000.0}] [get_ports $clk]
report_checks -path_delay max -format full_clock_expanded
report_worst_slack -max
report_tns
EOF
sta -exit "$OUT/sta.tcl" | tee "$OUT/sta.rpt"
```

Nangate45 の時間単位は ns です。最小周期の目安は `周期 − worst slack`、最大周波数はその逆数です。
この設定で見るのは FF 間のパスです。入出力遅延を指定していないポートと、タイミング情報のない SRAM を通るパスは対象外で、配線遅延も含みません。

`make clean` は `analysis/reports` を削除します。必要な結果は別の場所に保存してください。

## kv260上での実行方法
### 最短手順

用意するもの: KV260、USB ケーブル（JTAG / UART 用）、FAT32 の SD カード、Vivado / Vitis 2024.2。
以下はすべてリポジトリのルートで実行します。`/tools/Xilinx` は実際のインストール先に読み替えてください。

1. bitstream と PS ローダを作ります。初回はプロジェクトも作成します。
   ```sh
   source /tools/Xilinx/Vitis/2024.2/settings64.sh
   make bitstream
   ```
2. OS のイメージを作り、SD カードのルートに `kernel.bin` という名前で置いて、KV260 に挿します。
   ```sh
   TIMEBASE=39999599 make linux_hex
   cp test/linux/build/opensbi/platform/generic/firmware/fw_payload.bin /path/to/sdcard/kernel.bin
   ```
3. 別の端末で PS UART を開きます。ポート番号は `ls -l /dev/serial/by-id` で確認します。
   ```sh
   picocom -b 115200 --imap lfcrlf /dev/ttyUSB2
   ```
4. PL、PS の順に書き込みます。`hw_server` が起動済みなら最初の行は不要です。
   ```sh
   hw_server &
   # ポート 3121 で待ち受けを始めてから実行
   vivado -mode batch -source FPGA_EMU/scripts/install_pl.tcl &&
       xsdb FPGA_EMU/scripts/ps_dram_initializer.tcl
   ```

PS UART に `loader done` に続いて、行頭が `hibachi| ` の出力が出れば、Hibachi が動いています。
電源を切ると PL の内容は消えるので、手順 4 からやり直します。自動で起動させる場合は [QSPI への書き込み](#kv260でのqspiへの書き込み)を見てください。
画面出力、USB 入力、手動での作成手順は以下で説明します。

### FPGAの面積とクリティカルパスの確認

`make bitstream` が成功すると、次のレポートができます。

| 内容 | ファイル |
|---|---|
| タイミング | `vivado/build/timing.rpt` |
| 使用リソース | `vivado/project_1/project_1.runs/impl_1/design_1_wrapper_utilization_placed.rpt` |

```sh
grep -A6 "Design Timing Summary" vivado/build/timing.rpt   # WNS / WHS
grep -m1 -A12 "^Slack" vivado/build/timing.rpt              # 最も厳しいセットアップパス
grep -E "^\| (CLB LUTs|CLB Registers|Block RAM Tile|URAM|DSPs) " \
    vivado/project_1/project_1.runs/impl_1/design_1_wrapper_utilization_placed.rpt
```

`WNS` が 0 以上なら 40 MHz の制約を満たしています。最大周波数の目安は `1000 / (25 − WNS[ns])` MHz です。
パスの `Source` と `Destination` が始点と終点、`Data Path Delay` の `logic` と `route` が論理と配線の内訳です。

モジュールごとの面積と上位 10 本のパスは、配線済みのチェックポイントから出力します（約 2 分）。

```sh
mkdir -p analysis/reports
cat > analysis/reports/fpga_report.tcl <<'EOF'
open_checkpoint vivado/project_1/project_1.runs/impl_1/design_1_wrapper_routed.dcp
report_timing -setup -max_paths 10 -file analysis/reports/fpga_timing.rpt
report_utilization -hierarchical -hierarchical_depth 7 -file analysis/reports/fpga_area.rpt
EOF
vivado -mode batch -nolog -nojournal -source analysis/reports/fpga_report.tcl
```

2026-12-21 のビルドの測定例です（`xck26-sfvc784-2LV-c`、Vivado 2024.2、40 MHz、配置後のリソース、配線後のタイミング）。

| LUT | FF | BRAM | URAM | DSP | WNS | WHS |
|---:|---:|---:|---:|---:|---:|---:|
| 101,027 (86.26%) | 47,247 (20.17%) | 135.5 (94.10%) | 64 (100%) | 4 (0.32%) | 1.427 ns | 0.010 ns |

最長パスは D キャッシュ内（`mshr_info_reg` → `cb/cb_vd_read_data_reg`）で、遅延 23.293 ns のうち配線が 74% です。

### USB キーボード・マウス

KV260 の USB-A 端子にキーボードとマウスを直接接続します。入力に Pmod 変換器や PC 側の入力パッドは不要です。
Pmod のリセットスイッチを使う場合は起動時に離してください。PS UART は従来どおり起動ログの確認に使えます。

- A53 のローダが USB0 の USB 2.0 ホストと基板上の USB5744 ハブを初期化し、HID Boot Protocol で入力を読みます。
- PS 設定は KV260 の USB0 ULPI と USB3_0 (GT Lane2、Ref Clk1 26 MHz) を有効にします。HID の列挙は USB 2.0 側だけを使用します。XSDB の診断は `vivado/usb_init.log` に追記されます。
- PS から PL へ EMIO の出力 63:32 でイベント、出力 19 で要求トグル、入力 12 で受理トグルを渡します。
  PL は既存の HID FIFO、MMIO `0x1000_3000`、割り込み 11 を使用します。
- Hibachi Linux の `hibachi-hid` が有効なイメージでは従来の `/dev/input/event0` と `event1` を使用します。
  17.857 MHz 用イメージから移行するときは `TIMEBASE=39999599 make linux_hex` を実行し、
  `test/linux/build/opensbi/platform/generic/firmware/fw_payload.bin` を SD カードの `kernel.bin` にします。
- 対象は Boot Keyboard と Boot Mouse です。キー押下・解放、相対移動、左右・中央ボタンに対応します。
  ホイール、追加の外付けハブ、独自 HID レポート、USB 入力の UART 文字変換は対象外です。

下記手順で bitstream と PS ローダを両方更新してください。古いプロジェクトの USB0 設定も `make bitstream` 時に更新します。
PS UART で `USB: KV260 hub ports=...`、`USB: keyboard slot=...`、`USB: mouse slot=...` の順に認識を確認できます（機器の順序は接続先に依存します）。
認識しない場合はまずハブのログの有無を確認し、機器を直接挿し直してください。入力変換と PL の転送テストは `make -C sim usb_hid` です。

### KV260 のクロックと命令キャッシュ

PL0 は RPLL の 25 分周で、目標は 40 MHz です。Vivado の算出値は 39.999599 MHz です。
`make bitstream` は既存のプロジェクトでも PL0 を更新します。配線後の WNS または WHS が負なら
ビルドは失敗します。タイミングを満たしたときだけ `vivado/build/` に `hibachi.bit`、`psu_init.tcl`、`hibachi.xsa`、`timing.rpt` を出力します。
失敗時は前回の出力が残るため、ビルド成功を確認してから書き込んでください。

FPGA では命令キャッシュを 2 ウェイ、128 セット、32 バイトラインの 8 KiB にしています。
アドレス変換が必要なフェッチは ITLB の応答をレジスタで受け、変換待ちバッファから物理アドレスで再発行します。
このため ITLB ヒット時も追加のサイクルを要します。物理アドレスが既知の要求は直接キャッシュを参照します。
`make -C sim icache_fault` で変換の成功、ページフォルト、後続のフェッチを確認できます。

### マクロ設定
`FPGA_EMU/scripts/make_project.tcl` が `FPGA_COMPILE` を設定します。既存の Vivado プロジェクトでは `sources_1` と `sim_1` の `verilog_define` に `FPGA_COMPILE` を追加してください。

### UART で CPU の停止箇所を調べる

リポジトリのルートで実行します。

```sh
source /tools/Xilinx/Vitis/2024.2/settings64.sh
make project
make bitstream
```

既存の `vivado/project_1` があれば再利用します。`make bitstream` は TopWrapper の再合成と XSA 出力後に
`vitis/ws/platform` と `vitis/ws/app_component` を作り直すため、編集は `vitis/src` に保存してください。
実機には新しい bitstream と `vitis/ws/app_component/build/app_component.elf` をセットで書き込みます。

ビルド後は SD カードのルートに `kernel.bin` を用意して KV260 に挿します。タイマ周波数が 39,999,599 Hz のイメージを使用します。

端末1で PS UART を開きます。`/dev/ttyUSB2` は接続環境に合わせて変更してください。

```sh
ls -l /dev/serial/by-id
picocom -b 115200 /dev/ttyUSB2
```

端末2でリポジトリのルートから以下を実行します。`hw_server` が既に起動していればその行は省略します。

```sh
source /tools/Xilinx/Vitis/2024.2/settings64.sh
hw_server &
# hw_server がポート 3121 で待ち受けを開始したら実行
vivado -mode batch -source FPGA_EMU/scripts/install_pl.tcl &&
    xsdb FPGA_EMU/scripts/ps_dram_initializer.tcl
```

PL への書き込みが成功すると PS ローダを転送して実行します。端末1で起動ログを確認してください。

Hibachi の文字出力が途切れると、PS UART に同一サイクルで取得した次の値を定期表示します。

- `pc` は最後にコミット処理の対象になった PC、`AL head` は現在の先頭 PC（いずれも下位32ビット）。`valid=0` は空です。
- `done` は先頭命令の完了、`ld/st` は命令種別、`rp/wp/used` は AL の読み出し位置・書き込み位置・使用数です。
- `commit_cycles` は先頭のコミット判定が成立したサイクル数の下位16ビットです。例外やリカバリも含みます。
- `LDQ/STQ` は使用数、`head_ld/head_st` は先頭命令の状態です。`-` は該当エントリなしです。
- `cache_wait` は DCache 応答待ちのロード総数、`dc_full` は DCache の受け入れ制限、`dc_resp` はその瞬間の LSU 向け応答です。
- `mmio_full` は MMIO または FB の満杯、`alloc_stall` は LSU の割り当て停止、`fence_block` は先頭のロードまたはストアへのフェンス制約です。

同じ先頭 PC で `done=0 head_ld=cache_wait` が続き、`commit_cycles` も変わらない場合は、ロードの応答経路を確認します。
瞬間値の `dc_resp=0` だけでは応答消失を判定できません。

AL が空のときは `FE now`（現在の特権モード）、`mtvec`、`mepc`、`redirect`（最後の全体フラッシュ先）を比較します。
`first_va / last_va / last_pa` はフラッシュ翌サイクル以降の ICache ポート0の最初・最後の要求仮想アドレスと最後の応答物理アドレスです。アドレスは下位32ビットです。
`req / res` は各 valid サイクル数の下位16ビットで、旧世代の応答も含み得ます。差分は未完了数を表しません。

### 必要なファイルの作成（手動手順）
まず,以下のコマンドで,.xprを作成してください。
```
$ source /tools/Xilinx/Vitis/2024.2/settings64.sh
$ vivado -mode batch -source FPGA_EMU/scripts/make_project.tcl
```
`FPGA_EMU/scripts` のスクリプトはどのディレクトリで実行してもよく,プロジェクトは常に `vivado/project_1`,.xsaは `vivado/build/hibachi.xsa`,Vitisのワークスペースは `vitis/ws` になります。VivadoのGUIから使う場合は,Tclコンソールで `source <リポジトリ>/FPGA_EMU/scripts/make_project.tcl` を実行します(`bootgen` だけはリポジトリのルートで実行してください)。
次に,作成した.xprプロジェクトから,bitstreamと.xsaファイルを作成します。コンピュータの性能にもよりますが,かなり時間かかります。
```
$ vivado -mode batch -nolog -nojournal -source FPGA_EMU/scripts/make_bitstream.tcl
```
最後に,.xsaファイルやvitis/src/main.cをもとに,dramを初期化してxv6をロードするappを作成します。

vitisを開いて,set workspaceから,vitis/wsを選択してください。
次に,Create platform Componentを左クリックしてください。するとポップアップが出ると思います。
Nmae and LocationはそのままでNextを押し,Select Platform Creation Flowでxsaに先程生成したxsaがbuild以下にあるのでそれを指定してNextをクリックしてください。Select Operating System and processorはgenerate pmu firmwareにチェックをつけNextを押してください。こうすることでプラットフォームが生成されます。

platformが生成されたら,Board Support Packageのxilffsにチェックを入れ,ビルドします。その後,左上のペイントのプラスのマークからApplicationを選び,新たにApplicationを作成します。今回はすべて既定値で大丈夫です。次に,作成されたapp_componentのSource>src以下に,vitis/src/ の main.c, display.c, display.h, usb_hid.c, usb_hid.h, hid_report.h をコピーします(display.c は映像出力用。DisplayPortのドライバ dppsu/dpdma/avbuf はxsaから自動でBSPに入ります)。以上の手順が終わったらbuildしてください。これでappの作成は完了です。

Vitisの画面を使わずに作る場合は,リポジトリのルートで次を実行します(上の手順と同じplatformとappを`vitis/ws`に作り直します。1分ほどかかります)。
```
$ vitis -s FPGA_EMU/scripts/build_app.py
```


### uartの入出力
実際にファイルを書き込む前に挙動を確認するためにpicocomでuart通信のポートを用意します。
まず,次のがps側とつながっているuart通信のポートです。
```
$ picocom -b 115200 --imap lfcrlf /dev/ttyUSB2
```
次に,次のがpl側のcpuとつながっているuartの通信ポートです。
```
$ picocom -b 38400 --imap lfcrlf /dev/ttyUSB0
```
ここで,/dev/ttyUSB*は環境依存なので,以下のコマンドなどで適宜確認してください。
```
ls -l /dev/serial/by-id
```

### kv260への書き込み
まず,bitstreamをpl側に書き込みます。
```
$ hw_server &
$ vivado -mode batch -source FPGA_EMU/scripts/install_pl.tcl
```
次に,appをps側に書き込みます。
```
$ xsdb FPGA_EMU/scripts/ps_dram_initializer.tcl
```
書き込みが終わり次第,osがロードされ,loader doneの表示が出ます。

appは`kernel.bin`を読み終えてからPLのリセット(`pl_resetn0`)を解除し,そこでHibachiのCPUが動き始めます(Pmodのボタン(Pin2)でもリセットできます)。ターミナル上にxv6がブートしている旨の表示が出ます。

PS側uartにも,Hibachiの状態(リセット解除,ボタン,命令を実行したか)と,Hibachiが送信した文字(行頭に`hibachi| `)が出ます。Pmodのuartをつないでいなくても起動の様子が確認できます。

### 映像出力 (HDMI / DisplayPort)
KV260のHDMI(J5)とDisplayPort(J6)は,どちらもPSのDisplayPortコントローラからキャリアカード上のSTDP4320を経由して出力されます。そのため,PL側で映像信号は作らず,次の構成で表示しています。
- Hibachiのフレームバッファ領域(CPUアドレス `0x83f00000`〜, 1MiB)へのアクセスは `FPGA_EMU/src/FbAxiBridge.sv` から `S_AXI_HP2_FPD` を通してPS DDR(`0x13f00000`〜)に書き込まれます。
- PSのapp(`vitis/src/display.c`)がDPDMAでこの領域を読み,640x480@60Hz, RGB565 で出力します。ケーブルの抜き差し(HPD)はappのメインループで監視しているので,モニタは後から接続しても構いません。PS側uartに `display: link up` と出れば出力が始まっています。

xv6は画面に描画しないので,画面には何も出ません(黒画面)。画面を使うのはLinux(`test/linux/platform.dts` の simple-framebuffer)です。Linuxを動かすときは `kernel.bin` として fw_payload.bin を置いてください(appは`0x13f00000`の手前,63MiBまで読み込めます)。



### 予備のキーボード / マウス入力 (UART)
`FPGA_EMU/src/UartHidDevice.sv` が,コンソールと同じUART(pl側, 38400bps)の受信データからキーボード/マウスのパケットを抜き取り,MMIO(`0x1000_3000`〜)とPLICの割り込み11にします。パケット以外の文字はそのままコンソールに届きます。ヘッダの`0xFD`〜`0xFF`はUTF-8の文字列には現れないので,端末から打った文字とは混ざりません。

| パケット | 形式 |
|---|---|
| キーボード | `FF c1 c0 v` code=`{c1,c0}`(14bit, Linuxの`KEY_*`), v=0:離す 1:押す 2:リピート |
| マウス(相対) | `FE b dx dy wh` b[2:0]={中,右,左}, dx/dy/whは値+64 (-64〜63) |
| マウス(絶対) | `FD b x1 x0 y1 y0` x={x1[4:0],x0}, y={y1[4:0],y0} |

レジスタの詳細は`UartHidDevice.sv`の先頭のコメントを見てください。ASICでは使いません(`DN_EXTDEV`は読み出しに0を返すだけ)。

Linux側では,`test/linux/hibachi-hid.c`(`build.sh`がカーネルに組み込みます)がPLICの割り込み11を受けて,キーボードを`/dev/input/event0`,マウスを`/dev/input/event1`として出します。デスクトップ(`gui.c`)はこれを読み,ウィンドウをマウスとキーボードで操作できます。シリアルからの行コマンドもこれまでどおり使えます。

操作は「Linux デスクトップを開く」の表と同じです。

PC側では,picocomの代わりに次の入力パッドを使います。枠をクリックしてからキーを打つとキーボード,枠の中のマウス操作はマウスとしてKV260へ送られます。右側にはUARTの出力(コンソール)が表示され,下の欄からはコンソールへ文字を送れます。
```
$ wish test/linux/hid_input.tcl /dev/ttyUSB0
```
KV260用のLinuxは,タイマの周波数をCPUのクロックに合わせてビルドしてください(`COMMON_PARAMS.svh`の`CLK_HZ`)。
```
$ TIMEBASE=39999599 make linux_hex
```
`test/linux/build/opensbi/platform/generic/firmware/fw_payload.bin`をSDカードに`kernel.bin`として置きます。

デスクトップ,ゲーム,シェルだけを変えたときは,カーネルをビルドし直さずに`kernel.bin`を作れます(clang不要。`make linux_hex`を一度実行してあること)。
```
$ make linux_apps TIMEBASE=39999599
```
できた`test/linux/build/apps/39999599/kernel.bin`をSDカードに置きます。

## kv260でのqspiへの書き込み
上記の手順などを毎回行うのが面倒な場合,kv260上のqspiへ書き込みを行うことで回路がkv260の立ち上がり時に自動でPL側にロードされます。
```
$ bootgen -arch zynqmp -image FPGA_EMU/scripts/qspi_boot.bif -o BOOT.BIN -w on
```
を実行して,kv260のwebuiから生成されたBOOT.BINを書き込んでください。


## ディレクトリ構造
```
----- .vscode            vscodeの設定ファイル等。
 |--- src                CPUのソースコード本体
 |--- sim                verilatorでのシミュレーション用 (testbench, MainMemory, Makefile)
 |--- scripts            vivado,xsdbなどの処理スクリプト
 |--- srt_gen_tools      srt除算用のテーブル作成ツール
 |--- vitis
 |      |--- src         vitisのappを作成する際に用いるdram初期化などのコード
 |      |--- ws          vitisのワークスペース。ここで.appを作成する
 |--- xv6-riscv-revised  xv6のソースコード
 |--- .gitignore         .gitignore
 |--- kv260.xdc          制約ファイル
 |--- Makefile
 |--- README.md
```

## このレポジトリに含まれる著作物

- xv6-riscv
    - https://github.com/mit-pdos/xv6-riscv


