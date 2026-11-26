; -----------------------------------------------------------------------------
; rest.asm — Discord REST API client with retries and 429 handling.
;
;   rest_client* rest_create(const char* token, const char* base_url)
;   void rest_destroy(rest_client* r)
;   i64 rest_perform(rest, method, path, body, body_len, resp)
;         All 6 args in registers.  Returns HTTP status (>=100) or -1.
;         r->hdrbuf holds the raw response headers after the call.
;         Retries transport errors (reconnect) and 429 (retry_after) up to
;         5 attempts.
;   i64 rest_get(rest, path, resp)
;   i64 rest_post_json(rest, path, body_json, resp)
;   i64 rest_patch_json(rest, path, body_json, resp)
;   i64 rest_delete(rest, path)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strlen
extern pg_log
extern pg_now_ms
extern pg_sleep_ms
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_ch
extern buf_append_str
extern buf_printf
extern http_url_split
extern http_request
extern sock_tcp_connect
extern sock_close
extern tls_global_init
extern tls_connect
extern tls_close
extern json_parse
extern json_obj_get
extern json_get_f64
extern arena_create
extern arena_destroy

%define REST_MAX_ATTEMPTS  5

section .rodata
m_mod:      db "rest", 0
p_443:      db "443", 0
ct_json:    db "application/json", 0
h_auth:     db `Authorization: Bot %s`, 13, 10, 0
j_retry_after: db "retry_after", 0
e_url:      db "bad base url", 0
e_nomem:    db "out of memory", 0
w_429:      db "rate limited on %s, sleeping %d ms", 0
w_disc:     db "transport error, reconnecting", 0
s_callback: db "callback", 0
e_tcp:      db "tcp connect failed to %s", 0
e_tls:      db "tls connect failed", 0
f1000:      dq 1000.0
f05:        dq 0.5

section .text

; -----------------------------------------------------------------------------
; internal: strdup via pg_malloc. rdi = cstr -> rax (owned) or 0.
; -----------------------------------------------------------------------------
dup_cstr:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    test    rbx, rbx
    jz      .null
    mov     rdi, rbx
    call    pg_strlen
    mov     r12, rax
    lea     rdi, [rax + 1]
    call    pg_malloc
    test    rax, rax
    jz      .null
    mov     rdi, rax
    mov     rsi, rbx
    mov     rcx, r12
.cpy:
    movzx   edx, byte [rsi]
    mov     [rdi], dl
    inc     rsi
    inc     rdi
    dec     rcx
    jns     .cpy
    jmp     .out
.null:
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; rest_client* rest_create(const char* token, const char* base_url)
; Frame: [rsp] token, [rsp+8] base, [rsp+16..47] host buf_t,
;        [rsp+48..79] path buf_t, [rsp+80] rest*.
; 4 pushes + sub 88 (K=4 -> S≡0; 88 mod 16 = 8 BAD) -> sub 96.
; -----------------------------------------------------------------------------
global rest_create
rest_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 96
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    lea     rdi, [rsp + 16]
    call    buf_init
    lea     rdi, [rsp + 48]
    call    buf_init
    mov     rdi, [rsp + 8]
    lea     rsi, [rsp + 16]
    lea     rdx, [rsp + 48]
    call    http_url_split
    cmp     rax, 0
    jl      .fail_url
    ; NUL-terminate host and path before dup_cstr
    lea     rdi, [rsp + 16]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rsp + 48]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, REST_CLIENT_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .fail_nomem
    mov     rbx, rax
    mov     rax, [rsp]
    mov     [rbx + rest_client.token], rax
    mov     rdi, [rsp + 16]          ; hostbuf.data
    call    dup_cstr
    test    rax, rax
    jz      .fail_free
    mov     [rbx + rest_client.host], rax
    mov     rdi, [rsp + 48]          ; pathbuf.data
    call    dup_cstr
    test    rax, rax
    jz      .fail_free
    mov     [rbx + rest_client.base], rax
    lea     rdi, [rbx + rest_client.hdrbuf]
    call    buf_init
    lea     rdi, [rbx + rest_client.pathbuf]
    call    buf_init
    lea     rdi, [rbx + rest_client.authbuf]
    call    buf_init
    call    tls_global_init
    lea     rdi, [rsp + 16]
    call    buf_free
    lea     rdi, [rsp + 48]
    call    buf_free
    mov     rax, rbx
    jmp     .out
