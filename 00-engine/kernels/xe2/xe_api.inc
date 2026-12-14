; xe_api.inc - g_xe layout, xe_alloc flags and xe_init failure steps

%ifndef XE_API_INC
%define XE_API_INC

; xe_alloc flags
%define XA_SYS          0               ; system memory, CPU WB, GPU 1-way coherent
%define XA_VRAM         1               ; CPU-visible VRAM (resizable BAR), CPU WC

; xe_init returns -step on failure
%define XE_STEP_OPEN    1               ; no xe render node with that index
%define XE_STEP_MEM     2
%define XE_STEP_ENGINE  3
%define XE_STEP_TOPO    4
%define XE_STEP_VM      5
%define XE_STEP_QUEUE   6
%define XE_STEP_BO      7

; g_xe fields
%define XE_FD           0               ; u32
%define XE_MINOR        4               ; u32 render minor (128 + n)
%define XE_DEVID        8               ; u32 PCI device id (0xE20B = Arc B580)
%define XE_REVID        12              ; u32
%define XE_CFG_FLAGS    16              ; u32 DRM_XE_QUERY_CONFIG_FLAGS
%define XE_VA_BITS      20              ; u32
%define XE_SYS_PLACE    24              ; u32 placement mask
%define XE_VRAM_PLACE   28              ; u32 placement mask (0 = no VRAM)
%define XE_VRAM_BYTES   32              ; u64
%define XE_VRAM_VISIBLE 40              ; u64 CPU-visible VRAM
%define XE_ENG_CLASS    48              ; u32
%define XE_GT           52              ; u32
%define XE_DSS          56              ; u32 Xe-cores
%define XE_EU_PER_DSS   60              ; u32
%define XE_MAX_THREADS  64              ; u32 DSS * EU * 8
%define XE_VM           68              ; u32
%define XE_QUEUE        72              ; u32
%define XE_LAST_ERR     76              ; i32 last -errno from an ioctl
%define XE_FENCE        80              ; u64 VA of the exec user fence
%define XE_SEQ          88              ; u64 last submitted fence value
%define XE_BATCH        96              ; u64 VA of the batch buffer
%define XE_SIZEOF       128

%endif
