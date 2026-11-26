; -----------------------------------------------------------------------------
; ws.asm — WebSocket client (RFC 6455) over TLS.
;
; Pure frame codec (unit-testable offline):
;   u64 ws_frame_encode(buf_t* out, u8 op, const void* payload, u64 len,
;                       const u8* mask4)          -> bytes appended
;   i64 ws_frame_decode(const u8* buf, u64 len, u8* op, i32* fin,
;                       u64* hdr_len, u64* pl_len, u8* mask4, i32* masked)
;         0 = header complete (hdr_len INCLUDES the 4 mask bytes when
;             masked; mask4 copied only when those bytes are present)
;        -1 malformed / -2 need more header bytes.
;         Payload completeness is the caller's check: len >= hdr_len+pl_len.
;   void ws_apply_mask(u8* data, u64 len, const u8* mask4)
;   i32 ws_accept_expected(const char* key_b64, char* out28)
;
; I/O:
;   i32 ws_handshake(tls_conn* t, const char* host, const char* path,
;                    u64 timeout_ms)               -> 0 / -1
;   i64 ws_send_frame(tls_conn* t, u8 op, const void* p, u64 len,
;                     u64 timeout_ms)              -> 0 / -1
;   i64 ws_recv_frame(tls_conn* t, u8* op_out, buf_t* payload,
;                     i64 timeout_ms)
;         0 data frame / 1 peer closed / -1 error / -2 timeout
;   void ws_close(tls_conn* t)
;
; internal ws_read_exact(buf rdi, want rsi, tls rdx, deadline rcx)
;   -> 0 ok / -1 eof / -2 timeout
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern SHA1
extern pg_strlen
extern pg_b64_encode
extern pg_log
extern pg_now_ms
extern buf_init
extern buf_free
extern buf_append
extern buf_append_ch
extern buf_printf
extern buf_append_str
extern tls_write_d
extern tls_read_d
extern http_hdr_lookup
extern http_find_hdr_end

%define SYS_getrandom    318

%define WS_LEN16_CODE    126
%define WS_LEN64_CODE    127

section .rodata
m_mod:       db "ws", 0
ws_guid:     db "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"   ; 36 chars, no NUL
WS_GUID_LEN  equ 36
n_accept:    db "sec-websocket-accept", 0
h_get:       db `GET %s HTTP/1.1`, 13, 10, 0
h_host:      db `Host: %s`, 13, 10, 0
h_upgrade:   db `Upgrade: websocket`, 13, 10, `Connection: Upgrade`, 13, 10, 0
h_key:       db `Sec-WebSocket-Key: %s`, 13, 10, 0
h_version:   db `Sec-WebSocket-Version: 13`, 13, 10, 13, 10, 0
e_random:    db "getrandom failed", 0
e_send:      db "handshake send failed", 0
e_resp:      db "handshake read failed", 0
e_status:    db "unexpected handshake status (want 101)", 0
e_accept:    db "Sec-WebSocket-Accept mismatch", 0
e_hdr_size:  db "handshake response too large", 0
e_frame:     db "frame error at recv", 0
e_oversize:  db "frame exceeds %u bytes", 0

section .text

; -----------------------------------------------------------------------------
; internal: rdi = buf, rsi = count — fill with OS randomness. 0 / -1.
; -----------------------------------------------------------------------------
ws_random:
    ; (rdi=buf, rsi=len) already matches getrandom(rdi, rsi, rdx=flags)
    xor     edx, edx
    mov     eax, SYS_getrandom
    syscall
    cmp     rax, rsi
    jne     .fail
    xor     eax, eax
    ret
.fail:
    mov     eax, -1
    ret

; -----------------------------------------------------------------------------
; void ws_apply_mask(u8* data, u64 len, const u8* mask4)
; -----------------------------------------------------------------------------
global ws_apply_mask
ws_apply_mask:
    xor     rcx, rcx
