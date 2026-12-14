; ============================================================================
; xe.asm - Pure x86-64 NASM driver for Intel Xe2 GPUs (Arc B580 / B570,
;          BMG-G21) over the raw Linux `xe` DRM uAPI.
;          Zero libc, zero libdrm, zero Level Zero, zero IGC.
;
; API (System V calling convention):
;   xe_init(edi = gpu index)            -> rax = 0 | -step   (see XE_STEP_*)
;   xe_alloc(rdi = bytes, esi = XA_*)   -> rax = VA | -errno
;       One VA for CPU and GPU: the BO is mmapped at a 64 KiB aligned address
;       and VM_BIND maps it at the same address in the GPU VM.
;   xe_build_batch(rdi = dst, rsi = kernel VA, rdx = 32 B inline data,
;                  ecx = thread groups X, r8d = SIMD (16|32), r9d = max threads)
;                                       -> rax = batch bytes
;   xe_dispatch(rdi = kernel VA, rsi = inline data, edx = groups X, ecx = SIMD)
;                                       -> rax = 0 | -errno  (builds + submits)
;   xe_exec(rdi = batch VA)             -> rax = 0 | -errno
;   xe_wait(rdi = timeout ms)           -> rax = 0 | -errno (-ETIME on timeout)
;   xe_puts / xe_putu / xe_puthex(rdi)  -> stdout;  xe_eputs(rdi) -> stderr
;
; One workgroup = one EU thread of SIMD lanes; the kernel derives its global
; id from r0.1 (group id) and a lane-index immediate, so the walker needs no
; local-ID generation and the 32 B inline data land in r1.
; ============================================================================

bits 64
default rel

%include "xe_consts.inc"
%include "xe2.inc"
%include "xe_api.inc"

%define SYS_write       1
%define SYS_close       3
%define SYS_mmap        9
%define SYS_ioctl       16
%define SYS_openat      257
%define AT_FDCWD        -100
%define O_RDWR          2
%define O_CLOEXEC       0x80000
%define PROT_NONE       0
%define PROT_RW         3
%define MAP_SHARED      0x01
%define MAP_PRIVATE     0x02
%define MAP_FIXED       0x10
%define MAP_ANONYMOUS   0x20
%define MAP_NORESERVE   0x4000
%define EINTR           4
%define EAGAIN          11

%define BO_ALIGN        0x10000         ; dGPU VRAM pages are 64 KiB
%define QBUF_BYTES      0x10000
%define BIND_TIMEOUT_NS 5000000000
%define PAT_WB_1WAY     1               ; xe2_pat_table[1]: L3 WB, 1-way coherent (sysmem)
%define PAT_WB          0               ; xe2_pat_table[0]: L3 WB, non-coherent (VRAM)
%define EU_THREADS      8               ; hardware threads per Xe2 EU

global g_xe
global xe_init
global xe_alloc
global xe_build_batch
global xe_dispatch
global xe_exec
global xe_wait
global xe_puts
global xe_eputs
global xe_putu
global xe_puthex

section .bss
alignb 64
g_xe:           resb XE_SIZEOF
alignb 8
args:           resb 256
eci:            resb 8              ; drm_xe_engine_class_instance for queue create
sync:           resb SZ_drm_xe_sync
bind_fence:     resq 1
bind_seq:       resq 1
qbuf:           resb QBUF_BYTES
pathbuf:        resb 32
numbuf:         resb 32

section .rodata
path_prefix:    db "/dev/dri/renderD", 0
hexdig:         db "0123456789abcdef"

section .text

; ---------------------------------------------------------------- helpers ---
; xe_ioctl(esi = cmd, rdx = arg) -> rax (retries EINTR/EAGAIN)
xe_ioctl:
    mov     edi, [g_xe + XE_FD]
.again:
    mov     eax, SYS_ioctl
    push    rdi
    push    rsi
    push    rdx
    syscall
    pop     rdx
    pop     rsi
    pop     rdi
    cmp     rax, -EINTR
    je      .again
    cmp     rax, -EAGAIN
    je      .again
    test    rax, rax
    jns     .ok
    mov     [g_xe + XE_LAST_ERR], eax
.ok:
    ret

