; -----------------------------------------------------------------------------
; test_rtp.asm — RTP header + voice AEAD encryption tests.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern rtp_header_build
extern voice_nonce_build
extern voice_encrypt
extern voice_decrypt
extern exit

section .rodata
key32:  times 32 db 0x42
plain:  db "hello opus data!"        ; 15 bytes
PLAIN_LEN equ $ - plain

okmsg: db "test_rtp: all checks passed", 0
nl:    db 10

section .bss
hdr:    resb 16
nonce:  resb 32
pkt:    resb 128
pkt2:   resb 128
pt_out: resb 128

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

    ; ---- RTP header layout ----
    lea     rdi, [hdr]
    mov     esi, 0x11223344           ; ssrc
    mov     dx, 0xABCD                ; seq
    mov     ecx, 0x55667788           ; ts
    mov     r8d, 0x78                 ; pt
    call    rtp_header_build
    CHECK_U64 rax, 12, "hdr len 12"
    movzx   rax, byte [hdr]
    CHECK_U64 rax, 0x80, "hdr v=2"
    movzx   rax, byte [hdr + 1]
    CHECK_U64 rax, 0x78, "hdr pt"
    movzx   rax, byte [hdr + 2]
    CHECK_U64 rax, 0xAB, "hdr seq hi"
    movzx   rax, byte [hdr + 3]
    CHECK_U64 rax, 0xCD, "hdr seq lo"
    movzx   rax, byte [hdr + 4]
    CHECK_U64 rax, 0x55, "hdr ts b0"
    movzx   rax, byte [hdr + 8]
    CHECK_U64 rax, 0x11, "hdr ssrc b0"
    movzx   rax, byte [hdr + 11]
    CHECK_U64 rax, 0x44, "hdr ssrc b3"

    ; ---- nonce layout ----
    lea     rdi, [nonce]
    mov     esi, 5
    call    voice_nonce_build
    CHECK_U64 rax, 24, "nonce len 24"
    movzx   rax, byte [nonce]
    CHECK_U64 rax, 0, "nonce b0"
    movzx   rax, byte [nonce + 3]
    CHECK_U64 rax, 5, "nonce counter"
    movzx   rax, byte [nonce + 23]
    CHECK_U64 rax, 0, "nonce tail"

    ; ---- encrypt roundtrip ----
    ; voice_encrypt(pkt, key, 7, hdr, 12, plain, 15)
    lea     rdi, [pkt]
    lea     rsi, [key32]
    mov     edx, 7
    lea     rcx, [hdr]
    mov     r8d, 12
    lea     r9, [plain]
    push    0
    push    PLAIN_LEN
    call    voice_encrypt
    add     rsp, 16
    CHECK_U64 rax, 48, "packet len 48 (12+16+16+4)"
    ; header preserved in packet
    movzx   rax, byte [pkt]
    CHECK_U64 rax, 0x80, "pkt hdr copy"
    movzx   rax, byte [pkt + 11]
    CHECK_U64 rax, 0x44, "pkt hdr copy tail"
    ; counter appended BE
    movzx   rax, byte [pkt + 44]
    CHECK_U64 rax, 0, "ctr hi"
    movzx   rax, byte [pkt + 47]
    CHECK_U64 rax, 7, "ctr lo"

    ; decrypt
    lea     rdi, [pt_out]
    lea     rsi, [key32]
    lea     rdx, [pkt]
    mov     ecx, 48
    call    voice_decrypt
    CHECK_U64 rax, 16, "decrypt len 16"
    ; compare content
    xor     rcx, rcx
.cmploop:
    cmp     rcx, 16
    jae     .cmpok
    movzx   rax, byte [pt_out + rcx]
    movzx   rdx, byte [plain + rcx]
    cmp     al, dl
    jne     .cmpbad
    inc     rcx
    jmp     .cmploop
.cmpbad:
    lea     rdi, [m_roundtrip]
    call    test_fail
.cmpok:

    ; ---- tampered ciphertext must fail ----
    xor     dword [pkt + 12], 0x00010000
    lea     rdi, [pt_out]
    lea     rsi, [key32]
    lea     rdx, [pkt]
    mov     ecx, 48
    call    voice_decrypt
    CHECK_I64 rax, -1, "tamper rejected"
    xor     dword [pkt + 12], 0x00010000

    ; ---- tampered counter must fail ----
    xor     byte [pkt + 46], 0xFF
    lea     rdi, [pt_out]
    lea     rsi, [key32]
    lea     rdx, [pkt]
    mov     ecx, 48
    call    voice_decrypt
    CHECK_I64 rax, -1, "tampered ctr rejected"
    xor     byte [pkt + 46], 0xFF

    ; ---- second packet with counter 8, same plaintext differs ----
    lea     rdi, [pkt2]
    lea     rsi, [key32]
    mov     edx, 8
    lea     rcx, [hdr]
    mov     r8d, 12
    lea     r9, [plain]
    push    0
    push    PLAIN_LEN
    call    voice_encrypt
    add     rsp, 16
    CHECK_U64 rax, 48, "pkt2 len 48"
    movzx   rax, byte [pkt + 12]
    movzx   rdx, byte [pkt2 + 12]
    cmp     al, dl
    je      .diff_bad
    jmp     .diff_ok
.diff_bad:
    lea     rdi, [m_diff]
    call    test_fail
.diff_ok:

    ; ---- undersized packet ----
    lea     rdi, [pt_out]
    lea     rsi, [key32]
    lea     rdx, [pkt]
    mov     ecx, 20
    call    voice_decrypt
    CHECK_I64 rax, -1, "short packet rejected"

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

section .rodata
m_roundtrip: db "decrypt roundtrip mismatch", 0
m_diff:      db "distinct counters must differ", 0