.loop:
    cmp     rcx, rsi
    jae     .done
    mov     rax, rcx
    and     rax, 3
    movzx   r8d, byte [rdx + rax]
    xor     byte [rdi + rcx], r8b
    inc     rcx
    jmp     .loop
.done:
    ret

; -----------------------------------------------------------------------------
; u64 ws_frame_encode(buf_t* out, u8 op, const void* payload, u64 len,
;                     const u8* mask4)
; Frame: [rsp] payload, [rsp+8] len, [rsp+16] mask4.
; 4 pushes + sub 24: 8+32+24 = 64 → 0 mod 16 ✓.
; -----------------------------------------------------------------------------
global ws_frame_encode
ws_frame_encode:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                 ; out
    mov     r12, rdx                 ; payload
    mov     r13, rcx                 ; len
    mov     r14, r8                  ; mask4
    movzx   eax, sil
    mov     [rsp], rax               ; op
    mov     r15, [rbx + buf_t.len]   ; start len
    ; b0 = FIN | op
    mov     rdi, rbx
    mov     rsi, 0x80
    or      rsi, [rsp]
    call    buf_append_ch
    ; length field
    cmp     r13, WS_LEN16_CODE
    jae     .len16
    mov     rdi, rbx
    mov     rsi, 0x80
    or      rsi, r13
    call    buf_append_ch
    jmp     .mask
.len16:
    cmp     r13, 65536
    jae     .len64
    mov     rdi, rbx
    mov     esi, 0x80 | WS_LEN16_CODE
    call    buf_append_ch
    mov     rdi, rbx
    mov     rax, r13
    shr     rax, 8
    mov     esi, eax
    call    buf_append_ch
    mov     rdi, rbx
    mov     esi, r13d
    call    buf_append_ch
    jmp     .mask
.len64:
    mov     rdi, rbx
    mov     esi, 0x80 | WS_LEN64_CODE
    call    buf_append_ch
    mov     qword [rsp + 8], 64       ; bit shift + 8 (first sub -> 56)
.d64:
    mov     rcx, [rsp + 8]
    sub     rcx, 8                    ; shift 56, 48, ..., 0
    mov     [rsp + 8], rcx
    mov     rdi, rbx
    mov     rsi, r13
    shr     rsi, cl
    call    buf_append_ch
    cmp     qword [rsp + 8], 0
    jne     .d64
.mask:
    mov     qword [rsp + 8], 0       ; mask byte index (stack: rcx is volatile)
.mloop:
    mov     rcx, [rsp + 8]
    cmp     rcx, 4
    jae     .payload
    mov     rdi, rbx
    movzx   esi, byte [r14 + rcx]
    call    buf_append_ch
    inc     qword [rsp + 8]
    jmp     .mloop
.payload:
    test    r13, r13
    jz      .done
    ; remember header size (bytes appended so far for this frame)
    mov     rax, [rbx + buf_t.len]
    sub     rax, r15
    mov     [rsp + 16], rax
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    call    buf_append
    ; unmask ONLY the payload region (skip the header)
    mov     rdi, [rbx + buf_t.data]
    add     rdi, r15
    add     rdi, [rsp + 16]
    mov     rsi, r13
    mov     rdx, r14
    call    ws_apply_mask
