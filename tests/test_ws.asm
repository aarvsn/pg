; -----------------------------------------------------------------------------
; test_ws.asm — WebSocket frame codec tests (offline, RFC 6455 vectors).
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern buf_init
extern buf_free
extern buf_append
extern ws_accept_expected
extern ws_apply_mask
extern ws_frame_encode
extern ws_frame_decode
extern pg_malloc
extern pg_free

section .data
rfc_key:  db "dGhlIHNhbXBsZSBub25jZQ==", 0
rfc_exp:  db "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", 0

mask4a:   db 0x11, 0x22, 0x33, 0x44
hello:    db "Hello", 0
hello_len equ 5

section .bss
alignb 16
fbuf:      resq 4                 ; frame buf_t
mask_out:  resb 8
d_op:      resd 1
d_fin:     resd 1
d_hdr:     resq 1
d_pl:      resq 1
d_masked:  resd 1
bigbuf:    resq 1                 ; 70000-byte runtime buffer
expected28: resb 32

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

    ; ---- RFC 6455 accept vector ----
    lea     rdi, [rfc_key]
    lea     rsi, [expected28]
    call    ws_accept_expected
    test    eax, eax
    jz      .acc_ok
    mov     rdi, m_acc
    call    test_fail
.acc_ok:
    lea     rdi, [expected28]
    lea     rsi, [rfc_exp]
    call    local_strcmp
    test    eax, eax
    jz      .acc_ok2
    mov     rdi, m_acc2
    call    test_fail
.acc_ok2:

    ; ---- small frame roundtrip ----
    lea     rdi, [fbuf]
    call    buf_init
    lea     rdi, [fbuf]
    mov     esi, WS_OP_TEXT
    lea     rdx, [hello]
    mov     ecx, hello_len
    lea     r8, [mask4a]
    call    ws_frame_encode
    ; header: b0, b1(mask|5), mask4 = 6 bytes; +5 payload = 11
    CHECK_U64 rax, 11, "small frame bytes"

    lea     rdi, [fbuf]
    mov     rax, [fbuf]
    mov     rdi, rax
    mov     rsi, [fbuf + 8]
    lea     rdx, [d_op]
    lea     rcx, [d_fin]
    lea     r8, [d_hdr]
    lea     r9, [d_pl]
    lea     rax, [d_masked]
    push    rax
    lea     rax, [mask_out]
    push    rax
    call    ws_frame_decode
    add     rsp, 16
    test    rax, rax
    jnz     .dec_fail
    jmp     .dec_ok
.dec_fail:
    mov     rdi, m_dec
    call    test_fail
.dec_ok:
    mov     eax, [d_op]
    CHECK_U64 rax, WS_OP_TEXT, "small op"
    mov     eax, [d_fin]
    CHECK_U64 rax, 1, "small fin"
    mov     eax, [d_masked]
    CHECK_U64 rax, 1, "small masked"
    mov     rax, [d_hdr]
    CHECK_U64 rax, 6, "small hdr"
    mov     rax, [d_pl]
    CHECK_U64 rax, 5, "small pl"
    ; unmask payload and compare
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    mov     rdi, rax
    mov     rsi, [d_pl]
    lea     rdx, [mask_out]
    call    ws_apply_mask
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    mov     byte [rax + 5], 0
    mov     rdi, rax
    lea     rsi, [hello]
    call    local_strcmp
    test    eax, eax
    jz      .small_ok
    mov     rdi, m_small
    call    test_fail
.small_ok:
    lea     rdi, [fbuf]
    call    buf_free

    ; ---- 16-bit extended length (126 bytes) ----
    ; allocate 126 bytes filled with 'x'
    mov     rdi, 126
    call    pg_malloc
    mov     rbx, rax
    xor     rcx, rcx
    mov     al, 'x'
.fill126:
    cmp     rcx, 126
    jae     .fill126_done
    mov     [rbx + rcx], al
    inc     rcx
    jmp     .fill126
.fill126_done:
    lea     rdi, [fbuf]
    call    buf_init
    lea     rdi, [fbuf]
    mov     esi, WS_OP_BINARY
    mov     rdx, rbx
    mov     ecx, 126
    lea     r8, [mask4a]
    call    ws_frame_encode
    CHECK_U64 rax, 134, "ext16 frame bytes"
    mov     rax, [fbuf]
    mov     rdi, rax
    mov     rsi, [fbuf + 8]
    lea     rdx, [d_op]
    lea     rcx, [d_fin]
    lea     r8, [d_hdr]
    lea     r9, [d_pl]
    lea     rax, [d_masked]
    push    rax
    lea     rax, [mask_out]
    push    rax
    call    ws_frame_decode
    add     rsp, 16
    test    rax, rax
    jnz     .dec16_fail
    jmp     .dec16_ok
.dec16_fail:
    mov     rdi, m_dec
    call    test_fail
