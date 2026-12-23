# Verilator でのシミュレーション
# このディレクトリで make run を実行する. kernel.hex はこのディレクトリに置く (トップの make kernel_hex / make linux_hex が置く).

# RTL のソース (src) と,シミュレーション専用のファイル (このディレクトリ)
RTL_DIR := $(abspath ../src)
SIM_DIR := $(CURDIR)

RTL_SRC = $(shell find $(RTL_DIR) -type f -name '*.sv' ! -name 'vivado_*.sv') $(RTL_DIR)/ecdsa_accel.v
SIM_SRC = $(SIM_DIR)/SimTop.sv $(SIM_DIR)/SimUart.sv $(SIM_DIR)/MainMemory.sv $(SIM_DIR)/SimFbAxiMem.sv $(abspath ../FPGA_EMU/src/FbAxiBridge.sv) $(abspath ../FPGA_EMU/src/UartHidDevice.sv)
SIM_CPP = $(SIM_DIR)/uart_device.cpp $(SIM_DIR)/testbench.cpp
SRC = $(RTL_SRC) $(SIM_SRC)
TOPMODULE = SimTop

# 出力ファイル
VERILATOR_OBJ_DIR = obj_dir
LOG_DIR = log

# Verilator共通オプション
COMMON_VFLAGS = --cc --exe --build -j $(shell nproc) --threads 2 -O3
COMMON_VFLAGS += -CFLAGS "-O3 -march=native -mtune=native -DNDEBUG"
COMMON_VFLAGS += --x-assign fast --x-initial fast --noassert
COMMON_VFLAGS += -Wall -Wno-fatal
COMMON_VFLAGS += --Wno-UNDRIVEN
COMMON_VFLAGS += --Wno-BLKSEQ
COMMON_VFLAGS += --Wno-UNUSED
COMMON_VFLAGS += -I$(VERILATOR_ROOT)/include
COMMON_VFLAGS += -I$(RTL_DIR)
COMMON_VFLAGS += -DFPGA_COMPILE -DVERILATOR_COMPILE
# デバッグ専用の信号・フィールドを持たせる場合は make DEBUG=1 とする(DEBUG_EN).
ifeq ($(DEBUG),1)
COMMON_VFLAGS += -DDEBUG_EN
endif

# 通常シミュレーション用
VFLAGS = $(COMMON_VFLAGS)
VFLAGS += --top-module $(TOPMODULE) --prefix VTop
VFLAGS += --Mdir $(VERILATOR_OBJ_DIR)

.PHONY: lint compile run wave clean

# Verilator の Lint チェック
lint:
	verilator --lint-only --timing -I$(RTL_DIR) -DFPGA_COMPILE -DVERILATOR_COMPILE --top-module $(TOPMODULE) --prefix VTop $(SRC)

compile:
	verilator $(VFLAGS) $(SRC) $(SIM_CPP)

# Verilator でシミュレーション実行
run: compile
	mkdir -p $(LOG_DIR)
	./$(VERILATOR_OBJ_DIR)/VTop

wave: compile
	./$(VERILATOR_OBJ_DIR)/VTop
	gtkwave waveform.vcd

clean:
	rm -rf $(VERILATOR_OBJ_DIR) $(LOG_DIR) waveform.vcd gprof.log profcfunc.log kernel.hex

# KV260: 範囲外の命令フェッチが主記憶に流れず、後続のフェッチが完了すること。
.PHONY: icache_fault
icache_fault:
	verilator --binary --timing -j 4 -I../src -DFPGA_COMPILE -Wno-fatal -Wno-PINMISSING \
		--top-module ICacheFaultTest --Mdir obj_dir_icache_fault \
		$(addprefix ../src/,TREE_PLRU_FUNC.sv cache_cb_if.sv itlb_if.sv mm_icache_if.sv \
			mm_dcache_if.sv ram_1r1w_bram.sv ram_1r1w_lutram.sv CacheCB.sv Cache.sv CacheSubsystem.sv) \
		ICacheFaultTest.sv
	./obj_dir_icache_fault/VICacheFaultTest

.PHONY: usb_hid
usb_hid:
	mkdir -p obj_dir_usb_hid
	$(CC) -std=c11 -Wall -Wextra -Werror usb_report_test.c -o obj_dir_usb_hid/report_test
	./obj_dir_usb_hid/report_test
	verilator --binary --timing -j 4 -I../src -DFPGA_COMPILE --top-module UsbHidTest \
		--Mdir obj_dir_usb_hid ../FPGA_EMU/src/UartHidDevice.sv UsbHidTest.sv
	./obj_dir_usb_hid/VUsbHidTest

.PHONY: test-issue-mul
test-issue-mul:
	@set -e; work=$$(mktemp -d); trap 'rm -rf "$$work"' EXIT; \
	verilator --binary --timing -j 4 -I$(RTL_DIR) -DVERILATOR_COMPILE -DASIC_COMPILE \
	  --top-module MultiplierTest --Mdir "$$work/mul" $(RTL_DIR)/Multiplier.sv MultiplierTest.sv; \
	"$$work/mul/VMultiplierTest"; \
	for oldest in 0 1; do \
	  verilator --binary --timing -j 4 -I$(RTL_DIR) -DVERILATOR_COMPILE -DFPGA_COMPILE \
	    --top-module IssueWakeupTest "-GOLDEST=1'b$$oldest" --Mdir "$$work/iq$$oldest" \
	    $(RTL_DIR)/IntIssueQueue.sv IssueWakeupTest.sv; \
	  "$$work/iq$$oldest/VIssueWakeupTest"; \
	done
