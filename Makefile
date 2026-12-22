# リポジトリ内のビルド・解析生成物をまとめて削除する。
VIVADO_PROJ_DIR := project_1
VITIS_WORKSPACES := vitis/ws
BUILD_DIR := build
SIM_DIR := sim
XV6_DIR := xv6-riscv-revised
SRT_GEN_TOOLS_DIR := srt_gen_tools

.PHONY: clean clean_vivado clean_vitis clean_build clean_sim clean_xv6 clean_srt_gen_tools clean_analysis clean_test

clean: clean_vivado clean_vitis clean_build clean_sim clean_xv6 clean_srt_gen_tools clean_analysis clean_test

# soc_top 用のファイルリストをルートに生成する。
.PHONY: asic_filelist file.f
asic_filelist: file.f

file.f:
	python3 ASIC/gen_filelist.py

# ------------------------------------------------------------------------------
# Verilator でのシミュレーション (実体は sim/Makefile)
#   make sim                     : ビルドして実行 (sim/kernel.hex を読む)
#   make sim KERNEL=path/to.hex  : 指定した hex を sim/kernel.hex にコピーしてから実行
#   make sim_compile / sim_lint / sim_wave
#   DEBUG=1 はそのまま sim/Makefile に渡る.
# ------------------------------------------------------------------------------
.PHONY: sim sim_compile sim_lint sim_wave

sim: sim_kernel
	$(MAKE) -C $(SIM_DIR) run

sim_compile:
	$(MAKE) -C $(SIM_DIR) compile

sim_lint:
	$(MAKE) -C $(SIM_DIR) lint

sim_wave: sim_kernel
	$(MAKE) -C $(SIM_DIR) wave

.PHONY: sim_kernel
sim_kernel:
ifneq ($(KERNEL),)
	cp $(KERNEL) $(SIM_DIR)/kernel.hex
endif
	@test -s $(SIM_DIR)/kernel.hex || { echo "$(SIM_DIR)/kernel.hex がないか空です. make kernel_hex を実行するか KERNEL=... を指定してください."; exit 1; }

# ------------------------------------------------------------------------------
# xv6 のカーネルをビルドし, 4 バイトごとの hex にして sim/kernel.hex に置く.
#   make kernel_hex
# ------------------------------------------------------------------------------
XV6_KERNEL := $(XV6_DIR)/kernel/kernel
RISCV_OBJCOPY ?= riscv64-unknown-elf-objcopy

.PHONY: kernel_hex
kernel_hex:
	$(MAKE) -C $(XV6_DIR) kernel/kernel
	$(RISCV_OBJCOPY) -O binary $(XV6_KERNEL) $(SIM_DIR)/kernel.bin.tmp
	hexdump -v -e '1/4 "%08x\n"' $(SIM_DIR)/kernel.bin.tmp > $(SIM_DIR)/kernel.hex.tmp
	mv $(SIM_DIR)/kernel.hex.tmp $(SIM_DIR)/kernel.hex
	rm -f $(SIM_DIR)/kernel.bin.tmp

# ------------------------------------------------------------------------------
# OpenSBI + Linux (initramfs 込み) をビルドし, sim/kernel.hex に置く.
#   make linux_hex   (実体は test/linux/build.sh. 生成物は test/linux/build 以下)
#   その後 make sim で実行する. /init に到達すると "HIBACHI Linux userspace reached" を出す.
# ------------------------------------------------------------------------------
LINUX_DIR := test/linux
LINUX_OUT := $(LINUX_DIR)/build

.PHONY: linux_hex
linux_hex:
	OUT=$(abspath $(LINUX_OUT)) $(LINUX_DIR)/build.sh
	cp $(LINUX_OUT)/kernel.hex $(SIM_DIR)/kernel.hex

# カーネルはビルド済みのもの (make linux_hex を一度実行してあること) を使い, デスクトップ,ゲーム,シェル
# (test/linux の gui.c, game_*.h, sh.c) だけを作り直す. clang は要らない.
#   make linux_apps TIMEBASE=39999599   KV260 用. SDカードに置く kernel.bin を作る
#   make linux_play                     QEMU のウィンドウで遊ぶ
.PHONY: linux_apps linux_play
linux_apps:
	OUT=$(abspath $(LINUX_OUT)) $(LINUX_DIR)/pack_apps.sh

linux_play:
	OUT=$(abspath $(LINUX_OUT)) TIMEBASE=10000000 $(LINUX_DIR)/pack_apps.sh
	python3 $(LINUX_DIR)/play_qemu.py $(LINUX_OUT)/apps/10000000/kernel.bin

clean_vivado:
	rm -rf .Xil .xil _ide $(VIVADO_PROJ_DIR)
	rm -f ./*.log ./*.jou
	rm -rf vivado/$(VIVADO_PROJ_DIR) vivado/.Xil vivado/.xil vivado/_ide
	rm -f vivado/*.log vivado/*.jou

clean_vitis:
	rm -rf $(VITIS_WORKSPACES)

clean_build:
	rm -rf $(BUILD_DIR) vivado/build FPGA_EMU/build

clean_sim:
	$(MAKE) -C $(SIM_DIR) clean

clean_xv6:
	$(MAKE) -C $(XV6_DIR) clean

clean_srt_gen_tools:
	$(MAKE) -C $(SRT_GEN_TOOLS_DIR) clean

clean_analysis:
	rm -rf analysis/log analysis/reports
	@if test -d analysis/scripts; then find analysis/scripts -type f \( -name '*.log' -o -name '*.json' -o -name '*_stat.txt' -o -name 'synthesized.v' -o -name 'iiq_synthesized.v' \) -delete; fi
	@if test -d analysis; then find analysis -type d -name __pycache__ -prune -exec rm -rf -- {} +; fi

clean_test:
	find test -type d \( -name __pycache__ -o -name 'obj_dir' -o -name 'obj_dir_*' \) -prune -exec rm -rf -- {} +

.PHONY: desktop desktop-rtl
desktop-rtl: linux_hex
	$(MAKE) -C sim/ext_system desktop OBJ=obj_desktop RUN=desktop_run EXTRA_VFLAGS="--threads 1"

desktop: linux_hex
	mkdir -p $(LINUX_OUT)/desktop
	cd $(LINUX_OUT)/desktop && rm -f gui.ppm && wish $(abspath sim/ext_system/desktop.tcl) $(abspath test/linux/desktop_qemu.py) ../opensbi/platform/generic/firmware/fw_payload.bin

# KV260 の PL と、同じモニタ形式を使う PS UART ローダをまとめて作る。
VIVADO ?= vivado
VITIS ?= vitis
FPGA_SCRIPTS := FPGA_EMU/scripts
.PHONY: project bitstream
project:
	@mkdir -p vivado
	@if test -f vivado/project_1/project_1.xpr; then \
		echo "Using existing vivado/project_1/project_1.xpr"; \
	else \
		$(VIVADO) -mode batch -source $(FPGA_SCRIPTS)/make_project.tcl; \
	fi
	@test -s vivado/project_1/project_1.xpr

bitstream: project
	$(VIVADO) -mode batch -source $(FPGA_SCRIPTS)/make_bitstream.tcl
	$(VITIS) -s $(FPGA_SCRIPTS)/build_app.py
	@test -s vitis/ws/app_component/build/app_component.elf && \
	  test vitis/ws/app_component/build/app_component.elf -nt vivado/build/hibachi.xsa || \
	  { echo "Vitis did not generate a new app_component.elf"; exit 1; }
