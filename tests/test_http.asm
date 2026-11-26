; -----------------------------------------------------------------------------
; test_http.asm — offline URL/response parser tests + optional live test.
; Live test runs only when env PG_LIVE_NET is set.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern buf_init
extern buf_free
extern buf_append
extern http_url_split
extern http_hdr_lookup
extern http_find_hdr_end
extern http_parse_response
extern http_decode_chunked
extern http_request
extern getenv
extern sock_tcp_connect
extern sock_close
extern tls_global_init
extern tls_connect
extern tls_close

section .data
; complete Content-Length response
resp_cl:
    db "HTTP/1.1 200 OK", 13, 10
    db "Content-Type: application/json", 13, 10
    db "Content-Length: 5", 13, 10
    db "Connection: keep-alive", 13, 10
    db 13, 10
    db "hello"
resp_cl_len equ $ - resp_cl

; complete chunked response
resp_chunked:
    db "HTTP/1.1 201 Created", 13, 10
    db "Transfer-Encoding: chunked", 13, 10
    db 13, 10
    db "4", 13, 10, "Wiki", 13, 10
    db "5", 13, 10, "pedia", 13, 10
    db "0", 13, 10, 13, 10
resp_chunked_len equ $ - resp_chunked

; header case-insensitivity + OWS trimming response
resp_ows:
    db "HTTP/1.1 204 No Content", 13, 10
    db "X-CuStOm-HeAdEr:   spaced value   ", 13, 10
    db 13, 10
resp_ows_len equ $ - resp_ows

url1: db "https://discord.com/api/v10/gateway", 0
url2: db "wss://gateway.discord.gg/?v=10&encoding=json", 0
url3: db "http://example.com", 0
url4: db "https://host.name:8443/x/y?z=1", 0
url_bad: db "ftp://nope.example", 0

n_cl:      db "content-length", 0
n_custom:  db "x-custom-header", 0
n_missing: db "x-not-there", 0

u1_host: db "discord.com", 0
u1_path: db "/api/v10/gateway", 0
u2_host: db "gateway.discord.gg", 0
u2_path: db "/?v=10&encoding=json", 0
u3_host: db "example.com", 0
u3_path: db "/", 0
u4_host: db "host.name", 0
u4_path: db "/x/y?z=1", 0

exp_wiki: db "Wikipedia", 0
exp_hello: db "hello", 0
exp_spaced: db "spaced value", 0

live_env:  db "PG_LIVE_NET", 0
h_discord: db "discord.com", 0
p_443:     db "443", 0
req_path:  db "/api/v10/gateway", 0

