; -----------------------------------------------------------------------------
; playback.asm — Opus encoder wrapper used by the player thread.
;
;   i64 oe_create(u32 sample_rate rdi, u32 channels rsi, i32 bitrate_bps edx)
;         -> OpusEncoder* or 0
;   i64 oe_encode(enc rdi, const s16* pcm rsi, u64 frames rdx,
;                 u8* out rcx, u64 cap r8)      -> bytes or -1
;   void oe_set_bitrate(enc rdi, i32 bps esi)
;   void oe_destroy(enc rdi)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern opus_encoder_create
extern opus_encoder_ctl
extern opus_encode
extern opus_encoder_destroy
extern pg_log

%define OPUS_APPLICATION_AUDIO  2049
%define OPUS_SET_BITRATE        4002

section .rodata
m_mod:  db "opus", 0
e_enc:  db "opus encode failed (%d frames)", 0

section .text

; i64 oe_create(rate edi, ch esi, bitrate edx)     (K=2, sub 16)
global oe_create
oe_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     r12d, edx               ; bitrate
    ; opus_encoder_create(Fs rdi, channels rsi, app rdx, err rcx)
    lea     rcx, [rsp]              ; &err
    mov     dword [rsp], 0
    mov     edx, OPUS_APPLICATION_AUDIO
    call    opus_encoder_create
    test    rax, rax
    jz      .out
    mov     rbx, rax
    ; ctl SET_BITRATE
    mov     rdi, rbx
    mov     esi, OPUS_SET_BITRATE
    mov     edx, r12d
    call    opus_encoder_ctl
    mov     rax, rbx
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i64 oe_encode(enc rdi, pcm rsi, frames rdx, out rcx, cap r8)  (K=2, sub 8... K=2 needs S%16==0)
global oe_encode
oe_encode:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdx                ; frames
    call    opus_encode
    cmp     rax, 0
    jg      .ok
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_enc]
    mov     rcx, rbx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .out
.ok:
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

global oe_set_bitrate
oe_set_bitrate:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    mov     edx, esi
    mov     esi, OPUS_SET_BITRATE
    call    opus_encoder_ctl
    add     rsp, 16
    pop     rbp
    ret

global oe_destroy
oe_destroy:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    opus_encoder_destroy
    add     rsp, 16
    pop     rbp
    ret
