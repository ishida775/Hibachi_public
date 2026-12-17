# ExtLink.sv の単体テスト (Verilator)
#   make test        : リンク幅 8/16/32 x 分周 2/4/6 をすべて実行
#   make run W=16 DIV=4 SEED=1 : 1つの組み合わせだけ実行

RTL_DIR := $(abspath ../../src)
TB_DIR  := $(CURDIR)

SRC = $(RTL_DIR)/COMMON_PARAMS.svh $(RTL_DIR)/HART_DEFS.svh $(RTL_DIR)/../ASIC/src/ExtLink.sv \
      $(TB_DIR)/LinkTargetModel.sv $(TB_DIR)/ExtLink_tb.sv

W    ?= 16
DIV  ?= 4
SEED ?= 1
NUM_REQS ?= 4000

WIDTHS := 8 16 32
DIVS   := 2 4 6

OBJ = obj_dir/W$(W)_D$(DIV)

VFLAGS = --binary --timing -j $(shell nproc) -Wno-fatal -Wno-WIDTH -Wno-UNUSED -Wno-TIMESCALEMOD \
         -I$(RTL_DIR) -DASIC_COMPILE --top-module ExtLink_tb

.PHONY: run test clean

run:
	verilator $(VFLAGS) -GW=$(W) -GLINK_DIV=$(DIV) -GSEED=$(SEED) -GNUM_REQS=$(NUM_REQS) \
	  --Mdir $(OBJ) $(SRC) > $(OBJ).build.log 2>&1 || (mkdir -p obj_dir; cat $(OBJ).build.log; false)
	./$(OBJ)/VExtLink_tb

test:
	@mkdir -p obj_dir
	@fail=0; for w in $(WIDTHS); do for d in $(DIVS); do \
	  $(MAKE) -s run W=$$w DIV=$$d SEED=$$((w*10+d)) > obj_dir/W$${w}_D$${d}.run.log 2>&1; \
	  grep -E "^W=|ERROR" obj_dir/W$${w}_D$${d}.run.log | head -5; \
	  grep -q "^PASS" obj_dir/W$${w}_D$${d}.run.log && echo PASS || { echo FAIL; fail=1; }; \
	done; done; exit $$fail

clean:
	rm -rf obj_dir