section .bss
alignb 16
hbuf:   resq 4                   ; buf_t host
pbuf:   resq 4                   ; buf_t path
rbuf:   resq 4                   ; buf_t response body
g_status:  resd 1
g_bodyoff: resq 1
g_bodylen: resq 1
g_mode:    resd 1
g_valoff:  resq 1
g_vallen:  resq 1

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

    ; ---- url split ----
    lea     rdi, [hbuf]
    call    buf_init
    lea     rdi, [pbuf]
    call    buf_init

    lea     rdi, [url1]
    lea     rsi, [hbuf]
    lea     rdx, [pbuf]
    call    http_url_split
    CHECK_U64 rax, 443, "url1 port"
    lea     rdi, [hbuf]
    lea     rsi, [u1_host]
    call    buf_expect
    CHECK_TRUE rax, "url1 host"
    lea     rdi, [pbuf]
    lea     rsi, [u1_path]
    call    buf_expect
    CHECK_TRUE rax, "url1 path"

    lea     rdi, [hbuf]
    call    buf_init
    lea     rdi, [pbuf]
    call    buf_init
    lea     rdi, [url2]
    lea     rsi, [hbuf]
    lea     rdx, [pbuf]
    call    http_url_split
    CHECK_U64 rax, 443, "url2 port"
    lea     rdi, [hbuf]
    lea     rsi, [u2_host]
    call    buf_expect
    CHECK_TRUE rax, "url2 host"
    lea     rdi, [pbuf]
    lea     rsi, [u2_path]
    call    buf_expect
    CHECK_TRUE rax, "url2 path"

    lea     rdi, [hbuf]
    call    buf_init
    lea     rdi, [pbuf]
    call    buf_init
    lea     rdi, [url3]
    lea     rsi, [hbuf]
    lea     rdx, [pbuf]
    call    http_url_split
    CHECK_U64 rax, 80, "url3 port"
    lea     rdi, [hbuf]
    lea     rsi, [u3_host]
    call    buf_expect
    CHECK_TRUE rax, "url3 host"
    lea     rdi, [pbuf]
    lea     rsi, [u3_path]
    call    buf_expect
    CHECK_TRUE rax, "url3 path"

    lea     rdi, [hbuf]
    call    buf_init
    lea     rdi, [pbuf]
    call    buf_init
    lea     rdi, [url4]
    lea     rsi, [hbuf]
    lea     rdx, [pbuf]
    call    http_url_split
    CHECK_U64 rax, 8443, "url4 port"
    lea     rdi, [hbuf]
    lea     rsi, [u4_host]
    call    buf_expect
    CHECK_TRUE rax, "url4 host"
    lea     rdi, [pbuf]
    lea     rsi, [u4_path]
    call    buf_expect
    CHECK_TRUE rax, "url4 path"

    lea     rdi, [hbuf]
    call    buf_init
    lea     rdi, [pbuf]
    call    buf_init
    lea     rdi, [url_bad]
    lea     rsi, [hbuf]
    lea     rdx, [pbuf]
    call    http_url_split
    CHECK_U64 rax, -1, "bad scheme rejected"

    ; ---- hdr lookup ----
    lea     rdi, [resp_cl]
    mov     rsi, resp_cl_len
    call    http_find_hdr_end
    mov     rbx, rax                    ; hdr_end
    CHECK_U64 rax, 90, "cl hdr end"     ; computed below if mismatch
    lea     rdi, [resp_cl]
    mov     rsi, rbx
    lea     rdx, [n_cl]
    lea     rcx, [g_valoff]
    lea     r8, [g_vallen]
    call    http_hdr_lookup
    CHECK_U64 rax, 1, "cl hdr found"
    mov     rax, [g_vallen]
    CHECK_U64 rax, 1, "cl value len"
    lea     rdi, [resp_cl]
    add     rdi, [g_valoff]
    movzx   eax, byte [rdi]
    CHECK_U64 rax, '5', "cl value digit"

    lea     rdi, [resp_cl]
    mov     rsi, rbx
    lea     rdx, [n_missing]
    lea     rcx, [g_valoff]
    lea     r8, [g_vallen]
    call    http_hdr_lookup
    CHECK_U64 rax, 0, "missing hdr not found"

    lea     rdi, [resp_ows]
    mov     rsi, resp_ows_len
    call    http_find_hdr_end
    mov     rbx, rax
    lea     rdi, [resp_ows]
    mov     rsi, rbx
    lea     rdx, [n_custom]
    lea     rcx, [g_valoff]
    lea     r8, [g_vallen]
    call    http_hdr_lookup
    CHECK_U64 rax, 1, "ci hdr found"
    mov     rax, [g_vallen]
    CHECK_U64 rax, 12, "ows trimmed len"
    lea     rdi, [resp_ows]
    add     rdi, [g_valoff]
    lea     rsi, [exp_spaced]
    mov     rdx, 12
    call    span_eq
    CHECK_TRUE rax, "ows header value"

    ; ---- parse: CL complete ----
    lea     rdi, [resp_cl]
    mov     rsi, resp_cl_len
    lea     rdx, [g_status]
    lea     rcx, [g_bodyoff]
    lea     r8, [g_bodylen]
    lea     r9, [g_mode]
    call    http_parse_response
    mov     r12, rax
    CHECK_U64 r12, resp_cl_len, "cl total"
    mov     eax, [g_status]
    CHECK_U64 rax, 200, "cl status"
    mov     eax, [g_mode]
    CHECK_U64 rax, HTTP_MODE_CL, "cl mode"
    mov     rax, [g_bodylen]
    CHECK_U64 rax, 5, "cl body len"
    lea     rdi, [resp_cl]
    add     rdi, [g_bodyoff]
    lea     rsi, [exp_hello]
    mov     rdx, 5
    call    span_eq
    CHECK_TRUE rax, "cl body bytes"

    ; ---- parse: CL truncated ----
    lea     rdi, [resp_cl]
    mov     rsi, resp_cl_len - 2
    lea     rdx, [g_status]
    lea     rcx, [g_bodyoff]
    lea     r8, [g_bodylen]
    lea     r9, [g_mode]
    call    http_parse_response
    CHECK_U64 rax, -2, "cl truncated incomplete"

    ; ---- parse: chunked complete ----
    lea     rdi, [resp_chunked]
    mov     rsi, resp_chunked_len
    lea     rdx, [g_status]
    lea     rcx, [g_bodyoff]
    lea     r8, [g_bodylen]
    lea     r9, [g_mode]
    call    http_parse_response
    CHECK_U64 rax, resp_chunked_len, "chunked total"
    mov     eax, [g_status]
    CHECK_U64 rax, 201, "chunked status"
    mov     eax, [g_mode]
    CHECK_U64 rax, HTTP_MODE_CHUNKED, "chunked mode"

    ; ---- chunked decode ----
    lea     rdi, [rbuf]
    call    buf_init
    lea     rdi, [resp_chunked]
    mov     rsi, resp_chunked_len
    mov     rdx, [g_bodyoff]
    lea     rcx, [rbuf]
    call    http_decode_chunked
    CHECK_U64 rax, 0, "chunked decode ok"
    lea     rdi, [rbuf]
    lea     rsi, [exp_wiki]
    call    buf_expect
    CHECK_TRUE rax, "chunked body"

    ; ---- chunked truncated ----
    lea     rdi, [resp_chunked]
    mov     rsi, resp_chunked_len - 3
    lea     rdx, [g_status]
    lea     rcx, [g_bodyoff]
    lea     r8, [g_bodylen]
    lea     r9, [g_mode]
    call    http_parse_response
    CHECK_U64 rax, -2, "chunked truncated incomplete"

    ; ---- headers not complete ----
    lea     rdi, [resp_cl]
    mov     rsi, 10
    lea     rdx, [g_status]
    lea     rcx, [g_bodyoff]
    lea     r8, [g_bodylen]
    lea     r9, [g_mode]
    call    http_parse_response
    CHECK_U64 rax, -2, "partial headers incomplete"

    ; ---- optional live test ----
    lea     rdi, [live_env]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .live_skip
    call    .live
    jmp     .live_done