.done:
    mov     rax, [rbx + buf_t.len]
    sub     rax, r15
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 ws_frame_decode(const u8* buf, u64 len, u8* op, i32* fin,
;                     u64* hdr_len, u64* pl_len, u8* mask4, i32* masked)
;   rdi buf, rsi len, rdx op*, rcx fin*, r8 hdr_len*, r9 pl_len*,
;   [rbp+16] mask4*, [rbp+24] masked*
;   0 header complete / -1 malformed / -2 need more header bytes.
;   No calls — pure register work.
; -----------------------------------------------------------------------------
global ws_frame_decode
ws_frame_decode:
    push    rbp
    mov     rbp, rsp
    push    rbx
    ; rdi buf, rsi len, rdx op*, rcx fin*, r8 hdr_len*, r9 pl_len*,
    ; [rbp+16] mask4*, [rbp+24] masked*.  No calls — pure register work.
    mov     r10, rdi                 ; buf
    mov     r11, rsi                 ; len
    cmp     r11, 2
    jb      .more
    ; fin + op
    movzx   eax, byte [r10]
    mov     ebx, eax
    and     ebx, 0x80
    shr     ebx, 7
    mov     [rcx], ebx               ; fin
    and     eax, 0x0F
    mov     [rdx], al                ; op
    ; mask flag + len7
    movzx   eax, byte [r10 + 1]
    mov     ebx, eax
    and     ebx, 0x80
    shr     ebx, 7                   ; masked flag value
    mov     rdx, [rbp + 24]          ; masked*
    mov     [rdx], ebx
    and     eax, 0x7F
    cmp     eax, WS_LEN16_CODE
    je      .ext16
    cmp     eax, WS_LEN64_CODE
    je      .ext64
    mov     [r9], rax                ; pl_len
    mov     rbx, 2                   ; base hdr
    jmp     .have_base
.ext16:
    cmp     r11, 4
    jb      .more
    movzx   eax, byte [r10 + 2]
    shl     eax, 8
    movzx   ecx, byte [r10 + 3]
    or      eax, ecx
    mov     [r9], rax
    mov     rbx, 4
    jmp     .have_base
.ext64:
    cmp     r11, 10
    jb      .more
    xor     rax, rax
    lea     rdx, [r10 + 2]
    mov     rcx, 8
.e64:
    shl     rax, 8
    movzx   rsi, byte [rdx]
    or      rax, rsi
    inc     rdx
    dec     rcx
    jnz     .e64
    mov     [r9], rax
    mov     rbx, 10
.have_base:
    ; rbx = base hdr size; check payload cap
    mov     rax, [r9]
    cmp     rax, WS_MAX_PAYLOAD
    ja      .malformed
    ; hdr_len includes mask when present
    mov     rdx, [rbp + 24]          ; masked*
    cmp     dword [rdx], 0
    je      .no_mask
    ; mask bytes must be present to copy
    lea     rax, [rbx + 4]
    cmp     r11, rax
    jb      .more
    lea     rcx, [r10 + rbx]
    mov     rdx, [rbp + 16]          ; mask4*
    mov     al, [rcx]
    mov     [rdx], al
    mov     al, [rcx + 1]
    mov     [rdx + 1], al
    mov     al, [rcx + 2]
    mov     [rdx + 2], al
    mov     al, [rcx + 3]
    mov     [rdx + 3], al
    add     rbx, 4
.no_mask:
    mov     [r8], rbx                ; hdr_len
    xor     eax, eax
    jmp     .out
.more:
    mov     rax, -2
    jmp     .out
.malformed:
    mov     rax, -1
.out:
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 ws_accept_expected(const char* key_b64, char* out28)
; Frame: [rsp+0..59] sha1 input, [rsp+64..83] sha (20), [rsp+84] key,
;        [rsp+92] out.
; 3 pushes + sub 104 → 8+24+104 = 136 → 8 mod 16 → sub 104 ≡ 8 → 0 ✓.
; -----------------------------------------------------------------------------
global ws_accept_expected
ws_accept_expected:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 104
    mov     [rsp + 84], rdi
    mov     [rsp + 92], rsi
    mov     rdi, [rsp + 84]
    call    pg_strlen
    mov     rbx, rax
    mov     rdi, rsp
    mov     rsi, [rsp + 84]
    mov     rcx, rbx
    xor     eax, eax
.kc:
    test    rcx, rcx
    jz      .kc_done
    mov     al, [rsi]
    mov     [rdi], al
    inc     rsi
    inc     rdi
    dec     rcx
    jmp     .kc
.kc_done:
    lea     rdi, [rsp + rbx]
    lea     rsi, [ws_guid]
    mov     ecx, WS_GUID_LEN