.dec16_ok:
    mov     eax, [d_op]
    CHECK_U64 rax, WS_OP_BINARY, "ext16 op"
    mov     rax, [d_hdr]
    CHECK_U64 rax, 8, "ext16 hdr"
    mov     rax, [d_pl]
    CHECK_U64 rax, 126, "ext16 pl"
    ; first byte unmasked == 'x'
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    mov     rdi, rax
    mov     rsi, 126
    lea     rdx, [mask_out]
    call    ws_apply_mask
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    movzx   ecx, byte [rax]
    CHECK_U64 rcx, 'x', "ext16 first byte"
    lea     rdi, [fbuf]
    call    buf_free
    mov     rdi, rbx
    call    pg_free

    ; ---- 64-bit extended length (70000 bytes) ----
    mov     rdi, 70000
    call    pg_malloc
    mov     rbx, rax
    test    rbx, rbx
    jnz     .big_ok
    mov     rdi, m_oom
    call    test_fail
.big_ok:
    mov     rcx, 0
    mov     al, 'z'
.fill70:
    cmp     rcx, 70000
    jae     .fill70_done
    mov     [rbx + rcx], al
    inc     rcx
    jmp     .fill70
.fill70_done:
    lea     rdi, [fbuf]
    call    buf_init
    lea     rdi, [fbuf]
    mov     esi, WS_OP_BINARY
    mov     rdx, rbx
    mov     ecx, 70000
    lea     r8, [mask4a]
    call    ws_frame_encode
    CHECK_U64 rax, 70014, "ext64 frame bytes"
    mov     rax, [fbuf]
    mov     rdi, rax
    mov     rsi, [fbuf + 8]
    lea     rdx, [d_op]
    lea     rcx, [d_fin]
    lea     r8, [d_hdr]
    lea     r9, [d_pl]
    lea     rax, [d_masked]
    push    rax
    lea     rax, [mask_out]
    push    rax
    call    ws_frame_decode
    add     rsp, 16
    test    rax, rax
    jnz     .dec64_fail
    jmp     .dec64_ok
.dec64_fail:
    mov     rdi, m_dec
    call    test_fail
.dec64_ok:
    mov     rax, [d_hdr]
    CHECK_U64 rax, 14, "ext64 hdr"
    mov     rax, [d_pl]
    CHECK_U64 rax, 70000, "ext64 pl"
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    mov     rdi, rax
    mov     rsi, 70000
    lea     rdx, [mask_out]
    call    ws_apply_mask
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    movzx   ecx, byte [rax]
    CHECK_U64 rcx, 'z', "ext64 first byte"
    mov     rax, [fbuf]
    add     rax, [d_hdr]
    movzx   ecx, byte [rax + 69999]
    CHECK_U64 rcx, 'z', "ext64 last byte"
    lea     rdi, [fbuf]
    call    buf_free
    mov     rdi, rbx
    call    pg_free

    ; ---- decode: truncated header ----
    lea     rdi, [hdr10]
    mov     esi, 1
    lea     rdx, [d_op]
    lea     rcx, [d_fin]
    lea     r8, [d_hdr]
    lea     r9, [d_pl]
    lea     rax, [d_masked]
    push    rax
    lea     rax, [mask_out]
    push    rax
    call    ws_frame_decode
    add     rsp, 16
    CHECK_U64 rax, -2, "truncated hdr incomplete"

    ; ---- decode: oversize rejected ----
    lea     rdi, [hdr_oversize]
    mov     rsi, 10
    lea     rdx, [d_op]
    lea     rcx, [d_fin]
    lea     r8, [d_hdr]
    lea     r9, [d_pl]
    lea     rax, [d_masked]
    push    rax
    lea     rax, [mask_out]
    push    rax
    call    ws_frame_decode
    add     rsp, 16
    CHECK_U64 rax, -1, "oversize rejected"

    ; ---- done ----
    mov     rax, 1
    mov     edi, 1
    lea     rsi, [ok_msg]
    mov     rdx, ok_len
    syscall
    xor     eax, eax
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

local_strcmp:
.loop:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, cl
    jne     .diff
    test    al, al
    jz      .eq
    inc     rdi
    inc     rsi
    jmp     .loop
.eq:
    xor     eax, eax
    ret
.diff:
    sub     eax, ecx
    ret

section .rodata
; ext64 frame header for a huge length (0x0100000002FFFFFF > 64MB cap)
hdr10:        db 0x82, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02
hdr_oversize: db 0x82, 0xFF, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00
m_acc:   db "accept vector rc", 0
m_acc2:  db "accept vector value", 0
m_dec:   db "frame decode rc", 0
m_small: db "small frame payload", 0
m_oom:   db "alloc failed", 0
ok_msg:  db "test_ws: all checks passed", 10
ok_len:  equ $ - ok_msg
