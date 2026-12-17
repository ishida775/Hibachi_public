# ASIC + 外部FPGA (ASIC_External_FPGA/LinkTarget) + DRAMモデル の全体シミュレーション
#   make run            : test/linux/build/kernel.hex (make linux_hex が生成) を起動する
#   make run LIMIT=N    : 最大コアサイクル数 (既定 2,000,000,000)
#   make run                  : L2 なし、DRAM 1 AXI サイクル
#   make run EXTERNAL_DELAY=1 : L2 と遅延付き DRAM を有効化
# リンクの幅と分周比は src/COMMON_PARAMS.svh の EXT_LINK_WIDTH / EXT_LINK_CLK_DIV.
# Linuxの /init は /dev/fb0 にテスト模様を書き,VGA出力をsim_main.cppが照合する (run/frame.ppm に保存).
# その後 "HIBACHI Linux userspace reached" を出したところで終了する.

ROOT    := $(abspath ../..)
RTL_DIR := $(ROOT)/src
ASIC_DIR := $(ROOT)/ASIC/src
EXT_DIR := $(ROOT)/ASIC_External_FPGA/src
SIM_DIR := $(CURDIR)

RTL_SRC = $(shell find $(RTL_DIR) -type f -name '*.sv' ! -name 'vivado_*.sv') $(RTL_DIR)/ecdsa_accel.v
ASIC_SRC = $(wildcard $(ASIC_DIR)/*.sv)
COMMON_SRC = $(ROOT)/common_modules/AsyncFifo.sv
EXT_SRC = $(EXT_DIR)/BlockingL2.sv $(EXT_DIR)/LinkTarget.sv $(EXT_DIR)/VgaScanout.sv $(EXT_DIR)/AxiReadArbiter.sv
SIM_SRC = $(ROOT)/sim/SimUart.sv $(SIM_DIR)/AxiMemModel.sv $(SIM_DIR)/SimSystem.sv

KERNEL_HEX ?= $(ROOT)/test/linux/build/kernel.hex
LIMIT ?= 2000000000
EXTERNAL_DELAY ?= 0
MEM_LATENCY ?= 100
L2_LATENCY ?= 30
L2_LINES ?= 8192
L2_ENABLE ?= 1
# 1にするとMainMemory.svと同じく範囲外のアドレスを折り返す(切り分け用)
ALIAS ?= 0
# 0にするとVGAの読み出しを止める(切り分け用)
VGA ?= 1

OBJ = obj_dir
RUN = run

VFLAGS = --cc --exe --build -j $(shell nproc) --threads 2 -O3
VFLAGS += -CFLAGS "-O3 -march=native -mtune=native -DNDEBUG"
VFLAGS += --x-assign fast --x-initial fast --noassert
VFLAGS += -Wall -Wno-fatal -Wno-UNDRIVEN -Wno-BLKSEQ -Wno-UNUSED -Wno-TIMESCALEMOD
VFLAGS += -I$(RTL_DIR)
VFLAGS += -DVERILATOR_COMPILE -DASIC_COMPILE
ifeq ($(EXTERNAL_DELAY),1)
VFLAGS += -DEXTERNAL_DELAY
endif
# 例外/割り込みを標準出力(console.log)に出す (Renamer.sv)
VFLAGS += -DTRAPLOG_EN $(EXTRA_VFLAGS)
VFLAGS += --top-module SimSystem -GMEM_LATENCY=$(MEM_LATENCY) -GALIAS_LIKE_MAINMEMORY=$(ALIAS) -GVGA_ENABLE=$(VGA)
VFLAGS += -GL2_LATENCY=$(L2_LATENCY) -GL2_LINES=$(L2_LINES) -GL2_ENABLE=$(L2_ENABLE)
VFLAGS += --Mdir $(OBJ)

.PHONY: build run clean

build:
	verilator $(VFLAGS) $(RTL_SRC) $(COMMON_SRC) $(ASIC_SRC) $(EXT_SRC) $(SIM_SRC) $(SIM_DIR)/sim_main.cpp > build.log 2>&1 \
	  || (grep -E "%Error" build.log | head -20; false)

run: build
	mkdir -p $(RUN)/log
	cp $(KERNEL_HEX) $(RUN)/kernel.hex
	cp $(RTL_DIR)/pdtable.hex $(RTL_DIR)/pdtable.mem $(RUN)/
	cd $(RUN) && ../$(OBJ)/VSimSystem $(LIMIT) > console.log 2> simulation.log; \
	  status=$$?; tail -3 simulation.log; exit $$status

clean:
	rm -rf $(OBJ) $(RUN) build.log

.PHONY: desktop
desktop: build
	mkdir -p $(RUN)/log
	cp $(KERNEL_HEX) $(RUN)/kernel.hex
	cp $(RTL_DIR)/pdtable.hex $(RTL_DIR)/pdtable.mem $(RUN)/
	cd $(RUN) && rm -f gui.ppm && wish ../desktop.tcl ../$(OBJ)/VSimSystem $(LIMIT)

# 同じLinuxイメージで起動・メモ帳の表示・入力の3画面を検証し、終了時のIPCを測る。
.PHONY: desktop-ipc
desktop-ipc: build
	mkdir -p $(RUN)/log
	cp $(KERNEL_HEX) $(RUN)/kernel.hex
	cp $(RTL_DIR)/pdtable.hex $(RTL_DIR)/pdtable.mem $(RUN)/
	cd $(RUN) && printf '3\nHello Hibachi\n' | HIBACHI_DESKTOP=1 ../$(OBJ)/VSimSystem $(LIMIT) >console.log 2>simulation.log; \
	  status=$$?; tail -4 simulation.log; exit $$status
	test "$$(grep -c 'GUI checked:' $(RUN)/simulation.log)" = 3

.PHONY: test-l2
test-l2:
	verilator --binary --timing -j 4 -DEXTERNAL_DELAY --top-module BlockingL2_tb --Mdir obj_l2_test \
	  $(EXT_DIR)/BlockingL2.sv AxiMemModel.sv BlockingL2_tb.sv
	./obj_l2_test/VBlockingL2_tb

.PHONY: test-fast-dram
test-fast-dram:
	verilator --binary --timing -j 4 --top-module FastDram_tb --Mdir obj_fast_dram_test \
	  AxiMemModel.sv FastDram_tb.sv
	./obj_fast_dram_test/VFastDram_tb
