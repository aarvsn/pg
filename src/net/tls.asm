; -----------------------------------------------------------------------------
; tls.asm — OpenSSL 3 TLS client wrapper (blocking fd + poll-driven deadlines).
;
;   tls_global_init()                       -> 0 / -1
;   tls_conn* tls_connect(fd, hostname)     -> conn* / 0
;   i64 tls_read_d(t, buf, cap, deadline)   -> n / 0 EOF / -1 err / -2 timeout
;   i64 tls_write_d(t, buf, len, deadline)  -> n / -1
;   void tls_close(t)
;
; Certificate verification is ON (SSL_set1_host) — required for production.
; deadline is absolute CLOCK_MONOTONIC ms (pg_now_ms), or -1 for infinite.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern OPENSSL_init_ssl
extern TLS_client_method
extern SSL_CTX_new
extern SSL_CTX_ctrl
extern SSL_new
extern SSL_set_fd
extern SSL_ctrl
extern SSL_set1_host
extern SSL_connect
extern SSL_read
extern SSL_write
extern SSL_pending
extern SSL_get_error
extern SSL_shutdown
extern SSL_free
extern SSL_CTX_free
extern ERR_clear_error

extern pg_malloc
extern pg_free
extern pg_strlen
extern pg_log
extern pg_now_ms
extern sock_poll

%define OPENSSL_INIT_LOAD_CRYPTO_STRINGS 0x00000001
%define OPENSSL_INIT_LOAD_SSL_STRINGS    0x00200000
%define SSL_CTRL_SET_MIN_PROTO_VERSION   123
%define SSL_CTRL_SET_TLSEXT_HOSTNAME     55
%define TLSEXT_NAMETYPE_host_name        0
%define TLS1_2_VERSION_VAL               0x0303

%define SSL_ERROR_WANT_READ              2
%define SSL_ERROR_WANT_WRITE             3
%define SSL_ERROR_SYSCALL                5
%define SSL_ERROR_ZERO_RETURN            6

%define POLLIN_SET                       0x001
%define POLLOUT_SET                      0x004

section .data
align 8
tls_inited: dq 0

section .rodata
m_mod:   db "tls", 0
e_ctx:   db "SSL_CTX_new failed", 0
e_ssl:   db "SSL_new failed", 0
e_hand:  db "handshake failed with host=%s err=%d", 0
e_write: db "write failed err=%d", 0
e_read:  db "read failed err=%d", 0
e_oom:   db "out of memory", 0

section .text

; -----------------------------------------------------------------------------
; i32 tls_global_init()
; -----------------------------------------------------------------------------
global tls_global_init
tls_global_init:
    push    rbp
    mov     rbp, rsp
    mov     rax, [tls_inited]
    test    rax, rax
    jnz     .ok
    mov     rdi, OPENSSL_INIT_LOAD_SSL_STRINGS | OPENSSL_INIT_LOAD_CRYPTO_STRINGS
    xor     esi, esi
    call    OPENSSL_init_ssl wrt ..plt
    cmp     eax, 1
    jne     .fail
    mov     qword [tls_inited], 1
.ok:
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, -1
.out:
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; tls_conn* tls_connect(i64 fd, const char* hostname)
; Frame: [rsp] fd, [rsp+8] host ptr, sub 24 (8 mod 16 with 3 pushes).
; -----------------------------------------------------------------------------
global tls_connect
tls_connect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     [rsp], rdi               ; fd
    mov     [rsp + 8], rsi           ; hostname
    ; alloc conn
    mov     rdi, TLS_CONN_SIZE
    call    pg_malloc
    test    rax, rax
    jz      .fail
    mov     rbx, rax                 ; conn
    mov     qword [rbx + tls_conn.ctx], 0
    mov     qword [rbx + tls_conn.ssl], 0
    mov     qword [rbx + tls_conn.host], 0
    ; dup host
    mov     rdi, [rsp + 8]
    call    pg_strlen
    mov     r12, rax
    lea     rdi, [rax + 1]
    call    pg_malloc
    test    rax, rax
    jz      .fail_free
    mov     [rbx + tls_conn.host], rax
    ; copy
    mov     rdi, rax
    mov     rsi, [rsp + 8]
    mov     rcx, r12
    inc     rcx
    xor     eax, eax                 ; no SSE; byte copy below
.cpy:
    test    rcx, rcx
    jz      .cpy_done
    mov     al, [rsi]
    mov     [rdi], al
    inc     rsi
    inc     rdi
    dec     rcx
    jmp     .cpy