; zero(rdi = dst, ecx = bytes)
zero:
    push    rdi
    xor     eax, eax
    rep     stosb
    pop     rdi
    ret

; query(esi = DRM_XE_DEVICE_QUERY_*) -> rax = bytes in qbuf | -errno
; Asks for the size first, as the uAPI requires, then fills qbuf.
query:
    push    rbx
    mov     ebx, esi
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_device_query
    call    zero
    mov     [args + drm_xe_device_query.query], ebx
    mov     esi, DRM_IOCTL_XE_DEVICE_QUERY
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .out
    mov     eax, [args + drm_xe_device_query.size]
    cmp     eax, QBUF_BYTES
    ja      .big
    lea     rcx, [qbuf]
    mov     [args + drm_xe_device_query.data], rcx
    mov     esi, DRM_IOCTL_XE_DEVICE_QUERY
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .out
    mov     eax, [args + drm_xe_device_query.size]
    jmp     .out
.big:
    mov     rax, -7                         ; -E2BIG
.out:
    pop     rbx
    ret

; popcount of ecx bytes at rsi -> eax
popcnt_bytes:
    xor     eax, eax
.l: test    ecx, ecx
    jz      .d
    movzx   edx, byte [rsi]
    popcnt  edx, edx
    add     eax, edx
    inc     rsi
    dec     ecx
    jmp     .l
.d: ret

; open_render(edi = minor) -> rax = fd | -errno
open_render:
    lea     r8, [pathbuf]
    lea     rsi, [path_prefix]
.cp: mov    al, [rsi]
    test    al, al
    jz      .num
    mov     [r8], al
    inc     rsi
    inc     r8
    jmp     .cp
.num:                                       ; minor is 128..191: three digits
    mov     eax, edi
    xor     edx, edx
    mov     ecx, 100
    div     ecx
    add     al, '0'
    mov     [r8], al
    mov     eax, edx
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    add     al, '0'
    mov     [r8 + 1], al
    add     dl, '0'
    mov     [r8 + 2], dl
    mov     byte [r8 + 3], 0
    mov     eax, SYS_openat
    mov     edi, AT_FDCWD
    lea     rsi, [pathbuf]
    mov     edx, O_RDWR | O_CLOEXEC
    syscall
    ret

; ------------------------------------------------------------------ init ---
; xe_init(edi = gpu index) -> rax = 0 | -step
; The index counts xe devices only, so an AMD/Intel iGPU on renderD128
; does not shift it.
xe_init:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, edi                       ; wanted xe index
    xor     r13d, r13d                      ; xe devices seen
    mov     r14d, 128                       ; render minor
.scan:
    cmp     r14d, 192
    jae     .nodev
    mov     edi, r14d
    call    open_render
    test    rax, rax
    js      .next
    mov     [g_xe + XE_FD], eax
    mov     esi, DRM_XE_DEVICE_QUERY_CONFIG
    call    query
    test    rax, rax
    js      .notxe
    cmp     r13d, r12d
    je      .found
    inc     r13d
.notxe:
    mov     eax, SYS_close
    mov     edi, [g_xe + XE_FD]
    syscall
.next:
    inc     r14d
    jmp     .scan
.nodev:
    mov     rax, -XE_STEP_OPEN
    jmp     .ret

.found:
    mov     [g_xe + XE_MINOR], r14d
    ; ---- config: device id / revision, flags, VA bits
    mov     rax, [qbuf + drm_xe_query_config.info + 8 * DRM_XE_QUERY_CONFIG_REV_AND_DEVICE_ID]
    mov     ecx, eax
    and     ecx, 0xFFFF
    mov     [g_xe + XE_DEVID], ecx
    shr     eax, 16
    and     eax, 0xFF
    mov     [g_xe + XE_REVID], eax
    mov     rax, [qbuf + drm_xe_query_config.info + 8 * DRM_XE_QUERY_CONFIG_FLAGS]
    mov     [g_xe + XE_CFG_FLAGS], eax
    mov     rax, [qbuf + drm_xe_query_config.info + 8 * DRM_XE_QUERY_CONFIG_VA_BITS]
    mov     [g_xe + XE_VA_BITS], eax

    ; ---- memory regions: placement masks for sysmem and VRAM
    mov     esi, DRM_XE_DEVICE_QUERY_MEM_REGIONS
    call    query
    test    rax, rax
    js      .fail_mem
    mov     ecx, [qbuf + drm_xe_query_mem_regions.num_mem_regions]
    lea     rsi, [qbuf + drm_xe_query_mem_regions.mem_regions]
