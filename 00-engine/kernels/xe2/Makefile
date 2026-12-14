# Intel Xe2 (Arc B580 / B570, BMG-G21) Linux-static bring-up over raw xe ioctls.
# Pure NASM + ld. The verify-* targets use Intel tools only to check bytes:
#   IGA      = iga64 from intel/intel-graphics-compiler (visa/iga, standalone build)
#   CR_DIR   = an intel/compute-runtime checkout (generated Xe2 command headers)
#   XE_UAPI  = a Linux tree's include/uapi (xe_drm.h) for regen-consts

NASM      := nasm
LD        := ld
CC        := cc
CXX       := c++
PYTHON    := python3
BUILD     := build
NASMFLAGS := -Werror -f elf64 -I.
LDFLAGS   := -static -nostdlib --gc-sections -s -z noexecstack

IGA       ?= iga64
CR_DIR    ?= ../../../../compute-runtime
XE_UAPI   ?= /usr/include
CR_INL    := $(CR_DIR)/shared/source/generated/xe2_hpg_core/hw_cmds_generated_xe2_hpg_core.inl

KERNELS   := hello_kernel bw_kernel

.PHONY: all clean test-hello test-bw verify verify-isa verify-cmds regen-kernels regen-consts

all: $(BUILD)/test_hello $(BUILD)/test_bw

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/xe.o: xe.asm xe_consts.inc xe2.inc xe_api.inc | $(BUILD)
	$(NASM) $(NASMFLAGS) -o $@ $<

$(BUILD)/test_hello.o: test_hello.asm xe2.inc xe_api.inc hello_kernel.inc | $(BUILD)
	$(NASM) $(NASMFLAGS) -o $@ $<

$(BUILD)/test_hello: $(BUILD)/xe.o $(BUILD)/test_hello.o
	$(LD) $(LDFLAGS) -o $@ $^

$(BUILD)/test_bw.o: test_bw.asm xe_api.inc bw_kernel.inc | $(BUILD)
	$(NASM) $(NASMFLAGS) -o $@ $<

$(BUILD)/test_bw: $(BUILD)/xe.o $(BUILD)/test_bw.o
	$(LD) $(LDFLAGS) -o $@ $^

test-bw: $(BUILD)/test_bw
	$(BUILD)/test_bw

test-hello: $(BUILD)/test_hello
	$(BUILD)/test_hello

verify: verify-isa verify-cmds

# Every checked-in kernel .inc == IGA's encoding of its .iga source.
verify-isa: | $(BUILD)
	@set -e; for k in $(KERNELS); do \
	  $(IGA) -p=xe2 -a -Xauto-deps $$k.iga -o $(BUILD)/$$k.iga.bin; \
	  printf 'bits 64\n%%include "%s.inc"\n' $$k > $(BUILD)/$$k.wrap.asm; \
	  $(NASM) -f bin -I. -o $(BUILD)/$$k.inc.bin $(BUILD)/$$k.wrap.asm; \
	  cmp $(BUILD)/$$k.iga.bin $(BUILD)/$$k.inc.bin; \
	  $(IGA) -p=xe2 -d $(BUILD)/$$k.inc.bin > /dev/null; \
	  echo "[PASS] $$k: $$(stat -c %s $(BUILD)/$$k.inc.bin) bytes == IGA -p=xe2"; \
	done

# The NASM-built batch == the same batch built with Intel's Xe2 command structs.
$(BUILD)/xe2cmds.inl: $(CR_INL) | $(BUILD)
	sed -E 's/^(\s*)([A-Z_][A-Z0-9_]*) state;/\1tag\2 state;/' $< > $@

$(BUILD)/check_batch: tools/check_batch.cpp $(BUILD)/xe2cmds.inl
	$(CXX) -std=c++17 -w -DXE2_CMDS_INL='"$(abspath $(BUILD)/xe2cmds.inl)"' -o $@ $<

verify-cmds: $(BUILD)/test_hello $(BUILD)/check_batch
	$(BUILD)/test_hello --dump-batch | $(BUILD)/check_batch

regen-kernels: | $(BUILD)
	@set -e; for k in $(KERNELS); do \
	  $(IGA) -p=xe2 -a -Xauto-deps $$k.iga -o $(BUILD)/$$k.iga.bin; \
	  $(PYTHON) tools/krn2inc.py $$k $(BUILD)/$$k.iga.bin $$k.inc; \
	done

regen-consts: | $(BUILD)
	$(CC) -I$(XE_UAPI) -o $(BUILD)/gen_xe_consts tools/gen_xe_consts.c
	$(BUILD)/gen_xe_consts > xe_consts.inc

clean:
	rm -rf $(BUILD)