.cpy_done:
    mov     rax, [rbx + tls_conn.host]
    mov     byte [rax + r12], 0
    mov     rax, [rsp]
    mov     [rbx + tls_conn.fd], rax
    ; ctx = SSL_CTX_new(TLS_client_method())
    call    TLS_client_method wrt ..plt
    mov     rdi, rax
    call    SSL_CTX_new wrt ..plt
    test    rax, rax
    jz      .fail_ctx
    mov     [rbx + tls_conn.ctx], rax
    ; SSL_CTX_set_min_proto_version(ctx, TLS1.2) via SSL_CTX_ctrl
    mov     rdi, rax
    mov     esi, SSL_CTRL_SET_MIN_PROTO_VERSION
    mov     edx, TLS1_2_VERSION_VAL
    xor     ecx, ecx
    call    SSL_CTX_ctrl wrt ..plt
    ; ssl = SSL_new(ctx)
    mov     rdi, [rbx + tls_conn.ctx]
    call    SSL_new wrt ..plt
    test    rax, rax
    jz      .fail_ssl
    mov     [rbx + tls_conn.ssl], rax
    ; SSL_set_fd(ssl, fd)
    mov     rdi, rax
    mov     esi, [rsp]
    call    SSL_set_fd wrt ..plt
    ; SNI: SSL_ctrl(ssl, SET_TLSEXT_HOSTNAME, host_name, hostname)
    mov     rdi, [rbx + tls_conn.ssl]
    mov     esi, SSL_CTRL_SET_TLSEXT_HOSTNAME
    xor     edx, edx
    mov     rcx, [rbx + tls_conn.host]
    call    SSL_ctrl wrt ..plt
    ; SSL_set1_host(ssl, host) — certificate hostname verification
    mov     rdi, [rbx + tls_conn.ssl]
    mov     rsi, [rbx + tls_conn.host]
    call    SSL_set1_host wrt ..plt
    ; SSL_connect
    mov     rdi, [rbx + tls_conn.ssl]
    call    SSL_connect wrt ..plt
    cmp     eax, 1
    jne     .fail_handshake
    mov     rax, rbx
    jmp     .out
.fail_handshake:
    mov     rdi, [rbx + tls_conn.ssl]
    mov     esi, eax
    call    SSL_get_error wrt ..plt
    mov     r12d, eax
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_hand]
    mov     rcx, [rbx + tls_conn.host]
    mov     r8, r12
    call    pg_log
    jmp     .fail_free_full
.fail_ssl:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_ssl]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free_full
.fail_ctx:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_ctx]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
.fail_free_full:
    ; free ssl/ctx/host as allocated
    mov     rax, [rbx + tls_conn.ssl]
    test    rax, rax
    jz      .no_ssl
    mov     rdi, rax
    call    SSL_free wrt ..plt
.no_ssl:
    mov     rax, [rbx + tls_conn.ctx]
    test    rax, rax
    jz      .no_ctx
    mov     rdi, rax
    call    SSL_CTX_free wrt ..plt
.no_ctx:
    mov     rdi, [rbx + tls_conn.host]
    test    rdi, rdi
    jz      .no_host2
    call    pg_free
    mov     qword [rbx + tls_conn.host], 0
.no_host2:
.fail_free:
    mov     rdi, rbx
    call    pg_free
.fail:
    xor     eax, eax
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 tls_read_d(tls_conn* t, void* buf, u64 cap, i64 deadline_ms)
; Reads ONE SSL_read worth of data (may be less than cap).
;   >0 = bytes, 0 = EOF, -1 = error, -2 = timeout.
; Frame: [rsp] t [rsp+8] buf [rsp+16] cap [rsp+24] deadline.
; 4 pushes + sub 32 (multiple of 16: entry 8 -> rbp 0 -> 4p 0 -> sub 0).
; -----------------------------------------------------------------------------
global tls_read_d
tls_read_d:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     rbx, [rdi + tls_conn.ssl]
.loop:
    ; buffered plaintext available?
    mov     rdi, rbx
    call    SSL_pending wrt ..plt
    cmp     eax, 0
    jg      .do_read
    ; wait for fd readability, bounded by deadline
    mov     rax, [rsp + 24]
    cmp     rax, 0
    jl      .wait_inf
    call    pg_now_ms
    mov     rcx, [rsp + 24]
    sub     rcx, rax
    cmp     rcx, 0
    jle     .tmo
    cmp     rcx, 100
    jbe     .wait_have
    mov     rcx, 100
    jmp     .wait_have