.mr:
    test    ecx, ecx
    jz      .mr_done
    movzx   eax, word [rsi + drm_xe_mem_region.instance]
    xor     edx, edx
    bts     edx, eax                        ; placement bit = 1 << instance
    cmp     word [rsi + drm_xe_mem_region.mem_class], DRM_XE_MEM_REGION_CLASS_SYSMEM
    jne     .mr_vram
    or      [g_xe + XE_SYS_PLACE], edx
    jmp     .mr_next
.mr_vram:
    cmp     dword [g_xe + XE_VRAM_PLACE], 0 ; first VRAM region (tile 0)
    jne     .mr_next
    mov     [g_xe + XE_VRAM_PLACE], edx
    mov     rax, [rsi + drm_xe_mem_region.total_size]
    mov     [g_xe + XE_VRAM_BYTES], rax
    mov     rax, [rsi + drm_xe_mem_region.cpu_visible_size]
    mov     [g_xe + XE_VRAM_VISIBLE], rax
.mr_next:
    add     rsi, SZ_drm_xe_mem_region
    dec     ecx
    jmp     .mr
.mr_done:
    cmp     dword [g_xe + XE_SYS_PLACE], 0
    je      .fail_mem

    ; ---- engines: first COMPUTE (CCS), else RENDER (RCS)
    mov     esi, DRM_XE_DEVICE_QUERY_ENGINES
    call    query
    test    rax, rax
    js      .fail_eng
    mov     ebx, DRM_XE_ENGINE_CLASS_COMPUTE
.eng_pass:
    mov     ecx, [qbuf + drm_xe_query_engines.num_engines]
    lea     rsi, [qbuf + drm_xe_query_engines.engines]
.eng:
    test    ecx, ecx
    jz      .eng_none
    movzx   eax, word [rsi + drm_xe_engine_class_instance.engine_class]
    cmp     eax, ebx
    je      .eng_found
    add     rsi, SZ_drm_xe_engine
    dec     ecx
    jmp     .eng
.eng_none:
    cmp     ebx, DRM_XE_ENGINE_CLASS_RENDER
    je      .fail_eng
    mov     ebx, DRM_XE_ENGINE_CLASS_RENDER
    jmp     .eng_pass
.eng_found:
    mov     rax, [rsi]                      ; class, instance, gt_id, pad
    mov     [eci], rax
    mov     [g_xe + XE_ENG_CLASS], ebx
    movzx   eax, word [rsi + drm_xe_engine_class_instance.gt_id]
    mov     [g_xe + XE_GT], eax

    ; ---- topology: Xe-cores (DSS) and EUs per core on that GT
    mov     esi, DRM_XE_DEVICE_QUERY_GT_TOPOLOGY
    call    query
    test    rax, rax
    js      .fail_topo
    lea     r15, [qbuf + rax]               ; end
    lea     rbx, [qbuf]
    xor     r13d, r13d                      ; EU/DSS (8-wide count)
    xor     r12d, r12d                      ; EU/DSS (SIMD16 count, Xe2)
.topo:
    lea     rax, [rbx + drm_xe_query_topology_mask.mask]
    cmp     rax, r15
    ja      .topo_done
    mov     r8d, [rbx + drm_xe_query_topology_mask.num_bytes]
    movzx   eax, word [rbx + drm_xe_query_topology_mask.gt_id]
    cmp     eax, [g_xe + XE_GT]
    jne     .topo_next
    movzx   r9d, word [rbx + drm_xe_query_topology_mask.type]
    lea     rsi, [rbx + drm_xe_query_topology_mask.mask]
    mov     ecx, r8d
    call    popcnt_bytes
    cmp     r9d, DRM_XE_TOPO_DSS_COMPUTE
    jne     .t1
    mov     [g_xe + XE_DSS], eax
    jmp     .topo_next
.t1: cmp    r9d, DRM_XE_TOPO_EU_PER_DSS
    jne     .t2
    mov     r13d, eax
    jmp     .topo_next
