; -----------------------------------------------------------------------------
; encryption.asm — Discord voice packet encryption (mode
; aead_xchacha20_poly1305_rtpsize) and RTP header handling.
;
; Wire format (per Discord voice docs):
;   packet = RTP_header(12) || ciphertext+tag || counter_be32
;   nonce  = 24 bytes: [counter_be32][20 x 0]
;   AAD    = RTP header
;   key    = 32-byte secret_key from SESSION_DESCRIPTION
;
;   u64 rtp_header_build(u8* out12, u32 ssrc, u16 seq, u32 ts, u8 pt)
;   u64 voice_nonce_build(u8* nonce24, u64 counter)
;   i64 voice_encrypt(u8* out, const u8* key32, u64 counter,
;                     const u8* hdr, u64 hdr_len,
;                     const u8* pt, u64 pt_len)   -> packet len / -1
;   i64 voice_decrypt(u8* pt_out, const u8* key32,
;                     const u8* packet, u64 packet_len) -> pt len / -1
;
; libsodium:
;   encrypt(c rdi, clen_p rsi, m rdx, mlen rcx, ad r8, adlen r9,
;           nsec [rsp], npub [rsp+8], k [rsp+16])
;   decrypt(m rdi, mlen_p rsi, nsec rdx, c rcx, clen r8, ad r9,
;           adlen [rsp], npub [rsp+8], k [rsp+16])
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern crypto_aead_xchacha20poly1305_ietf_encrypt
extern crypto_aead_xchacha20poly1305_ietf_decrypt

%define RTP_HDR_LEN     12
%define TAG_LEN         16
%define CTR_LEN         4
%define NONCE_LEN       24

section .text

; -----------------------------------------------------------------------------
; u64 rtp_header_build(out rdi, ssrc esi, seq dx, ts ecx, pt r8d)
;   NOTE: `seq` arrives in dx (16-bit).
; -----------------------------------------------------------------------------
global rtp_header_build
rtp_header_build:
    push    rbp
    mov     rbp, rsp
    mov     byte [rdi], 0x80            ; V=2, no padding, no extension
    mov     [rdi + 1], r8b              ; payload type
    mov     [rdi + 2], dh               ; seq high byte
    mov     [rdi + 3], dl               ; seq low byte
    mov     eax, ecx
    bswap   eax
    mov     [rdi + 4], eax              ; timestamp BE
    mov     eax, esi
    bswap   eax
    mov     [rdi + 8], eax              ; ssrc BE
    mov     eax, RTP_HDR_LEN
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 voice_nonce_build(nonce24 rdi, counter rsi)
; -----------------------------------------------------------------------------
global voice_nonce_build
voice_nonce_build:
    push    rbp
    mov     rbp, rsp
    mov     eax, esi
    bswap   eax                         ; counter BE32
    mov     [rdi], eax
    mov     qword [rdi + 4], 0
    mov     qword [rdi + 12], 0
    mov     qword [rdi + 20], 0
    mov     rax, NONCE_LEN
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 voice_encrypt(out rdi, key rsi, counter rdx, hdr rcx, hdr_len r8,
;                   pt r9, pt_len [rbp+16])
; Frame (sub 88): [rsp] out, [rsp+8] key, [rsp+16] counter, [rsp+24] hdr,
;   [rsp+32] hdr_len, [rsp+40] pt, [rsp+48] pt_len, [rsp+56] clen,
;   [rsp+64..87] nonce24.
; K=2, sub 88 -> rsp == 8 mod 16 at body; 3 arg pushes (24) -> 0 at call.
; -----------------------------------------------------------------------------
global voice_encrypt
voice_encrypt:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 96
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], r8
    mov     [rsp + 40], r9
    mov     rax, [rbp + 16]
    mov     [rsp + 48], rax
    ; copy header into out
    mov     rdi, [rsp]
    mov     rsi, [rsp + 24]
    xor     rcx, rcx
    mov     rdx, [rsp + 32]
.hcopy:
    cmp     rcx, rdx
    jae     .hdone
    movzx   eax, byte [rsi + rcx]
    mov     [rdi + rcx], al
    inc     rcx
    jmp     .hcopy