.fail_url:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_url]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_nomem:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_nomem]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.fail_free:
    mov     rax, [rbx + rest_client.host]
    test    rax, rax
    jz      .ff1
    mov     rdi, rax
    call    pg_free
.ff1:
    mov     rax, [rbx + rest_client.base]
    test    rax, rax
    jz      .ff2
    mov     rdi, rax
    call    pg_free
.ff2:
    mov     rdi, rbx
    call    pg_free
.fail:
    lea     rdi, [rsp + 16]
    call    buf_free
    lea     rdi, [rsp + 48]
    call    buf_free
    xor     eax, eax
.out:
    add     rsp, 96
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void rest_destroy(rest_client* r)
; -----------------------------------------------------------------------------
global rest_destroy
rest_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rax, [rbx + rest_client.t]
    test    rax, rax
    jz      .no_tls
    mov     rdi, rax
    call    tls_close
    mov     qword [rbx + rest_client.t], 0
    mov     rax, [rbx + rest_client.fd]
    test    rax, rax
    jz      .no_tls
    mov     rdi, rax
    call    sock_close
    mov     qword [rbx + rest_client.fd], 0
.no_tls:
    lea     rdi, [rbx + rest_client.hdrbuf]
    call    buf_free
    lea     rdi, [rbx + rest_client.pathbuf]
    call    buf_free
    lea     rdi, [rbx + rest_client.authbuf]
    call    buf_free
    mov     rdi, [rbx + rest_client.host]
    call    pg_free
    mov     rdi, [rbx + rest_client.base]
    call    pg_free
    mov     rdi, rbx
    call    pg_free
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: ensure connected. rdi = rest -> 0 ok / -1.  (K=1, sub 8)
; -----------------------------------------------------------------------------
rest_ensure:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    cmp     qword [rbx + rest_client.t], 0
    jne     .ok
    mov     rdi, [rbx + rest_client.host]
    lea     rsi, [p_443]
    mov     rdx, 10000
    call    sock_tcp_connect
    cmp     rax, 0
    jge     .tcp_ok
    mov     rdi, LOG_DEBUG
    lea     rsi, [m_mod]
    lea     rdx, [e_tcp]
    mov     rcx, [rbx + rest_client.host]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail
.tcp_ok:
    mov     [rbx + rest_client.fd], rax
    mov     rdi, rax
    mov     rsi, [rbx + rest_client.host]
    call    tls_connect
    test    rax, rax
    jnz     .tls_ok
    mov     rdi, LOG_DEBUG
    lea     rsi, [m_mod]
    lea     rdx, [e_tls]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_sock
.tls_ok:
    mov     [rbx + rest_client.t], rax
.ok:
    xor     eax, eax
    jmp     .out
.fail_sock:
    mov     rdi, [rbx + rest_client.fd]
    call    sock_close
    mov     qword [rbx + rest_client.fd], 0
.fail:
    mov     eax, -1
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: drop connection. rdi = rest.  (K=1, sub 8)
; -----------------------------------------------------------------------------
rest_drop:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rax, [rbx + rest_client.t]
    test    rax, rax
    jz      .out
    mov     rdi, rax
    call    tls_close
    mov     qword [rbx + rest_client.t], 0
    mov     rdi, [rbx + rest_client.fd]
    test    rdi, rdi
    jz      .nofd
    call    sock_close
    mov     qword [rbx + rest_client.fd], 0