.t2: cmp    r9d, DRM_XE_TOPO_SIMD16_EU_PER_DSS
    jne     .topo_next
    mov     r12d, eax
.topo_next:
    lea     rbx, [rbx + drm_xe_query_topology_mask.mask + r8]
    jmp     .topo
.topo_done:
    test    r12d, r12d
    cmovz   r12d, r13d
    mov     [g_xe + XE_EU_PER_DSS], r12d
    mov     eax, [g_xe + XE_DSS]
    imul    eax, r12d
    imul    eax, EU_THREADS
    test    eax, eax
    jz      .fail_topo
    mov     [g_xe + XE_MAX_THREADS], eax

    ; ---- VM (dma-fence mode: no LR, no faults)
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_vm_create
    call    zero
    mov     esi, DRM_IOCTL_XE_VM_CREATE
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .fail_vm
    mov     eax, [args + drm_xe_vm_create.vm_id]
    mov     [g_xe + XE_VM], eax

    ; ---- exec queue on the chosen engine
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_exec_queue_create
    call    zero
    mov     word [args + drm_xe_exec_queue_create.width], 1
    mov     word [args + drm_xe_exec_queue_create.num_placements], 1
    mov     eax, [g_xe + XE_VM]
    mov     [args + drm_xe_exec_queue_create.vm_id], eax
    lea     rax, [eci]
    mov     [args + drm_xe_exec_queue_create.instances], rax
    mov     esi, DRM_IOCTL_XE_EXEC_QUEUE_CREATE
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .fail_q
    mov     eax, [args + drm_xe_exec_queue_create.exec_queue_id]
    mov     [g_xe + XE_QUEUE], eax

    ; ---- fence page (exec user fence) and batch buffer, both in sysmem
    mov     edi, 4096
    mov     esi, XA_SYS
    call    xe_alloc
    test    rax, rax
    js      .fail_bo
    mov     [g_xe + XE_FENCE], rax
    mov     edi, 0x10000
    mov     esi, XA_SYS
    call    xe_alloc
    test    rax, rax
    js      .fail_bo
    mov     [g_xe + XE_BATCH], rax
    xor     eax, eax
    jmp     .ret

.fail_mem:  mov rax, -XE_STEP_MEM
            jmp .ret
.fail_eng:  mov rax, -XE_STEP_ENGINE
            jmp .ret
.fail_topo: mov rax, -XE_STEP_TOPO
            jmp .ret
.fail_vm:   mov rax, -XE_STEP_VM
            jmp .ret
.fail_q:    mov rax, -XE_STEP_QUEUE
            jmp .ret
.fail_bo:   mov rax, -XE_STEP_BO
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------- alloc ---
; xe_alloc(rdi = bytes, esi = XA_* flags) -> rax = VA (CPU == GPU) | -errno
xe_alloc:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    lea     rbx, [rdi + BO_ALIGN - 1]
    and     rbx, -BO_ALIGN                  ; size
    mov     r12d, esi                       ; flags

    ; ---- GEM_CREATE, private to our VM
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_gem_create
    call    zero
    mov     [args + drm_xe_gem_create.size], rbx
    mov     eax, [g_xe + XE_VM]
    mov     [args + drm_xe_gem_create.vm_id], eax
    test    r12d, XA_VRAM
    jz      .sys
    mov     eax, [g_xe + XE_VRAM_PLACE]
    test    eax, eax
    jz      .novram
    mov     [args + drm_xe_gem_create.placement], eax
    mov     dword [args + drm_xe_gem_create.flags], DRM_XE_GEM_CREATE_FLAG_NEEDS_VISIBLE_VRAM
    mov     word [args + drm_xe_gem_create.cpu_caching], DRM_XE_GEM_CPU_CACHING_WC
    mov     r15d, PAT_WB
    jmp     .create
.novram:
    mov     rax, -19                        ; -ENODEV
    jmp     .ret
.sys:
    mov     eax, [g_xe + XE_SYS_PLACE]
    mov     [args + drm_xe_gem_create.placement], eax
    mov     word [args + drm_xe_gem_create.cpu_caching], DRM_XE_GEM_CPU_CACHING_WB
    mov     r15d, PAT_WB_1WAY
