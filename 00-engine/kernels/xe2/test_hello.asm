; ============================================================================
; test_hello.asm - Proof-of-life: pure x86-64 NASM -> Intel Xe2 GPU (Arc B580)
;                  Zero libc, zero libdrm, zero Level Zero, zero IGC.
;
; Launches hello_kernel (out[gid] = gid * 3 + 0x1000, SIMD16) over raw xe
; ioctls and one COMPUTE_WALKER:
;   M1:   256 work-items (16 thread groups), output in system memory
;   M2: 65536 work-items (4096 thread groups), output in VRAM, read back
;       through the CPU-visible BAR
; Usage: ./test_hello [xe_index]        (counts xe devices only)
;        ./test_hello --dump-batch      (writes the M1 batch to stdout, no GPU)
; ============================================================================

bits 64
default rel

%include "xe_api.inc"
%include "xe2.inc"

extern g_xe
extern xe_init
extern xe_alloc
extern xe_build_batch
extern xe_dispatch
extern xe_wait
extern xe_puts
extern xe_putu
extern xe_puthex

%define ADD_CONST   0x1000
%define M1_N        256
%define M2_N        65536
%define SIMD        16
%define WAIT_MS     5000
%define SYS_write   1
%define SYS_exit_group 231

; fixed addresses used only by --dump-batch (matched by tools/check_batch.cpp)
%define DUMP_KERNEL_VA  0x0000123456789040
%define DUMP_OUT_VA     0x00007F0000010000
%define DUMP_THREADS    1280

section .rodata
msg_banner:  db "=== llm.asm: Pure NASM + Xe2 EU machine code (Arc B580) over raw xe ioctls ===", 10, 0
msg_initfl:  db "[FAIL] xe_init failed at step=", 0
msg_errno:   db " errno=-", 0
msg_nl:      db 10, 0
msg_init1:   db "[OK] renderD", 0
msg_init2:   db " device=", 0
msg_init3:   db " rev=", 0
msg_init4:   db " Xe-cores=", 0
msg_init5:   db " EU/core=", 0
msg_init6:   db " threads=", 0
msg_init7:   db " VRAM MiB=", 0
msg_init8:   db " visible MiB=", 0
msg_init9:   db " engine class=", 0
msg_allocfl: db "[FAIL] xe_alloc errno=-", 0
msg_execfl:  db "[FAIL] exec errno=-", 0
msg_m1:      db "[..] M1: 256 work-items (16 x SIMD16), output in system memory...", 10, 0
msg_m2:      db "[..] M2: 65536 work-items (4096 x SIMD16), output in VRAM...", 10, 0
msg_tmo:     db "[FAIL] user fence wait errno=-", 0
msg_pass1:   db "[PASS] M1: 256/256 work-items exact. out[255]=", 0
msg_pass2:   db "[PASS] M2: 65536/65536 work-items exact via VRAM. out[65535]=", 0
msg_fail:    db "[FAIL] mismatch at gid=", 0
msg_got:     db " got=", 0
msg_want:    db " want=", 0
msg_novram:  db "[SKIP] M2: no CPU-visible VRAM (enable Resizable BAR)", 10, 0
arg_dump:    db "--dump-batch", 0

section .bss
alignb 16
inline:      resb 32
dumpbuf:     resb BB_BYTES
code_va:     resq 1

section .text
global _start

%include "hello_kernel.inc"

_start:
    mov     rcx, [rsp]                      ; argc
    xor     ebx, ebx                        ; xe index
    cmp     rcx, 2
    jb      .go
    mov     rsi, [rsp + 16]                 ; argv[1]
    lea     rdi, [arg_dump]
.cmp:
    mov     al, [rsi]
    cmp     al, [rdi]
    jne     .num
    test    al, al
    jz      dump_batch
    inc     rsi
    inc     rdi
    jmp     .cmp
.num:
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
    jns     .inited
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_initfl]
    call    xe_puts
    mov     rdi, rbx
    call    xe_putu
    lea     rdi, [msg_errno]
    call    xe_puts
    mov     eax, [g_xe + XE_LAST_ERR]
    neg     eax
    mov     edi, eax
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
    mov     edi, 1
    jmp     exit

.inited:
    call    print_info

    ; ---- kernel into a sysmem BO (GPU reads it through the instruction base)
    mov     edi, 0x10000
    mov     esi, XA_SYS
    call    xe_alloc
    test    rax, rax
    js      alloc_fail
    mov     [code_va], rax
    mov     rdi, rax
    lea     rsi, [hello_kernel]
    mov     ecx, hello_kernel_end - hello_kernel
    rep     movsb

    ; ---------------------------------------------------------------- M1 ---
    lea     rdi, [msg_m1]
    call    xe_puts
    mov     edi, M1_N * 4
    mov     esi, XA_SYS
    call    xe_alloc
    test    rax, rax
    js      alloc_fail
    mov     r12, rax
    mov     rdi, r12                        ; poison
    mov     ecx, M1_N
    mov     eax, 0xDEADBEEF
    rep     stosd
    mov     edx, M1_N / SIMD
    call    run
    mov     rdi, r12
    mov     ecx, M1_N
    call    check
    test    eax, eax
    jnz     fail_exit
    lea     rdi, [msg_pass1]
    call    xe_puts
    mov     edi, [r12 + 4 * (M1_N - 1)]
    call    xe_puthex
    lea     rdi, [msg_nl]
    call    xe_puts

    ; ---------------------------------------------------------------- M2 ---
    cmp     qword [g_xe + XE_VRAM_VISIBLE], 0
    je      .novram
    lea     rdi, [msg_m2]
    call    xe_puts
    mov     edi, M2_N * 4
    mov     esi, XA_VRAM
    call    xe_alloc
    test    rax, rax
    js      alloc_fail
    mov     r12, rax
    mov     rdi, r12
    mov     ecx, M2_N
    mov     eax, 0xDEADBEEF
    rep     stosd
    mov     edx, M2_N / SIMD
    call    run
    mov     rdi, r12
    mov     ecx, M2_N
    call    check
    test    eax, eax
    jnz     fail_exit
    lea     rdi, [msg_pass2]
    call    xe_puts
    mov     edi, [r12 + 4 * (M2_N - 1)]
    call    xe_puthex
    lea     rdi, [msg_nl]
    call    xe_puts
    xor     edi, edi
    jmp     exit