.gc:
    mov     al, [rsi]
    mov     [rdi], al
    inc     rsi
    inc     rdi
    dec     ecx
    jnz     .gc
    mov     rdi, rsp
    lea     rsi, [rbx + WS_GUID_LEN]
    lea     rdx, [rsp + 64]
    call    SHA1 wrt ..plt
    lea     rdi, [rsp + 64]
    mov     esi, 20
    mov     rdx, [rsp + 92]
    call    pg_b64_encode
    mov     rcx, [rsp + 92]
    mov     byte [rcx + 28], 0
    xor     eax, eax
    add     rsp, 104
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: read exactly rsi bytes into rdi from tls rdx, deadline rcx.
;   0 ok / -1 eof / -2 timeout / -1 error
; Frame: [rsp] got.  3 pushes + sub 32 → 8+24+32=64 ✓ 0 mod 16.
; -----------------------------------------------------------------------------
ws_read_exact:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     rbx, rdi                 ; buf
    mov     r12, rsi                 ; want
    mov     r13, rdx                 ; tls
    mov     [rsp + 16], rcx          ; deadline
    mov     qword [rsp], 0
.loop:
    mov     rax, [rsp]
    cmp     rax, r12
    jae     .done
    mov     rdi, r13
    lea     rsi, [rbx + rax]
    mov     rdx, r12
    sub     rdx, rax
    mov     rcx, [rsp + 16]
    call    tls_read_d
    cmp     rax, 0
    jg      .adv
    je      .eof
    mov     rbx, rax                 ; -1 / -2
    jmp     .out_r
.adv:
    add     [rsp], rax
    jmp     .loop
.done:
    xor     eax, eax
    jmp     .out
.eof:
    mov     rax, -1
    jmp     .out
.out_r:
    mov     rax, rbx
    jmp     .out
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 ws_handshake(tls_conn* t, const char* host, const char* path,
;                  u64 timeout_ms)   [timeout in rcx]
; Frame: [rsp+0..15] key16, [rsp+16..47] key64, [rsp+48..79] req buf_t,
;        [rsp+80..111] expected, [rsp+112] deadline, [rsp+120..4215] read buf,
;        [rsp+4216] have, [rsp+4224] val_off, [rsp+4232] val_len.
; 4 pushes + sub 4240 → 8+32+4240 = 4280; entry8 → rbp0 → 4p → 8;
; 4240 mod 16 = 0 → 8-0 = 8. BAD. sub 4248 (mod 16 = 8) → 0 ✓.
; Frame 4248.
; -----------------------------------------------------------------------------
global ws_handshake
ws_handshake:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 4240
    mov     rbx, rdi                 ; t
    mov     r12, rsi                 ; host
    mov     r13, rdx                 ; path
    mov     r14, rcx                 ; timeout
    call    pg_now_ms
    add     rax, r14
    mov     [rsp + 112], rax
    ; key material
    lea     rdi, [rsp]
    mov     esi, 16
    call    ws_random
    test    eax, eax
    js      .fail_random
    lea     rdi, [rsp]
    mov     esi, 16
    lea     rdx, [rsp + 16]
    call    pg_b64_encode
    lea     rcx, [rsp + 16]
    mov     byte [rcx + rax], 0
    ; request
    lea     rdi, [rsp + 48]
    call    buf_init
    lea     rdi, [rsp + 48]
    lea     rsi, [h_get]
    mov     rdx, r13
    call    buf_printf
    lea     rdi, [rsp + 48]
    lea     rsi, [h_host]
    mov     rdx, r12
    call    buf_printf
    lea     rdi, [rsp + 48]
    lea     rsi, [h_upgrade]
    call    buf_append_str
    lea     rdi, [rsp + 48]
    lea     rsi, [h_key]
    lea     rdx, [rsp + 16]
    call    buf_printf
    lea     rdi, [rsp + 48]
    lea     rsi, [h_version]
    call    buf_append_str
    mov     rdi, rbx
    mov     rsi, [rsp + 48]
    mov     rdx, [rsp + 56]
    mov     rcx, [rsp + 112]
    call    tls_write_d
    cmp     rax, 0
    jl      .fail_send
    ; read headers
    mov     qword [rsp + 4216], 0