.create:
    mov     esi, DRM_IOCTL_XE_GEM_CREATE
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .ret
    mov     r13d, [args + drm_xe_gem_create.handle]

    ; ---- fake offset for mmap
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_gem_mmap_offset
    call    zero
    mov     [args + drm_xe_gem_mmap_offset.handle], r13d
    mov     esi, DRM_IOCTL_XE_GEM_MMAP_OFFSET
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .ret
    mov     r14, [args + drm_xe_gem_mmap_offset.offset]

    ; ---- reserve size + 64 KiB, then map the BO at the aligned address
    mov     eax, SYS_mmap
    xor     edi, edi
    lea     rsi, [rbx + BO_ALIGN]
    mov     edx, PROT_NONE
    mov     r10d, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE
    mov     r8, -1
    xor     r9d, r9d
    syscall
    test    rax, rax
    js      .ret
    lea     rdi, [rax + BO_ALIGN - 1]
    and     rdi, -BO_ALIGN
    mov     eax, SYS_mmap
    mov     rsi, rbx
    mov     edx, PROT_RW
    mov     r10d, MAP_SHARED | MAP_FIXED
    mov     r8d, [g_xe + XE_FD]
    mov     r9, r14
    syscall
    test    rax, rax
    js      .ret
    mov     r14, rax                        ; VA

    ; ---- VM_BIND at the same VA, then wait for the bind's user fence
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_vm_bind
    call    zero
    mov     eax, [g_xe + XE_VM]
    mov     [args + drm_xe_vm_bind.vm_id], eax
    mov     dword [args + drm_xe_vm_bind.num_binds], 1
    mov     [args + drm_xe_vm_bind.bind + drm_xe_vm_bind_op.obj], r13d
    mov     [args + drm_xe_vm_bind.bind + drm_xe_vm_bind_op.pat_index], r15w
    mov     [args + drm_xe_vm_bind.bind + drm_xe_vm_bind_op.range], rbx
    mov     [args + drm_xe_vm_bind.bind + drm_xe_vm_bind_op.addr], r14
    mov     dword [args + drm_xe_vm_bind.bind + drm_xe_vm_bind_op.op], DRM_XE_VM_BIND_OP_MAP
    mov     dword [args + drm_xe_vm_bind.num_syncs], 1
    lea     rax, [sync]
    mov     [args + drm_xe_vm_bind.syncs], rax
    lea     rdi, [sync]
    mov     ecx, SZ_drm_xe_sync
    call    zero
    mov     dword [sync + drm_xe_sync.type], DRM_XE_SYNC_TYPE_USER_FENCE
    mov     dword [sync + drm_xe_sync.flags], DRM_XE_SYNC_FLAG_SIGNAL
    lea     rax, [bind_fence]               ; VM_BIND: a CPU pointer
    mov     [sync + drm_xe_sync.addr], rax
    mov     rax, [bind_seq]
    inc     rax
    mov     [bind_seq], rax
    mov     [sync + drm_xe_sync.timeline_value], rax
    mov     esi, DRM_IOCTL_XE_VM_BIND
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .ret
    lea     rdi, [bind_fence]
    mov     rsi, [bind_seq]
    xor     edx, edx                        ; any queue
    mov     rcx, BIND_TIMEOUT_NS
    call    wait_ufence
    test    rax, rax
    js      .ret
    mov     rax, r14
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; wait_ufence(rdi = CPU addr, rsi = value, edx = exec queue | 0, rcx = ns)
;   -> rax = 0 | -errno
wait_ufence:
    push    rdi
    push    rsi
    push    rdx
    push    rcx
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_wait_user_fence
    call    zero
    pop     rcx
    pop     rdx
    pop     rsi
    pop     rdi
    mov     [args + drm_xe_wait_user_fence.addr], rdi
    mov     word [args + drm_xe_wait_user_fence.op], DRM_XE_UFENCE_WAIT_OP_EQ
    mov     [args + drm_xe_wait_user_fence.value], rsi
    mov     qword [args + drm_xe_wait_user_fence.mask], -1
    mov     [args + drm_xe_wait_user_fence.timeout], rcx
    mov     [args + drm_xe_wait_user_fence.exec_queue_id], edx
    mov     esi, DRM_IOCTL_XE_WAIT_USER_FENCE
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .r
    xor     eax, eax
