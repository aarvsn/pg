; -----------------------------------------------------------------------------
; test_opus.asm — libopus ABI smoke test (encoder/decoder roundtrip).
; The same calling patterns are used by voice/playback.asm.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern opus_encoder_create
extern opus_encoder_ctl
extern opus_encode
extern opus_encoder_destroy
extern opus_decoder_create
extern opus_decode
extern opus_decoder_destroy
extern pg_malloc
extern test_check_str
extern exit

%define OPUS_APPLICATION_AUDIO   2049
%define OPUS_SET_BITRATE         4002
%define OPUS_AUTO                -1000

section .rodata
okmsg:  db "test_opus: all checks passed", 0
nl:     db 10
m_enc:  db "opus_encoder_create failed", 0
m_dec:  db "opus_decoder_create failed", 0
m_encf: db "opus_encode failed", 0
m_decf: db "opus_decode failed", 0
m_silence: db "silence encoded to 0 bytes", 0
m_frames: db "decoded frame count wrong", 0

section .bss
enc:    resq 1
dec:    resq 1
pcm_in: resq 1                  ; 960*2 s16
pcm_out:resq 1                  ; 960*2 s16
cdata:  resq 1                  ; 4000 bytes
err:    resd 1
nbytes: resq 1
nframes: resq 1

section .text
global main
main:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24

    ; ---- buffers ----
    mov     rdi, 960 * 4
    call    pg_malloc
    mov     [pcm_in], rax
    mov     rdi, 960 * 4
    call    pg_malloc
    mov     [pcm_out], rax
    mov     rdi, 4000
    call    pg_malloc
    mov     [cdata], rax
    ; silence input
    mov     rdi, [pcm_in]
    xor     rax, rax
    mov     ecx, 960 * 2
.z:
    mov     [rdi], ax
    add     rdi, 2
    dec     ecx
    jnz     .z

    ; ---- encoder ----
    mov     edi, 48000
    mov     esi, 2
    mov     edx, OPUS_APPLICATION_AUDIO
    lea     rcx, [err]
    call    opus_encoder_create
    test    rax, rax
    jnz     .enc_ok
    lea     rdi, [m_enc]
    call    test_fail
.enc_ok:
    mov     [enc], rax
    ; set bitrate 128k: opus_encoder_ctl(enc, OPUS_SET_BITRATE, 128000)
    mov     rdi, rax
    mov     esi, OPUS_SET_BITRATE
    mov     edx, 128000
    call    opus_encoder_ctl
    ; encode 960 frames (20 ms)
    mov     rdi, [enc]
    mov     rsi, [pcm_in]
    mov     edx, 960
    mov     rcx, [cdata]
    mov     r8d, 4000
    call    opus_encode
    cmp     rax, 0
    jg      .encf_ok
    lea     rdi, [m_encf]
    call    test_fail
.encf_ok:
    mov     [nbytes], rax
    cmp     rax, 0
    jne     .nb_ok
    lea     rdi, [m_silence]
    call    test_fail
.nb_ok:

    ; ---- decoder ----
    mov     edi, 48000
    mov     esi, 2
    lea     rdx, [err]
    call    opus_decoder_create
    test    rax, rax
    jnz     .dec_ok
    lea     rdi, [m_dec]
    call    test_fail
.dec_ok:
    mov     [dec], rax
    mov     rdi, rax
    mov     rsi, [cdata]
    mov     rdx, [nbytes]
    mov     rcx, [pcm_out]
    mov     r8d, 960 * 2
    xor     r9d, r9d                ; decode_fec = 0
    call    opus_decode
    cmp     rax, 0
    jge     .decf_ok
    lea     rdi, [m_decf]
    call    test_fail
.decf_ok:
    mov     [nframes], rax
    CHECK_U64 rax, 960, "decoded 960 frames"

    ; ---- teardown ----
    mov     rdi, [enc]
    call    opus_encoder_destroy
    mov     rdi, [dec]
    call    opus_decoder_destroy

    lea     rdi, [okmsg]
    xor     esi, esi
    xor     edx, edx
    call    print_line
    xor     edi, edi
    call    exit wrt ..plt

print_line:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    xor     rdx, rdx
.pl:
    cmp     byte [rbx + rdx], 0
    je      .pd
    inc     rdx
    jmp     .pl
.pd:
    mov     rax, 1
    mov     rsi, rbx
    mov     rdi, 1
    syscall
    mov     rax, 1
    lea     rsi, [nl]
    mov     rdi, 1
    mov     rdx, 1
    syscall
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