.rdloop:
    mov     rax, [rsp + 4216]
    cmp     rax, 4096
    jae     .fail_hdr_size
    mov     rdi, rbx
    lea     rsi, [rsp + 120]
    add     rsi, [rsp + 4216]
    mov     rdx, 4096
    sub     rdx, [rsp + 4216]
    mov     rcx, [rsp + 112]
    call    tls_read_d
    cmp     rax, 0
    jg      .rgot
    jmp     .fail_resp
.rgot:
    add     [rsp + 4216], rax
    lea     rdi, [rsp + 120]
    mov     rsi, [rsp + 4216]
    call    http_find_hdr_end
    cmp     rax, 0
    jl      .rdloop
    mov     r14, rax                 ; hdr_end
    ; status 101
    lea     rax, [rsp + 120]
    cmp     byte [rax + 9], '1'
    jne     .fail_status
    cmp     byte [rax + 10], '0'
    jne     .fail_status
    cmp     byte [rax + 11], '1'
    jne     .fail_status
    ; accept header
    lea     rdi, [rsp + 120]
    mov     rsi, r14
    lea     rdx, [n_accept]
    lea     rcx, [rsp + 4224]
    lea     r8, [rsp + 4232]
    call    http_hdr_lookup
    test    eax, eax
    jz      .fail_accept
    lea     rdi, [rsp + 16]
    lea     rsi, [rsp + 80]
    call    ws_accept_expected
    lea     rdi, [rsp + 120]
    add     rdi, [rsp + 4224]
    lea     rsi, [rsp + 80]
    mov     ecx, 28
.acmp:
    movzx   eax, byte [rdi]
    movzx   edx, byte [rsi]
    cmp     al, dl
    jne     .fail_accept
    inc     rdi
    inc     rsi
    dec     ecx
    jnz     .acmp
    lea     rdi, [rsp + 48]
    call    buf_free
    xor     eax, eax
    jmp     .out
.fail_random:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_random]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_send:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_send]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_resp:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_resp]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_status:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_status]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_accept:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_accept]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_hdr_size:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_hdr_size]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail:
    lea     rdi, [rsp + 48]
    call    buf_free
    mov     eax, -1
.out:
    add     rsp, 4240
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 ws_send_frame(tls_conn* t, u8 op, const void* payload, u64 len,
;                   u64 timeout_ms)   [timeout at rbp+16]
; Frame: [rsp+0..31] frame buf_t, [rsp+32..35] mask, [rsp+40] deadline.
; 5 pushes + sub 48: 8+40+48 = 96 → 0 ✓.
; -----------------------------------------------------------------------------
global ws_send_frame
ws_send_frame:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56
    mov     rbx, rdi                 ; t
    mov     r12d, esi                ; op
    mov     r13, rdx                 ; payload
    mov     r14, rcx                 ; len
    call    pg_now_ms
    mov     rcx, [rbp + 16]
    add     rax, rcx
    mov     [rsp + 40], rax
    lea     rdi, [rsp + 32]
    mov     esi, 4
    call    ws_random
    test    eax, eax
    js      .fail
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp]
    mov     esi, r12d
    mov     rdx, r13
    mov     rcx, r14
    lea     r8, [rsp + 32]
    call    ws_frame_encode
    mov     rdi, rbx
    mov     rsi, [rsp]
    mov     rdx, [rsp + 8]
    mov     rcx, [rsp + 40]
    call    tls_write_d
    cmp     rax, 0
    jl      .fail
    lea     rdi, [rsp]
    call    buf_free
    xor     eax, eax
    jmp     .out
.fail:
    lea     rdi, [rsp]
    call    buf_free
    mov     rax, -1
