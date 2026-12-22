ROOT := $(abspath ../..)
RTL := $(wildcard $(ROOT)/src/*.sv $(ROOT)/ASIC/src/*.sv) $(ROOT)/src/ecdsa_accel.v $(ROOT)/common_modules/AsyncFifo.sv
CROSS ?= riscv64-unknown-elf-
JOBS ?= 8
.PHONY: run
run: obj_dir/Vsoc_top obj_dir/program.bin
	cd obj_dir && mkdir -p log && ./Vsoc_top

obj_dir/Vsoc_top: $(RTL) $(wildcard $(ROOT)/src/*.svh) main.cpp Makefile
	verilator --cc --exe --build -j $(JOBS) --top-module soc_top -Wno-fatal \
		-I$(ROOT)/src -DASIC_COMPILE -DVERILATOR_COMPILE $(RTL) main.cpp

obj_dir/program.bin: program.S Makefile
	mkdir -p obj_dir
	$(CROSS)gcc -march=rv64i_zicsr -mabi=lp64 -nostdlib -Wl,-Ttext=0x8000 -o obj_dir/program.elf $<
	$(CROSS)objcopy -O binary -j .text obj_dir/program.elf $@

# Optional checkout of the original tapeout harness. The unused upper
# words of both images must be zero. NETLIST_SIM disables ibus probes.
TAPEOUT ?= $(ROOT)/asic_tapeout
.PHONY: tapeout
tapeout: obj_tb/Vtb_top obj_dir/program.bin
	od -An -v -tx4 -w4 obj_dir/program.bin > obj_tb/code.hex
	printf '00000000\n@fff\n0000002a\n' > obj_tb/data.hex
	cd obj_tb && mkdir -p log && ./Vtb_top +MAX_CYCLES=5000 > run.log
	cat obj_tb/run.log
	grep -F '*** PASS ***' obj_tb/run.log

obj_tb/Vtb_top: $(RTL) $(wildcard $(ROOT)/src/*.svh) $(TAPEOUT)/sim/tb_top.v Makefile
	verilator --binary --timing -j $(JOBS) --Mdir obj_tb --top-module tb_top -Wno-fatal \
		-I$(ROOT)/src -I$(TAPEOUT)/src/soc -DNETLIST_SIM -DASIC_COMPILE -DVERILATOR_COMPILE \
		$(RTL) $(TAPEOUT)/sim/tb_top.v