.wait_inf:
    mov     rcx, 100                 ; wake regularly even when infinite
.wait_have:
    mov     rdi, [rsp]
    mov     rdi, [rdi + tls_conn.fd]
    mov     esi, POLLIN_SET
    mov     rdx, rcx
    call    sock_poll
    cmp     eax, 0
    jl      .do_read                 ; fd error: let SSL_read surface it
    je      .loop                    ; nothing yet
.do_read:
    mov     rdi, rbx
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    call    SSL_read wrt ..plt
    cmp     rax, 0
    jg      .out                     ; n bytes
    mov     r12d, eax                ; ret
    mov     rdi, rbx
    mov     esi, r12d
    call    SSL_get_error wrt ..plt
    cmp     eax, SSL_ERROR_ZERO_RETURN
    je      .eof
    cmp     eax, SSL_ERROR_WANT_READ
    je      .loop
    cmp     eax, SSL_ERROR_WANT_WRITE
    je      .loop
    cmp     eax, SSL_ERROR_SYSCALL
    je      .loop                    ; EAGAIN from SO_RCVTIMEO -> retry/deadline
    jmp     .err
.tmo:
    mov     rax, -2
    jmp     .out
.eof:
    xor     eax, eax
    jmp     .out
.err:
    mov     rax, -1
.out:
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 tls_write_d(tls_conn* t, const void* buf, u64 len, i64 deadline_ms)
; Writes everything (loops internally). Returns len or -1.
; Frame: [rsp] t [rsp+8] buf [rsp+16] len [rsp+24] deadline [rsp+32] off.
; 4 pushes + sub 48 (multiple of 16 keeps call sites aligned).
; -----------------------------------------------------------------------------
global tls_write_d
tls_write_d:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 48
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     qword [rsp + 32], 0      ; off
    mov     rbx, [rdi + tls_conn.ssl]
.loop:
    mov     rax, [rsp + 32]
    cmp     rax, [rsp + 16]
    jae     .done
    mov     rsi, [rsp + 8]
    add     rsi, rax                 ; buf + off
    mov     rdx, [rsp + 16]
    sub     rdx, rax                 ; len - off
    mov     rdi, rbx
    call    SSL_write wrt ..plt
    cmp     rax, 0
    jg      .adv
    mov     r12d, eax
    mov     rdi, rbx
    mov     esi, r12d
    call    SSL_get_error wrt ..plt
    cmp     eax, SSL_ERROR_WANT_WRITE
    je      .wait
    cmp     eax, SSL_ERROR_WANT_READ
    je      .wait
    cmp     eax, SSL_ERROR_SYSCALL
    je      .wait                    ; EAGAIN from SO_SNDTIMEO -> poll + deadline
    jmp     .err
.adv:
    add     [rsp + 32], rax
    jmp     .loop
.wait:
    mov     rax, [rsp + 24]
    cmp     rax, 0
    jl      .wait_inf
    call    pg_now_ms
    mov     rcx, [rsp + 24]
    sub     rcx, rax
    cmp     rcx, 0
    jle     .err                     ; timed out
    jmp     .wait_have
.wait_inf:
    mov     rcx, 100
.wait_have:
    mov     rdi, [rsp]
    mov     rdi, [rdi + tls_conn.fd]
    mov     esi, POLLOUT_SET
    mov     rdx, rcx
    call    sock_poll
    cmp     eax, 0
    jl      .err
    jmp     .loop
.done:
    mov     rax, [rsp + 16]
    jmp     .out
.err:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_write]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
.out:
    add     rsp, 48
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void tls_close(tls_conn* t)
; -----------------------------------------------------------------------------
global tls_close
tls_close:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rax, [rbx + tls_conn.ssl]
    test    rax, rax
    jz      .no_ssl
    mov     rdi, rax
    call    SSL_shutdown wrt ..plt   ; best effort close_notify
    mov     rdi, [rbx + tls_conn.ssl]
    call    SSL_free wrt ..plt
.no_ssl:
    mov     rax, [rbx + tls_conn.ctx]
    test    rax, rax
    jz      .no_ctx
    mov     rdi, rax
    call    SSL_CTX_free wrt ..plt
.no_ctx:
    mov     rdi, [rbx + tls_conn.host]
    test    rdi, rdi
    jz      .no_host
    call    pg_free
.no_host:
    mov     rdi, rbx
    call    pg_free
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