.novram:
    lea     rdi, [msg_novram]
    call    xe_puts
    xor     edi, edi
    jmp     exit

; run(r12 = out VA, edx = thread groups): dispatch + wait, exits on error
run:
    push    rdx
    mov     [inline], r12                   ; r1.0:uq = out pointer
    pop     rdx
    mov     rdi, [code_va]
    lea     rsi, [inline]
    mov     ecx, SIMD
    call    xe_dispatch
    test    rax, rax
    js      .execfl
    mov     edi, WAIT_MS
    call    xe_wait
    test    rax, rax
    js      .tmo
    ret
.execfl:
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_execfl]
    jmp     .die
.tmo:
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_tmo]
.die:
    call    xe_puts
    mov     rdi, rbx
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
    mov     edi, 1
    jmp     exit

; check(rdi = buffer, ecx = n) -> eax = 0 | 1 (prints the first mismatch)
check:
    xor     esi, esi
.l: cmp     esi, ecx
    jae     .ok
    lea     eax, [rsi + rsi * 2 + ADD_CONST]
    cmp     [rdi + rsi * 4], eax
    jne     .bad
    inc     esi
    jmp     .l
.ok:
    xor     eax, eax
    ret
.bad:
    push    rax                             ; want
    push    qword [rdi + rsi * 4]           ; got
    push    rsi
    lea     rdi, [msg_fail]
    call    xe_puts
    pop     rdi
    call    xe_putu
    lea     rdi, [msg_got]
    call    xe_puts
    pop     rdi
    mov     edi, edi
    call    xe_puthex
    lea     rdi, [msg_want]
    call    xe_puts
    pop     rdi
    mov     edi, edi
    call    xe_puthex
    lea     rdi, [msg_nl]
    call    xe_puts
    mov     eax, 1
    ret

print_info:
    lea     rdi, [msg_init1]
    call    xe_puts
    mov     edi, [g_xe + XE_MINOR]
    call    xe_putu
    lea     rdi, [msg_init2]
    call    xe_puts
    mov     edi, [g_xe + XE_DEVID]
    call    xe_puthex
    lea     rdi, [msg_init3]
    call    xe_puts
    mov     edi, [g_xe + XE_REVID]
    call    xe_putu
    lea     rdi, [msg_init4]
    call    xe_puts
    mov     edi, [g_xe + XE_DSS]
    call    xe_putu
    lea     rdi, [msg_init5]
    call    xe_puts
    mov     edi, [g_xe + XE_EU_PER_DSS]
    call    xe_putu
    lea     rdi, [msg_init6]
    call    xe_puts
    mov     edi, [g_xe + XE_MAX_THREADS]
    call    xe_putu
    lea     rdi, [msg_init7]
    call    xe_puts
    mov     rdi, [g_xe + XE_VRAM_BYTES]
    shr     rdi, 20
    call    xe_putu
    lea     rdi, [msg_init8]
    call    xe_puts
    mov     rdi, [g_xe + XE_VRAM_VISIBLE]
    shr     rdi, 20
    call    xe_putu
    lea     rdi, [msg_init9]
    call    xe_puts
    mov     edi, [g_xe + XE_ENG_CLASS]
    call    xe_putu
    lea     rdi, [msg_nl]
    jmp     xe_puts

alloc_fail:
    neg     rax
    mov     rbx, rax
    lea     rdi, [msg_allocfl]
    call    xe_puts
    mov     rdi, rbx
    call    xe_putu
    lea     rdi, [msg_nl]
    call    xe_puts
fail_exit:
    mov     edi, 1
exit:
    mov     eax, SYS_exit_group
    syscall

; --dump-batch: M1's batch for fixed addresses, raw bytes on stdout
dump_batch:
    mov     rax, DUMP_OUT_VA
    mov     [inline], rax
    lea     rdi, [dumpbuf]
    mov     rsi, DUMP_KERNEL_VA
    lea     rdx, [inline]
    mov     ecx, M1_N / SIMD
    mov     r8d, SIMD
    mov     r9d, DUMP_THREADS
    call    xe_build_batch
    mov     edx, eax
    mov     eax, SYS_write
    mov     edi, 1
    lea     rsi, [dumpbuf]
    syscall
    xor     edi, edi
    jmp     exit