.live:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    call    tls_global_init
    test    eax, eax
    jnz     .l_fail
    lea     rdi, [h_discord]
    lea     rsi, [p_443]
    mov     rdx, 10000
    call    sock_tcp_connect
    cmp     rax, 0
    jl      .l_fail
    mov     rbx, rax                 ; fd
    mov     rdi, rbx
    lea     rsi, [h_discord]
    call    tls_connect
    test    rax, rax
    jz      .l_fail_close
    mov     r12, rax                 ; tls
    lea     rdi, [rbuf]
    call    buf_init
    mov     rdi, r12
    lea     rsi, [m_get]
    lea     rdx, [req_path]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    ; stack args: body_len, resp, hdr_out(0), timeout (body is in r9)
    push    15000
    push    0
    lea     rax, [rbuf]
    push    rax
    push    0
    call    http_request
    add     rsp, 32
    cmp     rax, 200
    jne     .l_fail_tls
    ; body is JSON containing the gateway URL
    mov     rax, [rbuf + 8]
    cmp     rax, 20
    jb      .l_fail_tls
    mov     rcx, [rbuf]
    movzx   eax, word [rcx]
    cmp     eax, 0x227B              ; '{"'
    jne     .l_fail_tls
    mov     rdi, r12
    call    tls_close
    mov     rdi, rbx
    call    sock_close
    xor     eax, eax
    jmp     .l_out
.l_fail_tls:
    mov     rdi, r12
    call    tls_close
.l_fail_close:
    mov     rdi, rbx
    call    sock_close
.l_fail:
    mov     rdi, m_live
    call    test_fail
.l_out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
.live_skip:
.live_done:

    ; ---- done ----
    lea     rdi, [hbuf]
    call    buf_free
    lea     rdi, [pbuf]
    call    buf_free
    lea     rdi, [rbuf]
    call    buf_free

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

; i64 buf_expect(buf_t* b, const char* s) -> 1 equal / 0 differ
buf_expect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    ; strlen(s)
    xor     r13, r13
.slen:
    cmp     byte [r12 + r13], 0
    je      .slen_done
    inc     r13
    jmp     .slen
.slen_done:
    mov     rax, [rbx + buf_t.len]
    cmp     rax, r13
    jne     .ne
    mov     rax, [rbx + buf_t.data]
    test    rax, rax
    jz      .ne
    xor     rcx, rcx
.cmp:
    cmp     rcx, r13
    jae     .eq
    movzx   edx, byte [rax + rcx]
    movzx   r8d, byte [r12 + rcx]
    cmp     dl, r8b
    jne     .ne
    inc     rcx
    jmp     .cmp
.eq:
    mov     eax, 1
    jmp     .out
.ne:
    xor     eax, eax
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i64 span_eq(const u8* a, const char* b, u64 n) -> 1 if a[0..n) == b[0..n)
; and b[n] == 0 (b is a NUL-terminated string of exactly n chars).
span_eq:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    xor     rcx, rcx
.cmp:
    cmp     rcx, r13
    jae     .lenok
    movzx   edx, byte [rbx + rcx]
    movzx   r8d, byte [r12 + rcx]
    cmp     dl, r8b
    jne     .ne
    inc     rcx
    jmp     .cmp
.lenok:
    cmp     byte [r12 + r13], 0
    jne     .ne
    mov     eax, 1
    jmp     .out
.ne:
    xor     eax, eax
.out:
    add     rsp, 8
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
m_get:     db "GET", 0
m_live:    db "live gateway request", 0
ok_msg:    db "test_http: all checks passed", 10
ok_len:    equ $ - ok_msg