.hdone:
    ; nonce24 at [rsp+64]
    lea     rdi, [rsp + 64]
    mov     rsi, [rsp + 16]
    call    voice_nonce_build
    ; ---- register args for encrypt ----
    mov     rdi, [rsp]
    add     rdi, [rsp + 32]             ; c = out + hdr_len
    lea     rsi, [rsp + 56]             ; clen_p (address stays valid)
    mov     rdx, [rsp + 40]             ; m
    mov     rcx, [rsp + 48]             ; mlen
    mov     r8, [rsp + 24]              ; ad
    mov     r9, [rsp + 32]              ; adlen
    ; ---- stack args (reverse): k, npub, nsec ----
    push    0                           ; alignment pad (4 pushes -> 16B)
    push    qword [rsp + 16]            ; k (pad shifted frame by +8)
    lea     rax, [rsp + 64 + 16]        ; npub = nonce (two pushes done)
    push    rax
    push    0                           ; nsec
    call    crypto_aead_xchacha20poly1305_ietf_encrypt wrt ..plt
    add     rsp, 32
    test    eax, eax
    jnz     .fail
    ; append counter BE32 after ciphertext
    mov     rdi, [rsp]
    add     rdi, [rsp + 32]
    add     rdi, [rsp + 56]             ; clen
    mov     eax, [rsp + 16]
    bswap   eax
    mov     [rdi], eax
    ; total = hdr_len + clen + 4
    mov     rax, [rsp + 32]
    add     rax, [rsp + 56]
    add     rax, CTR_LEN
    jmp     .out
.fail:
    mov     rax, -1
.out:
    add     rsp, 96
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 voice_decrypt(pt_out rdi, key rsi, packet rdx, packet_len rcx)
; Frame (sub 88): [rsp] pt_out, [rsp+8] key, [rsp+16] packet, [rsp+24] plen,
;   [rsp+32] mlen, [rsp+40..63] nonce24.  Prologue leaves rsp ≡ 0 mod 16;
;   the 4 pushes (incl. alignment pad) keep the sodium call 16-aligned.
; -----------------------------------------------------------------------------
global voice_decrypt
voice_decrypt:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 88
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    ; need at least hdr + tag + ctr
    cmp     rcx, RTP_HDR_LEN + TAG_LEN + CTR_LEN
    jb      .fail
    ; nonce = counter (last 4 bytes of packet, already BE) + 20 zeros
    lea     rdi, [rsp + 40]
    mov     rsi, [rsp + 16]
    add     rsi, [rsp + 24]
    sub     rsi, CTR_LEN
    mov     eax, [rsi]
    mov     [rdi], eax
    mov     qword [rdi + 4], 0
    mov     qword [rdi + 12], 0
    mov     qword [rdi + 20], 0
    ; ---- register args for decrypt ----
    mov     rdi, [rsp]                  ; m
    lea     rsi, [rsp + 32]             ; mlen_p
    xor     edx, edx                    ; nsec = NULL
    mov     rcx, [rsp + 16]
    add     rcx, RTP_HDR_LEN            ; c
    mov     r8, [rsp + 24]
    sub     r8, RTP_HDR_LEN + CTR_LEN   ; clen
    mov     r9, [rsp + 16]              ; ad = packet
    ; ---- stack args (reverse): k, npub, adlen ----
    push    0                           ; alignment pad (4 pushes -> 16B)
    push    qword [rsp + 16]            ; k (pad shifted frame by +8)
    lea     rax, [rsp + 40 + 16]        ; npub (nonce, two pushes done)
    push    rax
    push    RTP_HDR_LEN                 ; adlen
    call    crypto_aead_xchacha20poly1305_ietf_decrypt wrt ..plt
    add     rsp, 32
    test    eax, eax
    jnz     .fail
    mov     rax, [rsp + 32]             ; mlen
    jmp     .out
.fail:
    mov     rax, -1
.out:
    add     rsp, 88
    pop     rbx
    pop     rbp
    ret