.out:
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 ws_recv_frame(tls_conn* t, u8* op_out, buf_t* payload, i64 timeout_ms)
; Frame: [rsp+0..15] hdr (grows to 14: 10 + 4 mask), [rsp+16..23] mask4,
;        [rsp+24] remaining, [rsp+32..16511] scratch (16384),
;        [rsp+16512] deadline, [rsp+16520] op, [rsp+16524] fin,
;        [rsp+16528] pl_len, [rsp+16536] hdr_len, [rsp+16544] masked,
;        [rsp+16552] before_len, [rsp+16560] have.
; 5 pushes + sub 16568: 8+40+16568 = 16616; entry8→rbp0→5p→8;
; 16568 mod 16 = 8 → 0 ✓.
; -----------------------------------------------------------------------------
global ws_recv_frame
ws_recv_frame:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 16568
    mov     rbx, rdi                 ; t
    mov     r12, rsi                 ; op_out
    mov     r13, rdx                 ; payload buf
    call    pg_now_ms
    mov     rcx, [rbp + 16]
    add     rax, rcx
    mov     [rsp + 16512], rax
    mov     r15d, -1                 ; first_op
.frameloop:
    ; --- read 2 header bytes
    lea     rdi, [rsp]
    mov     esi, 2
    mov     rdx, rbx
    mov     rcx, [rsp + 16512]
    call    ws_read_exact
    test    eax, eax
    jnz     .io_fail
    mov     qword [rsp + 16560], 2
    ; extended length?
    movzx   eax, byte [rsp + 1]
    and     eax, 0x7F
    cmp     eax, WS_LEN16_CODE
    je      .need_ext16
    cmp     eax, WS_LEN64_CODE
    je      .need_ext64
    jmp     .mask_phase
.need_ext16:
    lea     rdi, [rsp + 2]
    mov     esi, 2
    mov     rdx, rbx
    mov     rcx, [rsp + 16512]
    call    ws_read_exact
    test    eax, eax
    jnz     .io_fail
    mov     qword [rsp + 16560], 4
    jmp     .mask_phase
.need_ext64:
    lea     rdi, [rsp + 2]
    mov     esi, 8
    mov     rdx, rbx
    mov     rcx, [rsp + 16512]
    call    ws_read_exact
    test    eax, eax
    jnz     .io_fail
    mov     qword [rsp + 16560], 10
.mask_phase:
    ; masked?
    movzx   eax, byte [rsp + 1]
    test    eax, 0x80
    jz      .decode_hdr
    ; read 4 mask bytes contiguously
    mov     rax, [rsp + 16560]
    lea     rdi, [rsp]
    add     rdi, rax
    mov     esi, 4
    mov     rdx, rbx
    mov     rcx, [rsp + 16512]
    call    ws_read_exact
    test    eax, eax
    jnz     .io_fail
    add     qword [rsp + 16560], 4
.decode_hdr:
    ; copy mask bytes (if any) to mask4 slot
    movzx   eax, byte [rsp + 1]
    test    eax, 0x80
    jz      .no_mask_cpy
    mov     rax, [rsp + 16560]
    sub     rax, 4
    lea     rsi, [rsp]
    add     rsi, rax
    lea     rdi, [rsp + 16]
    mov     ecx, 4
.mcp:
    movzx   eax, byte [rsi]
    mov     [rdi], al
    inc     rsi
    inc     rdi
    dec     ecx
    jnz     .mcp
.no_mask_cpy:
    lea     rdi, [rsp]
    mov     rsi, [rsp + 16560]
    lea     rdx, [rsp + 16520]
    lea     rcx, [rsp + 16524]
    lea     r8, [rsp + 16536]
    lea     r9, [rsp + 16528]
    lea     rax, [rsp + 16]
    push    rax
    lea     rax, [rsp + 16544 + 8]
    push    rax
    call    ws_frame_decode
    add     rsp, 16
    cmp     rax, 0
    jne     .bad_frame
    mov     r14, [rsp + 16528]       ; pl_len
    cmp     r14, WS_MAX_PAYLOAD
    ja      .fail_oversize
    mov     rax, [r13 + buf_t.len]
    mov     [rsp + 16552], rax       ; before_len
    ; read payload
    mov     [rsp + 24], r14          ; remaining