.r: ret

; ----------------------------------------------------------------- batch ---
; xe_build_batch(rdi = dst, rsi = kernel VA, rdx = inline data (32 B),
;                ecx = thread groups X, r8d = SIMD (16|32), r9d = max threads)
;   -> rax = BB_BYTES
xe_build_batch:
    push    rcx
    push    rdi
    mov     r10, rdx
    mov     r11, rsi
    mov     ecx, BB_BYTES
    call    zero
    pop     rdi
    pop     rcx

    ; PIPE_CONTROL: stall, then invalidate state/constant/texture/instruction
    ; caches so freshly written kernels and SBA are seen.
    mov     dword [rdi + BB_OFF_PC0], PIPE_CONTROL_DW0
    mov     dword [rdi + BB_OFF_PC0 + 4], PC1_CS_STALL | PC1_STATE_CACHE_INV | PC1_CONST_CACHE_INV | PC1_TEXTURE_CACHE_INV | PC1_INSTR_CACHE_INV

    ; STATE_BASE_ADDRESS: everything at 0 except Instruction Base, which is
    ; the kernel's 4 KiB page (KSP is a 32-bit offset from it).
    lea     rax, [rdi + BB_OFF_SBA]
    mov     dword [rax], STATE_BASE_ADDRESS_DW0
    mov     dword [rax + 4], SBA_MODIFY                 ; general state
    mov     dword [rax + 16], SBA_MODIFY                ; surface state
    mov     dword [rax + 24], SBA_MODIFY                ; dynamic state
    mov     rdx, r11
    and     rdx, -4096
    or      rdx, SBA_MODIFY
    mov     [rax + 40], rdx                             ; instruction base
    mov     dword [rax + 48], SBA_SIZE_MAX              ; general state size
    mov     dword [rax + 52], SBA_SIZE_MAX              ; dynamic state size
    mov     dword [rax + 60], SBA_SIZE_MAX              ; instruction size
    mov     dword [rax + 64], SBA_MODIFY                ; bindless surface
    mov     dword [rax + 76], SBA_MODIFY                ; bindless sampler

    ; CFE_STATE: no scratch, thread budget from topology
    lea     rax, [rdi + BB_OFF_CFE]
    mov     dword [rax], CFE_STATE_DW0
    mov     edx, r9d
    shl     edx, CFE3_MAX_THREADS_SHIFT
    or      edx, CFE3_OVERDISPATCH_NORMAL
    mov     [rax + 12], edx

    ; COMPUTE_WALKER
    lea     rax, [rdi + BB_OFF_CW]
    mov     dword [rax], COMPUTE_WALKER_DW0
    cmp     r8d, 32
    je      .s32
    mov     dword [rax + 4 * 4], (1 << CW4_SIMD_SIZE_SHIFT) | CW4_EMIT_INLINE | (1 << CW4_MESSAGE_SIMD_SHIFT)
    mov     dword [rax + 4 * CW_DW_EXEC_MASK], 0xFFFF
    jmp     .sd
.s32:
    mov     dword [rax + 4 * 4], (2 << CW4_SIMD_SIZE_SHIFT) | CW4_EMIT_INLINE | (2 << CW4_MESSAGE_SIMD_SHIFT)
    mov     dword [rax + 4 * CW_DW_EXEC_MASK], 0xFFFFFFFF
.sd:
    mov     [rax + 4 * CW_DW_TG_X], ecx
    mov     dword [rax + 4 * CW_DW_TG_Y], 1
    mov     dword [rax + 4 * CW_DW_TG_Z], 1
    mov     edx, r11d
    and     edx, 0xFC0                                  ; KSP: offset in page, 64 B aligned
    mov     [rax + 4 * (CW_DW_IDD + IDD_DW_KSP)], edx
    mov     dword [rax + 4 * (CW_DW_IDD + IDD_DW_THREADS)], 1
    movdqu  xmm0, [r10]
    movdqu  xmm1, [r10 + 16]
    movdqu  [rax + 4 * CW_DW_INLINE], xmm0
    movdqu  [rax + 4 * CW_DW_INLINE + 16], xmm1

    ; PIPE_CONTROL: stall + flush the dataport so results reach memory
    mov     dword [rdi + BB_OFF_PC1], PIPE_CONTROL_DW0 | PC0_DATAPORT_FLUSH | PC0_UNTYPED_DP_FLUSH
    mov     dword [rdi + BB_OFF_PC1 + 4], PC1_CS_STALL | PC1_FORCE_DEV_COHERENCY

    mov     dword [rdi + BB_OFF_END], MI_BATCH_BUFFER_END
    mov     eax, BB_BYTES
    ret

