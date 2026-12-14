# Intel Xe2 (Arc B580 / B570, `BMG-G21`): Linux-static bring-up

Pure x86-64 NASM driver over the raw Linux `xe` DRM ioctls, plus Xe2 EU
machine code, following the same pattern as [`../gfx1032/`](../gfx1032/README.md).
No libc, libdrm, Level Zero, or IGC at build or run time. Intel's own tools
are used only to check bytes.

**Status: milestone 1 written and checked offline. Nothing here has run on an
Arc GPU yet.** The kernel bytes and the command buffer match Intel's
assembler and Intel's command headers (see below), but the first
hardware run is still to come.

```sh
make                      # build/test_hello (static, ~9 KB)
make test-hello           # M1 + M2 on the first xe device (./build/test_hello <n> for another)
make test-bw              # GPU read bandwidth: 1 GiB VRAM vs 256 MiB system memory

make verify IGA=/path/to/iga64 CR_DIR=/path/to/compute-runtime
                          # verify-isa + verify-cmds, no GPU needed
```

## What `test_hello` does

1. Scans `/dev/dri/renderD128..191` and keeps the Nth node that answers
   `DRM_IOCTL_XE_DEVICE_QUERY`. Only xe nodes count, so an AMD or Intel
   iGPU on `renderD128` (a Ryzen 8845HS's Radeon 780M, for example) does not
   shift the index.
2. Reads the device id, the memory regions, the engines (it takes the first
   `COMPUTE` engine and falls back to `RENDER`), and the GT topology
   (Xe-cores × EUs × 8 threads, which sets `CFE_STATE`'s thread budget).
3. Creates a dma-fence VM and one exec queue.
4. `xe_alloc` makes a BO private to that VM, mmaps it at a 64 KiB-aligned
   address, and `VM_BIND`s it at **the same address** in the GPU VM. A pointer
   is therefore valid on both the CPU and the GPU, as with KFD on the AMD
   path. System memory BOs are CPU-WB with PAT 1 (L3 WB, 1-way coherent).
   VRAM BOs are CPU-WC with PAT 0 and need a CPU-visible BAR (Resizable BAR).
5. Builds one batch: `PIPE_CONTROL` (stall + invalidate), `STATE_BASE_ADDRESS`
   (instruction base = the kernel's page), `CFE_STATE`, `COMPUTE_WALKER` (SIMD16,
   one EU thread per thread group, 32 B inline data), `PIPE_CONTROL` (dataport
   flush), `MI_BATCH_BUFFER_END`. It submits the batch with `DRM_IOCTL_XE_EXEC`
   and a user-fence signal, then waits on `DRM_IOCTL_XE_WAIT_USER_FENCE`.

| Milestone | Work | Output in | Check |
|---|---|---|---|
| M1 | 256 work-items, 16 thread groups | system memory | `out[gid] == gid*3 + 0x1000` for all |
| M2 | 65 536 work-items, 4 096 thread groups | VRAM (read back through the BAR) | same |

`test_bw` runs `bw_kernel`: 8192 SIMD16 threads, each lane looping over
16 B LSC loads (`load.ugm.d32x4.a64`) with a uniform `jmpi` loop. It reads
every byte of a 1 GiB VRAM buffer and a 256 MiB system-memory buffer. Each
lane XORs what it read, and the host checks all 131 072 lane XORs against the
fill pattern before it trusts the timing (best of 5, wall clock around
exec + user-fence wait). The B580's spec sheet gives 456 GB/s for VRAM.

## Kernel ABI (no hardware local IDs)

```
r0.1:ud   thread group id X          r1.0:uq   inline data[0] (here: out pointer)
lane id   built from a 0x76543210:v immediate (+8 for lanes 8..15)
end       mov r127 = r0 ; send.gtwy (1) null r127 0x0 0x02000010 {EOT}
```

Stores use LSC: `store.ugm.d32.a64 (16|M0) [r20:2] r13:1` (64-bit flat
addresses, built with `addc` + `acc0` so the kernel needs no 64-bit integer ALU op).

## Offline verification

| Target | What it proves | Needs |
|---|---|---|
| `verify-isa` | `hello_kernel.inc` is byte-identical to Intel IGA's `-p=xe2` encoding of `hello_kernel.iga` (dependencies set by `-Xauto-deps`), and IGA disassembles it cleanly. | `iga64`, built standalone from [`intel/intel-graphics-compiler`](https://github.com/intel/intel-graphics-compiler) `visa/iga` |
| `verify-cmds` | `test_hello --dump-batch` (the batch that `xe_build_batch` writes) is byte-identical to the same batch built with the setters in Intel's generated `xe2_hpg_core` command structs. That covers opcodes, lengths, defaults and bit positions, not what the field values mean. | [`intel/compute-runtime`](https://github.com/intel/compute-runtime) checkout |
| `regen-consts` | `xe_consts.inc` (ioctl numbers, struct sizes, field offsets) is produced from `xe_drm.h` by a C `offsetof` program, never typed by hand. | Linux ≥ 6.8 uAPI headers |

These checks have caught one bug so far. `CFE_STATE`'s `OverDispatchControl`
defaults to `NORMAL (2)`, not 0, and that is now encoded.

## Still unverified (needs a B580 under Linux)

- The thread payload layout: group id in `r0.1`, inline data in `r1`. Both
  come from compute-runtime's comments and IGC conventions, and no run has
  confirmed them yet.
- `STATE_BASE_ADDRESS` on the CCS with the KMD's default context. compute-runtime
  emits it on Xe2 too, but with its own heaps.
- The EOT gateway message (`0x02000010`). IGA's Xe2 model disassembles it as
  "end of thread".
- Requirements: kernel ≥ 6.12 (`xe` binds BMG by default), Resizable BAR for M2.

## Roadmap

1. **M1/M2 on hardware** (this directory), then the bandwidth probe.
2. A Q8_0 GEMV, exact against the CPU.
3. K-quant GEMVs, RMSNorm, RoPE, attention, SwiGLU, argmax, like the RDNA2 pack.
4. `asm-llm-xe2`: the `sm86/dense` host linked with an Xe2 `gpu_model.asm`.
5. Bare-metal: a `baremetal/drivers/intel_xe2/` HAL (GuC/HuC load, GGTT/PPGTT,
   CCS ring). This is a separate and much larger project.