.plloop:
    cmp     qword [rsp + 24], 0
    je      .pl_done
    mov     rax, [rsp + 24]
    cmp     rax, 16384
    jbe     .chunk_ok
    mov     eax, 16384
.chunk_ok:
    mov     rdi, rbx
    lea     rsi, [rsp + 32]
    mov     rdx, rax
    mov     rcx, [rsp + 16512]
    call    tls_read_d
    cmp     rax, 0
    jg      .pl_got
    jmp     .io_fail_rax
.pl_got:
    sub     [rsp + 24], rax
    mov     rdi, r13
    lea     rsi, [rsp + 32]
    mov     rdx, rax
    call    buf_append
    jmp     .plloop
.pl_done:
    cmp     dword [rsp + 16544], 0
    je      .not_masked
    mov     rdi, [r13 + buf_t.data]
    add     rdi, [rsp + 16552]
    mov     rsi, r14
    lea     rdx, [rsp + 16]
    call    ws_apply_mask
.not_masked:
    movzx   eax, byte [rsp + 16520]
    and     eax, 0x0F
    cmp     eax, WS_OP_PING
    je      .ping
    cmp     eax, WS_OP_PONG
    je      .pong
    cmp     eax, WS_OP_CLOSE
    je      .close
    cmp     eax, WS_OP_TEXT
    je      .data_ok
    cmp     eax, WS_OP_BINARY
    je      .data_ok
    cmp     eax, WS_OP_CONT
    je      .cont_ok
    jmp     .bad_frame
.data_ok:
    mov     r15d, eax
    jmp     .fin_check
.cont_ok:
    cmp     r15d, -1
    je      .bad_frame
.fin_check:
    cmp     dword [rsp + 16524], 0
    je      .frameloop
    mov     [r12], r15b
    xor     eax, eax
    jmp     .out
.ping:
    cmp     r14, 125
    ja      .bad_frame
    mov     rdi, rbx
    mov     esi, WS_OP_PONG
    mov     rdx, [r13 + buf_t.data]
    add     rdx, [rsp + 16552]
    mov     rcx, r14
    mov     r8d, 5000
    call    ws_send_frame
    mov     rax, [rsp + 16552]
    mov     [r13 + buf_t.len], rax
    jmp     .frameloop
.pong:
    mov     rax, [rsp + 16552]
    mov     [r13 + buf_t.len], rax
    jmp     .frameloop
.close:
    ; echo the close frame back, then expose the close payload
    ; (code + reason) to the caller: len = payload offset + payload size
    mov     rdi, rbx
    mov     esi, WS_OP_CLOSE
    mov     rdx, [r13 + buf_t.data]
    add     rdx, [rsp + 16552]
    mov     rcx, r14
    mov     r8d, 5000
    call    ws_send_frame
    mov     rax, [rsp + 16552]
    add     rax, r14
    mov     [r13 + buf_t.len], rax
    mov     eax, 1
    jmp     .out
.bad_frame:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_frame]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .out
.fail_oversize:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_oversize]
    mov     rcx, WS_MAX_PAYLOAD
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .out
.io_fail_rax:
    mov     dword [rsp + 16544], eax
    jmp     .io_fail_code
.io_fail:
    mov     dword [rsp + 16544], -1
.io_fail_code:
    mov     eax, [rsp + 16544]
    jmp     .out
.out:
    add     rsp, 16568
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void ws_close(tls_conn* t)
; -----------------------------------------------------------------------------
global ws_close
ws_close:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    mov     esi, WS_OP_CLOSE
    xor     edx, edx
    xor     ecx, ecx
    mov     r8d, 5000
    call    ws_send_frame
    add     rsp, 16
    pop     rbp
    ret