; xe_dispatch(rdi = kernel VA, rsi = inline data, edx = groups X, ecx = SIMD)
xe_dispatch:
    mov     r8d, ecx
    mov     ecx, edx
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, [g_xe + XE_BATCH]
    mov     r9d, [g_xe + XE_MAX_THREADS]
    call    xe_build_batch
    mov     rdi, [g_xe + XE_BATCH]
    jmp     xe_exec

; ------------------------------------------------------------ exec/wait ---
; xe_exec(rdi = batch VA) -> rax = 0 | -errno
xe_exec:
    push    rbx
    mov     rbx, rdi
    lea     rdi, [sync]
    mov     ecx, SZ_drm_xe_sync
    call    zero
    mov     dword [sync + drm_xe_sync.type], DRM_XE_SYNC_TYPE_USER_FENCE
    mov     dword [sync + drm_xe_sync.flags], DRM_XE_SYNC_FLAG_SIGNAL
    mov     rax, [g_xe + XE_FENCE]          ; EXEC: a GPU VA (== CPU VA here)
    mov     [sync + drm_xe_sync.addr], rax
    mov     rax, [g_xe + XE_SEQ]
    inc     rax
    mov     [g_xe + XE_SEQ], rax
    mov     [sync + drm_xe_sync.timeline_value], rax
    lea     rdi, [args]
    mov     ecx, SZ_drm_xe_exec
    call    zero
    mov     eax, [g_xe + XE_QUEUE]
    mov     [args + drm_xe_exec.exec_queue_id], eax
    mov     dword [args + drm_xe_exec.num_syncs], 1
    lea     rax, [sync]
    mov     [args + drm_xe_exec.syncs], rax
    mov     [args + drm_xe_exec.address], rbx
    mov     word [args + drm_xe_exec.num_batch_buffer], 1
    mov     esi, DRM_IOCTL_XE_EXEC
    lea     rdx, [args]
    call    xe_ioctl
    test    rax, rax
    js      .r
    xor     eax, eax
.r: pop     rbx
    ret

; xe_wait(rdi = timeout ms) -> rax = 0 | -errno
xe_wait:
    imul    rcx, rdi, 1000000
    mov     rdi, [g_xe + XE_FENCE]
    mov     rsi, [g_xe + XE_SEQ]
    mov     edx, [g_xe + XE_QUEUE]
    jmp     wait_ufence

; ---------------------------------------------------------------- output ---
xe_eputs:
    mov     r8d, 2
    jmp     put_fd
xe_puts:
    mov     r8d, 1
put_fd:                                     ; rdi = cstr, r8d = fd
    mov     rsi, rdi
    xor     edx, edx
.len:
    cmp     byte [rsi + rdx], 0
    je      .w
    inc     edx
    jmp     .len
.w: mov     eax, SYS_write
    mov     edi, r8d
    syscall
    ret

xe_putu:
    mov     rax, rdi
    lea     rsi, [numbuf + 31]
    mov     byte [rsi], 0
    mov     ecx, 10
.l: xor     edx, edx
    div     rcx
    add     dl, '0'
    dec     rsi
    mov     [rsi], dl
    test    rax, rax
    jnz     .l
    mov     rdi, rsi
    jmp     xe_puts

xe_puthex:
    lea     rsi, [numbuf + 31]
    mov     byte [rsi], 0
    mov     rax, rdi
.l: mov     edx, eax
    and     edx, 15
    movzx   edx, byte [hexdig + rdx]
    dec     rsi
    mov     [rsi], dl
    shr     rax, 4
    jnz     .l
    dec     rsi
    mov     byte [rsi], 'x'
    dec     rsi
    mov     byte [rsi], '0'
    mov     rdi, rsi
    jmp     xe_puts