.nofd:
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: {"retry_after": sec} from resp body -> ms (>=1) or 0.
; rdi = buf_t* resp.  (K=3, sub 8)
; -----------------------------------------------------------------------------
rest_retry_after_ms:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    call    arena_create
    mov     r12, rax
    mov     rsi, [rbx + buf_t.data]
    test    rsi, rsi
    jz      .none
    mov     rdx, [rbx + buf_t.len]
    mov     rdi, r12
    call    json_parse
    test    rax, rax
    jz      .none
    mov     rdi, rax
    lea     rsi, [j_retry_after]
    call    json_obj_get
    test    rax, rax
    jz      .none
    mov     rdi, rax
    call    json_get_f64
    mulsd   xmm0, [rel f1000]
    addsd   xmm0, [rel f05]
    cvttsd2si rax, xmm0
    mov     r13, rax
    mov     rdi, r12
    call    arena_destroy
    test    r13, r13
    jle     .zero
    mov     rax, r13
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
.zero:
    xor     eax, eax
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
.none:
    mov     rdi, r12
    call    arena_destroy
    xor     eax, eax
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 rest_perform(rest rdi, method rsi, path rdx, body rcx, body_len r8,
;                  resp r9)
; Frame: [rsp] rest, [rsp+8] method, [rsp+16] path, [rsp+24] body,
;        [rsp+32] body_len, [rsp+40] resp, [rsp+48] status, [rsp+56] attempts.
; 6 callee-saved pushes (incl. alignment dummy) + sub 64.
; -----------------------------------------------------------------------------
global rest_perform
rest_perform:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp                     ; alignment dummy (6 total)
    sub     rsp, 80
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], r8
    mov     [rsp + 40], r9
    mov     qword [rsp + 64], 0  ; callback path flag
    mov     qword [rsp + 72], 0  ; request-sent stage
    mov     rbx, rdi

    ; Detect paths ending in "callback".
    mov     rdi, [rsp + 16]
    test    rdi, rdi
    jz      .callback_checked
    call    pg_strlen
    cmp     rax, 8
    jb      .callback_checked
    mov     r10, [rsp + 16]
    lea     r10, [r10 + rax - 8]
    lea     rcx, [s_callback]
    mov     r11d, 8
.callback_compare:
    mov     al, [r10]
    cmp     al, [rcx]
    jne     .callback_checked
    inc     r10
    inc     rcx
    dec     r11
    jnz     .callback_compare
    mov     qword [rsp + 64], 1
.callback_checked:
    ; pathbuf = base + path
    lea     rdi, [rbx + rest_client.pathbuf]
    call    buf_reset
    lea     rdi, [rbx + rest_client.pathbuf]
    mov     rsi, [rbx + rest_client.base]
    call    buf_append_str
    lea     rdi, [rbx + rest_client.pathbuf]
    mov     rsi, [rsp + 16]
    call    buf_append_str
    ; NUL-terminate pathbuf because http_request formats it with %s.
    lea     rdi, [rbx + rest_client.pathbuf]
    xor     esi, esi
    call    buf_append_ch
    ; authbuf = "Authorization: Bot <token>\r\n"  (skipped when token == 0)
    lea     rdi, [rbx + rest_client.authbuf]
    call    buf_reset
    cmp     qword [rbx + rest_client.token], 0
    je      .auth_done
    lea     rdi, [rbx + rest_client.authbuf]
    lea     rsi, [h_auth]
    mov     rdx, [rbx + rest_client.token]
    call    buf_printf
    lea     rax, [rbx + rest_client.authbuf]
    xor     esi, esi
    cmp     qword [rbx + rest_client.token], 0
    je      .no_nul
    mov     rsi, [rax + buf_t.len]
.no_nul:
    ; (buf not NUL-terminated: http_request uses header *length*? no —
    ;  it embeds it via %s; terminate for safety)
    mov     rdi, rax
    xor     esi, esi
    call    buf_append_ch
.auth_done:
    mov     qword [rsp + 56], 0
.attempt:
    mov     qword [rsp + 72], 0
    cmp     qword [rsp + 56], REST_MAX_ATTEMPTS
    jae     .give_up
    mov     rdi, rbx
    call    rest_ensure
    test    eax, eax
    jnz     .try_fail
    lea     rdi, [rbx + rest_client.hdrbuf]
    call    buf_reset
    ; http_request args
    mov     rdi, [rbx + rest_client.t]
    mov     rsi, [rsp + 8]
    mov     rdx, [rbx + rest_client.pathbuf + buf_t.data]
    ; extra headers: auth line only when a token exists
    xor     ecx, ecx
    cmp     qword [rbx + rest_client.token], 0
    je      .no_hdr_ptr
    mov     rcx, [rbx + rest_client.authbuf + buf_t.data]
