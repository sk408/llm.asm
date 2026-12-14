; ============================================================================
; test_bw.asm - Xe2 (Arc B580) GPU read bandwidth: VRAM vs system memory.
;
; bw_kernel reads every byte of the source buffer once (16 B LSC loads, 8192
; SIMD16 threads) and writes each lane's XOR of what it read. The host checks
; all 131072 XORs against the fill pattern, then reports the best of 5 runs.
; Usage: ./test_bw [xe_index]
; ============================================================================

bits 64
default rel

%include "xe_api.inc"

extern g_xe
extern xe_init
extern xe_alloc
extern xe_dispatch
extern xe_wait
extern xe_puts
extern xe_putu

%define GROUPS      8192
%define LANES       (GROUPS * 16)
%define STRIDE      (GROUPS * 256)          ; bytes read per loop iteration
%define VRAM_BYTES  (1 << 30)
%define SYS_BYTES   (256 << 20)
%define RUNS        5
%define WAIT_MS     10000
%define GOLDEN      0x9E3779B9
%define SYS_clock_gettime 228
%define SYS_exit_group    231
%define CLOCK_MONOTONIC   1

section .rodata
msg_banner: db "=== llm.asm: Xe2 read bandwidth (Arc B580), pure NASM over raw xe ioctls ===", 10, 0
msg_initfl: db "[FAIL] xe_init failed at step=", 0
msg_allocf: db "[FAIL] xe_alloc errno=-", 0
msg_runfl:  db "[FAIL] dispatch/wait errno=-", 0
msg_vram:   db "VRAM   (1024 MiB): ", 0
msg_sys:    db "sysmem ( 256 MiB): ", 0
msg_gbs:    db " GB/s, best of 5, ", 0
msg_exact:  db "131072/131072 lane XORs exact", 10, 0
msg_bad:    db "[FAIL] lane XOR mismatch at lane=", 0
msg_novram: db "[SKIP] VRAM: no CPU-visible VRAM (enable Resizable BAR)", 10, 0
msg_nl:     db 10, 0

section .bss
alignb 16
inline:     resb 32
ts:         resq 2
code_va:    resq 1
dst_va:     resq 1
want:       resd LANES

section .text
global _start

%include "bw_kernel.inc"

_start:
    mov     rcx, [rsp]
    xor     ebx, ebx
    cmp     rcx, 2
    jb      .go
    mov     rsi, [rsp + 16]
.digit:
    movzx   eax, byte [rsi]
    sub     eax, '0'
    cmp     eax, 9
    ja      .go
    imul    ebx, ebx, 10
    add     ebx, eax
    inc     rsi
    jmp     .digit
.go:
    lea     rdi, [msg_banner]
    call    xe_puts
    mov     edi, ebx
    call    xe_init
    test    rax, rax
    jns     .ok
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_initfl]
    call    xe_puts
    mov     rdi, rbx
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
    jmp     fail
.ok:
    mov     edi, 0x10000
    mov     esi, XA_SYS
    call    xe_alloc
    test    rax, rax
    js      alloc_fail
    mov     [code_va], rax
    mov     rdi, rax
    lea     rsi, [bw_kernel]
    mov     ecx, bw_kernel_end - bw_kernel
    rep     movsb
    mov     edi, LANES * 4
    mov     esi, XA_SYS
    call    xe_alloc
    test    rax, rax
    js      alloc_fail
    mov     [dst_va], rax

    cmp     qword [g_xe + XE_VRAM_VISIBLE], VRAM_BYTES
    jb      .novram
    lea     rdi, [msg_vram]
    mov     esi, VRAM_BYTES
    mov     edx, XA_VRAM
    call    probe
    jmp     .sys
.novram:
    lea     rdi, [msg_novram]
    call    xe_puts
.sys:
    lea     rdi, [msg_sys]
    mov     esi, SYS_BYTES
    mov     edx, XA_SYS
    call    probe
    xor     edi, edi
    jmp     exit

; probe(rdi = label, esi = bytes, edx = XA_*)
probe:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r15, rdi
    mov     r12d, esi
    mov     edi, esi
    mov     esi, edx
    call    xe_alloc
    test    rax, rax
    js      alloc_fail
    mov     r13, rax                        ; src

    ; fill: dword k = k * GOLDEN; want[(k >> 2) & (LANES - 1)] ^= that
    lea     rdi, [want]
    mov     ecx, LANES
    xor     eax, eax
    rep     stosd
    mov     ecx, r12d
    shr     ecx, 2                          ; dwords
    xor     edx, edx                        ; k
.fill:
    imul    eax, edx, GOLDEN
    mov     [r13 + rdx * 4], eax
    mov     esi, edx
    shr     esi, 2
    and     esi, LANES - 1
    lea     rdi, [want]
    xor     [rdi + rsi * 4], eax
    inc     edx
    cmp     edx, ecx
    jb      .fill

    mov     [inline], r13
    mov     rax, [dst_va]
    mov     [inline + 8], rax
    mov     eax, r12d
    xor     edx, edx
    mov     ecx, STRIDE
    div     ecx
    mov     [inline + 16], eax              ; iterations
    mov     dword [inline + 20], STRIDE

    call    run_once                        ; warm-up (and the result check)
    lea     rsi, [want]
    mov     rdi, [dst_va]
    xor     ecx, ecx
.chk:
    mov     eax, [rdi + rcx * 4]
    cmp     eax, [rsi + rcx * 4]
    jne     .bad
    inc     ecx
    cmp     ecx, LANES
    jb      .chk

    mov     r14, -1                         ; best ns
    mov     ebx, RUNS
.time:
    call    now_ns
    push    rax
    call    run_once
    call    now_ns
    pop     rcx
    sub     rax, rcx
    cmp     rax, r14
    cmovb   r14, rax
    dec     ebx
    jnz     .time

    mov     rdi, r15
    call    xe_puts
    mov     eax, r12d                       ; GB/s * 10 = bytes * 10 / ns
    imul    rax, rax, 10
    xor     edx, edx
    div     r14
    mov     rbx, rax
    xor     edx, edx
    mov     ecx, 10
    div     rcx
    push    rdx
    mov     rdi, rax
    call    xe_putu
    mov     byte [inline], '.'              ; inline is free again
    pop     rax
    add     al, '0'
    mov     [inline + 1], al
    mov     byte [inline + 2], 0
    lea     rdi, [inline]
    call    xe_puts
    lea     rdi, [msg_gbs]
    call    xe_puts
    lea     rdi, [msg_exact]
    call    xe_puts
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.bad:
    push    rcx
    lea     rdi, [msg_bad]
    call    xe_puts
    pop     rdi
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
    jmp     fail

run_once:
    mov     rdi, [code_va]
    lea     rsi, [inline]
    mov     edx, GROUPS
    mov     ecx, 16
    call    xe_dispatch
    test    rax, rax
    js      .fl
    mov     edi, WAIT_MS
    call    xe_wait
    test    rax, rax
    js      .fl
    ret
.fl:
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_runfl]
    call    xe_puts
    mov     rdi, rbx
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
    jmp     fail

now_ns:
    mov     eax, SYS_clock_gettime
    mov     edi, CLOCK_MONOTONIC
    lea     rsi, [ts]
    syscall
    imul    rax, [ts], 1000000000
    add     rax, [ts + 8]
    ret

alloc_fail:
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_allocf]
    call    xe_puts
    mov     rdi, rbx
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
fail:
    mov     edi, 1
exit:
    mov     eax, SYS_exit_group
    syscall
