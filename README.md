# Hibachi

## 目次

- [概要](#概要)
- [環境](#環境)
- [ディレクトリ構造](#ディレクトリ構造)
- [xv6のコンパイル及び実行形式の変換方法](#xv6のコンパイル及び実行形式の変換方法)
- [verilator上での実行方法](#verilator上での実行方法)
- [yosysでの論理合成方法](#yosysでの論理合成方法)
- [kv260上での実行方法](#kv260上での実行方法)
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

リポジトリのルートで次のどちらかを実行します。どちらも Linux イメージをビルドし、Tk（`wish`）のウィンドウを開きます。X ディスプレイが必要です。

- `make desktop` は QEMU（`qemu-system-riscv64`）で操作する場合に使います。
- `make desktop-rtl` は Verilator で Hibachi の ASIC コア、外部 FPGA、VGA 出力を検証する場合に使います。起動に十数分、切り替えにも時間がかかります。

Linux の `/init`（`test/linux/gui.c`）が 640×480 の RGB565 画像を `/dev/fb0` に描きます。ビューアはクリックやキー入力をシリアルコンソールのコマンドに変換し、描画ハッシュを照合した画面を表示します。

下のドックをクリックするか Ctrl と数字キーを同時に押します。0 は壁紙、1 はアプリ一覧、2 はシステム情報、3 はメモ帳です。メモ帳ではウィンドウ下の入力欄に半角英数字・記号を最大 39 文字入力して Enter を押します。直近 6 行をメモリ上に保持し、`:clear` で消去します。数字 0〜3 の単独入力は画面切り替え用です。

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
| KV260 | `FPGA/src/TopWrapper.v` → `fpga_top.sv` | AXI | `uart_debug` |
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

## yosysでの論理合成方法
Yosysは`/opt/oss-cad-suite/bin/yosys`にあります。SystemVerilogの読み込みにはslangプラグインを使用します。
リポジトリのルートから以下を実行してください。

```bash
$ /opt/oss-cad-suite/bin/yosys -V
$ cd analysis/scripts
$ /opt/oss-cad-suite/bin/yosys -m slang -l synth.log -s synth.ys
```

`rtl.f`に記載したソースを読み込み、`synth.ys`でトップモジュール`Top`の論理合成、統計表示、回路チェックを行います。
`rtl.f`のソースパスは`/path/to/Hibachi/src/`以下の絶対パスで記載しているため、実行前に実際の配置場所に合わせて修正してください。
FPGA 合成時は読み込みオプションに `-DFPGA_COMPILE` を指定してください。

実行ログは`analysis/scripts/synth.log`に保存され、合成が完了すると同じディレクトリに`synthesized.v`と`synthesized.json`が生成されます。論理合成には時間がかかる場合があります。

## kv260上での実行方法
まず,ハードウェア側の接続を行います。今回はuartの接続先にpcを使用しますが,HibachiIOを使用する場合はuartの接続先をBasys3に入れ替えるだけです。

### ハードウェアの用意
KV260のpmodからは,uartの接続,リセットスイッチの接続を行います。画像のようにしてそれらを接続してください。なお,リセットスイッチは通電中にrstがかかり続け,通電を切ったらrstがかからなくなる状態になります。そのため,osの起動までは基本的に通電させておき,osの起動の際に通電を切る側へスイッチしてください。

### マクロ設定
`FPGA/scripts/make_project.tcl` が `FPGA_COMPILE` を設定します。既存の Vivado プロジェクトでは `sources_1` と `sim_1` の `verilog_define` に `FPGA_COMPILE` を追加してください。

### 必要なファイルの作成
まず,以下のコマンドで,.xprを作成してください。
```
$ source /tools/Xilinx/Vitis/2024.2/settings64.sh
$ vivado -mode batch -source FPGA/scripts/make_project.tcl
```
次に,作成した.xprプロジェクトから,bitstreamと.xsaファイルを作成します。コンピュータの性能にもよりますが,かなり時間かかります。
```
$ vivado -mode batch -nolog -nojournal -source scripts/make_bitstream.tcl
```
最後に,.xsaファイルやvitis/src/main.cをもとに,dramを初期化してxv6をロードするappを作成します。

vitisを開いて,set workspaceから,vitis/wsを選択してください。
次に,Create platform Componentを左クリックしてください。するとポップアップが出ると思います。
Nmae and LocationはそのままでNextを押し,Select Platform Creation Flowでxsaに先程生成したxsaがbuild以下にあるのでそれを指定してNextをクリックしてください。Select Operating System and processorはgenerate pmu firmwareにチェックをつけNextを押してください。こうすることでプラットフォームが生成されます。

platformが生成されたら,Board Support Packageのxilffsにチェックを入れ,ビルドします。その後,左上のペイントのプラスのマークからApplicationを選び,新たにApplicationを作成します。今回はすべて既定値で大丈夫です。次に,作成されたapp_componentのSource>src以下にmain.cを作成し,vitis/src/main.cの内容をコピペします。以上の手順が終わったらbuildしてください。これでappの作成は完了です。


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
$ vivado -mode batch -source scripts/install_pl.tcl
```
次に,appをps側に書き込みます。
```
$ xsdb scripts/ps_dram_initializer.tcl
```
書き込みが終わり次第,osがロードされ,loader doneの表示が出ます。

ここまで来たら,あとは先程kv260に接続したスイッチを入れて実行を開始してください。おそらくターミナル上にxv6がブートしている旨の表示が出ます。


## kv260でのqspiへの書き込み
上記の手順などを毎回行うのが面倒な場合,kv260上のqspiへ書き込みを行うことで回路がkv260の立ち上がり時に自動でPL側にロードされます。
```
$ bootgen -arch zynqmp -image scripts/qspi_boot.bif -o BOOT.BIN -w on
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


## ライセンス

MIT