.no_hdr_ptr:
    xor     r8d, r8d
    cmp     qword [rsp + 32], 0
    jz      .no_ct
    lea     r8, [ct_json]
.no_ct:
    mov     r9, [rsp + 24]
    ; stack args (reverse): timeout, hdr_out, resp, body_len
    ; Save original arguments before changing RSP.
    mov     r10, [rsp + 40]         ; resp
    mov     r11, [rsp + 32]         ; body_len
    mov     qword [rsp + 72], 1     ; request may reach Discord
    push    15000                   ; timeout
    lea     rax, [rbx + rest_client.hdrbuf]
    push    rax                     ; hdr_out
    push    r10                     ; resp
    push    r11                     ; body_len
    call    http_request
    add     rsp, 32
    mov     [rsp + 48], rax
    cmp     rax, 0
    jl      .try_fail
    cmp     rax, 429
    je      .rate_limited
    jmp     .out
.rate_limited:
    mov     rdi, [rsp + 40]
    test    rdi, rdi
    jz      .rl_def
    call    rest_retry_after_ms
    test    rax, rax
    jz      .rl_def
    mov     r12, rax
    jmp     .rl_have
.rl_def:
    mov     r12d, 1000
.rl_have:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_429]
    mov     rcx, [rsp + 16]
    mov     r8, r12
    call    pg_log
    mov     rdi, r12
    call    pg_sleep_ms
    inc     qword [rsp + 56]
    jmp     .attempt
.try_fail:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_disc]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rdi, rbx
    call    rest_drop
    ; Do not resend callbacks after an ambiguous HTTP transport failure.
    cmp     qword [rsp + 64], 0
    je      .retry_transport
    cmp     qword [rsp + 72], 0
    jne     .give_up
.retry_transport:
    mov     rdi, 500
    call    pg_sleep_ms
    inc     qword [rsp + 56]
    jmp     .attempt
.give_up:
    mov     rax, -1
.out:
    add     rsp, 80
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 rest_get(rest, path, resp)         (K=3, sub 8)
; -----------------------------------------------------------------------------
; ----------------------------
global rest_get
rest_get:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi                ; rest
    mov     r12, rsi                ; path
    mov     r13, rdx                ; resp
    mov     rsi, m_get
    mov     rdx, r12
    xor     ecx, ecx
    xor     r8d, r8d
    mov     r9, r13
    mov     rdi, rbx
    call    rest_perform
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 rest_post_json(rest, path, body_json, resp)   (K=3, sub 8)
; -----------------------------------------------------------------------------
global rest_post_json
rest_post_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     rdi, r13
    test    rdi, rdi
    jz      .nolen
    call    pg_strlen
    mov     r8, rax
    jmp     .have
.nolen:
    xor     r8d, r8d
.have:
    mov     rsi, m_post
    mov     rdx, r12
    mov     rcx, r13
    mov     r9, r14
    mov     rdi, rbx
    call    rest_perform
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 rest_patch_json(rest, path, body_json, resp)  (K=3, sub 8)
; -----------------------------------------------------------------------------
global rest_patch_json
rest_patch_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     rdi, r13
    test    rdi, rdi
    jz      .nolen
    call    pg_strlen
    mov     r8, rax
    jmp     .have
.nolen:
    xor     r8d, r8d
.have:
    mov     rsi, m_patch
    mov     rdx, r12
    mov     rcx, r13
    mov     r9, r14
    mov     rdi, rbx
    call    rest_perform
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 rest_delete(rest, path)            (K=2, no sub)
; -----------------------------------------------------------------------------
global rest_delete
rest_delete:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    mov     rsi, m_del
    mov     rdx, r12
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    mov     rdi, rbx
    call    rest_perform
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
m_get:  db "GET", 0
m_post: db "POST", 0
m_patch: db "PATCH", 0
m_del:  db "DELETE", 0
