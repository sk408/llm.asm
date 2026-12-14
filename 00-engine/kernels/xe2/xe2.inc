; xe2.inc - Intel Xe2 (Battlemage BMG-G21, Lunar Lake) command encodings
;
; Field layouts are from Intel's own generated command headers
; (intel/compute-runtime, shared/source/generated/xe2_hpg_core/
; hw_cmds_generated_xe2_hpg_core.inl). `make verify-cmds` rebuilds a batch
; with those headers' setters and compares it byte for byte with
; xe_build_batch's output.

%ifndef XE2_INC
%define XE2_INC

; ---- command headers (DWORD 0, as cmdInit*) --------------------------------
%define PIPE_CONTROL_DW0        0x7A000004      ; 6 dwords
%define STATE_BASE_ADDRESS_DW0  0x61010014      ; 22 dwords
%define CFE_STATE_DW0           0x72000004      ; 6 dwords
%define COMPUTE_WALKER_DW0      0x72080026      ; 40 dwords
%define MI_BATCH_BUFFER_END     0x05000000
%define MI_NOOP                 0x00000000

; ---- PIPE_CONTROL ----------------------------------------------------------
; DWORD 0
%define PC0_DATAPORT_FLUSH      (1 << 9)
%define PC0_UNTYPED_DP_FLUSH    (1 << 11)
; DWORD 1
%define PC1_STATE_CACHE_INV     (1 << 2)
%define PC1_CONST_CACHE_INV     (1 << 3)
%define PC1_FORCE_DEV_COHERENCY (1 << 5)        ; "DcFlushEnable"
%define PC1_TEXTURE_CACHE_INV   (1 << 10)
%define PC1_INSTR_CACHE_INV     (1 << 11)
%define PC1_CS_STALL            (1 << 20)

; ---- STATE_BASE_ADDRESS ----------------------------------------------------
%define SBA_MODIFY              1               ; bit 0 of every base / size field
%define SBA_SIZE_MAX            ((0xFFFFF << 12) | 1)
; MOCS index 0 on Xe2 = "defer to PAT"; VM_BIND's pat_index picks the caching.

; ---- CFE_STATE DWORD 3 -----------------------------------------------------
%define CFE3_MAX_THREADS_SHIFT  16
%define CFE3_OVERDISPATCH_NORMAL (2 << 14)      ; cmdInit default (OverDispatchControl)

; ---- COMPUTE_WALKER --------------------------------------------------------
; DWORD 4
%define CW4_MESSAGE_SIMD_SHIFT  17              ; 1 = SIMT16, 2 = SIMT32
%define CW4_EMIT_INLINE         (1 << 25)       ; 32 B of inline data -> r1
%define CW4_SIMD_SIZE_SHIFT     30              ; 1 = SIMD16, 2 = SIMD32
; DWORD index of embedded structures
%define CW_DW_EXEC_MASK         5
%define CW_DW_TG_X              7
%define CW_DW_TG_Y              8
%define CW_DW_TG_Z              9
%define CW_DW_IDD               19              ; INTERFACE_DESCRIPTOR_DATA, 8 dwords
%define CW_DW_POSTSYNC          27              ; POSTSYNC_DATA, 5 dwords
%define CW_DW_INLINE            32              ; 8 dwords
%define CW_BYTES                160

; INTERFACE_DESCRIPTOR_DATA (relative DWORD index)
%define IDD_DW_KSP              0               ; bits 6..31: offset from Instruction Base
%define IDD_DW_THREADS          5               ; bits 0..9: threads per thread group

; ---- batch layout produced by xe_build_batch -------------------------------
%define BB_OFF_PC0              0
%define BB_OFF_SBA              24
%define BB_OFF_CFE              112
%define BB_OFF_CW               136
%define BB_OFF_PC1              296
%define BB_OFF_END              320
%define BB_BYTES                328             ; BB_END + MI_NOOP pad to 8 B

; ---- Xe2 EU thread payload (no HW local IDs, inline data on) ---------------
;   r0.1:ud  thread group id X       r0.6:ud  id Y       r0.7:ud  id Z
;   r1.0-7   the walker's 32 B of inline data
; A kernel ends with: mov r127 = r0 ; send.gtwy (1) null r127 0x0 0x02000010 {EOT}

%endif
