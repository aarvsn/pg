; -----------------------------------------------------------------------------
; gateway.asm — Discord Gateway (WebSocket) session driver.
;
; One gw_session per shard.  The run loop is synchronous and intended to run
; on its own thread (spawned by sharding.asm); inbound events are delivered
; through the on_dispatch callback (gw*, event type string, jval* d) — the
; tree is only valid during the callback.
;
;   gw_session* gw_create(const char* token, const char* url, u64 intents,
;                         u64 shard_id, u64 shard_count,
;                         void (*on_dispatch)(gw*, const char*, jval*),
;                         void* userdata)
;   void gw_destroy(gw_session* gw)
;   i32 gw_connect(gw_session* gw)                 -> 0 / -1
;   void gw_disconnect(gw_session* gw)
;   i32 gw_send_json(gw_session* gw, const char* json)   -> 0 / -1
;       (records into gw->out for tests; sends only when connected)
;   void gw_send_identify(gw_session* gw)
;   void gw_send_resume(gw_session* gw)
;   void gw_send_heartbeat(gw_session* gw)
;   void gw_handle_payload(gw_session* gw, jval* root)  ; pure state machine
;   i32 gw_pump(gw_session* gw, i64 timeout_ms)
;       0 events processed, 1 idle/timeout, -1 connection lost
;   i32 gw_run_loop(gw_session* gw)   ; returns when gw->stop or fatal auth
;
; Gateway op codes
;   0 DISPATCH  1 HEARTBEAT  2 IDENTIFY  6 RESUME  7 RECONNECT
;   9 INVALID_SESSION  10 HELLO  11 HEARTBEAT_ACK
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strdup
extern pg_strlen
extern pg_log
extern pg_now_ms
extern pg_sleep_ms
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_str
extern buf_append_ch
extern buf_printf
extern http_url_split
extern sock_tcp_connect
extern sock_close
extern sock_poll
extern tls_global_init
extern tls_connect
extern tls_close
extern ws_handshake
extern ws_send_frame
extern ws_recv_frame
extern ws_close
extern arena_create
extern arena_destroy
extern json_parse
extern json_obj_get
extern json_get_u64
extern json_get_str
extern json_get_bool
extern json_get_strlen

%define GW_OP_DISPATCH      0
%define GW_OP_HEARTBEAT     1
%define GW_OP_IDENTIFY      2
%define GW_OP_RESUME        6
%define GW_OP_RECONNECT     7
%define GW_OP_INVALID_SESS  9
%define GW_OP_HELLO         10
%define GW_OP_HEARTBEAT_ACK 11

%define GW_CLOSE_AUTHFAIL   4004

%define GW_BACKOFF_BASE_MS  1000
%define GW_BACKOFF_MAX_MS   30000
%define GW_POLL_CAP_MS      1000
%define GW_IO_TIMEOUT_MS    15000

section .rodata
m_mod:      db "gateway", 0
p_443:      db "443", 0

k_op:       db "op", 0
k_t:        db "t", 0
k_s:        db "s", 0
k_d:        db "d", 0
k_hbi:      db "heartbeat_interval", 0
k_sid:      db "session_id", 0
k_rurl:     db "resume_url", 0

e_ready:    db "READY", 0
e_resumed:  db "RESUMED", 0

j_identify: db `{"op":2,"d":{"token":"%s","intents":%u,"properties":{"os":"linux","browser":"pg","device":"pg"},"shard":[%u,%u]}}`, 0
j_resume:   db `{"op":6,"d":{"token":"%s","session_id":"%s","seq":%u}}`, 0
j_heartbeat: db `{"op":1,"d":%u}`, 0

i_hello:    db "HELLO: heartbeat interval %u ms (shard %u/%u)", 0
i_ready:    db "READY: session %s", 0
i_resumed:  db "RESUMED (seq %u)", 0
w_zombie:   db "heartbeat not acked, reconnecting", 0
w_reconn:   db "gateway asked for reconnect (op 7)", 0
w_invalid:  db "invalid session (resumable=%u), re-identifying", 0
w_drop:     db "gateway connection lost, retrying in %u ms", 0
w_badjson:  db "unparseable gateway payload (%u bytes)", 0
e_conn:     db "gateway connect failed", 0
e_auth:     db "gateway closed with %u (auth failure) — check PG_TOKEN", 0
e_send:     db "gateway send failed", 0

section .text

; -----------------------------------------------------------------------------
; gw_session* gw_create(token rdi, url rsi, intents rdx, shard_id rcx,
;                       shard_count r8, on_dispatch r9, userdata [rbp+16])
; Frame: [rsp] gw.  4 pushes + sub 24 (K=4 -> S=24? 24 mod 16=8 BAD) -> sub 32.
; -----------------------------------------------------------------------------
global gw_create
gw_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     r12, rdi                ; token
    mov     r13, rsi                ; url
    mov     r14, [rbp + 16]         ; userdata
    mov     [rsp + 24], rdx         ; intents
    mov     [rsp + 8], rcx          ; shard_id
    mov     [rsp + 16], r8          ; shard_count
    mov     [rsp], r9               ; on_dispatch (r9 is caller-saved!)
    mov     rdi, GW_SESSION_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .out
    mov     rbx, rax
    mov     [rbx + gw_session.token], r12
    mov     [rbx + gw_session.url], r13
    mov     rax, [rsp + 24]
    mov     [rbx + gw_session.intents], rax
    mov     rax, [rsp + 8]
    mov     [rbx + gw_session.shard_id], rax
    mov     rax, [rsp + 16]
    mov     [rbx + gw_session.shard_count], rax
    mov     rax, [rsp]
    mov     [rbx + gw_session.on_dispatch], rax
    mov     [rbx + gw_session.userdata], r14
    mov     qword [rbx + gw_session.hb_acked], 1
    lea     rdi, [rbx + gw_session.rbuf]
    call    buf_init
    lea     rdi, [rbx + gw_session.out]
    call    buf_init
    lea     rdi, [rbx + gw_session.hbuf]
    call    buf_init
    lea     rdi, [rbx + gw_session.pbuf]
    call    buf_init
    call    tls_global_init
    mov     rax, rbx
.out:
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void gw_destroy(gw)          (K=1, sub 8)
; -----------------------------------------------------------------------------
global gw_destroy
gw_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rdi, rbx
    call    gw_disconnect
    lea     rdi, [rbx + gw_session.rbuf]
    call    buf_free
    lea     rdi, [rbx + gw_session.out]
    call    buf_free
    lea     rdi, [rbx + gw_session.hbuf]
    call    buf_free
    lea     rdi, [rbx + gw_session.pbuf]
    call    buf_free
    mov     rdi, [rbx + gw_session.session_id]
    test    rdi, rdi
    jz      .n1
    call    pg_free
.n1:
    mov     rdi, [rbx + gw_session.resume_url]
    test    rdi, rdi
    jz      .n2
    call    pg_free
.n2:
    mov     rdi, rbx
    call    pg_free
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 gw_connect(gw) -> 0/-1
; Frame: [rsp] gw.  (K=1, sub 24)
; -----------------------------------------------------------------------------
global gw_connect
gw_connect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 24
    mov     rbx, rdi
    ; reset host/path buffers (buf_reset takes the buffer in rdi)
    lea     rdi, [rbx + gw_session.hbuf]
    call    buf_reset
    lea     rdi, [rbx + gw_session.pbuf]
    call    buf_reset
    mov     rdi, [rbx + gw_session.resume_url]
    test    rdi, rdi
    jnz     .have_url2
    mov     rdi, [rbx + gw_session.url]
.have_url2:
    lea     rsi, [rbx + gw_session.hbuf]
    lea     rdx, [rbx + gw_session.pbuf]
    call    http_url_split
    cmp     rax, 0
    jl      .fail
    ; tcp connect (port from split, 443 for wss)
    mov     rdi, [rbx + gw_session.hbuf + buf_t.data]
    lea     rsi, [p_443]
    mov     rdx, 15000
    call    sock_tcp_connect
    cmp     rax, 0
    jl      .fail
    mov     [rbx + gw_session.fd], rax
    ; tls
    mov     rdi, rax
    mov     rsi, [rbx + gw_session.hbuf + buf_t.data]
    call    tls_connect
    test    rax, rax
    jz      .fail_sock
    mov     [rbx + gw_session.t], rax
    ; ws handshake
    mov     rdi, rax
    mov     rsi, [rbx + gw_session.hbuf + buf_t.data]
    mov     rdx, [rbx + gw_session.pbuf + buf_t.data]
    mov     ecx, 15000
    call    ws_handshake
    test    eax, eax
    jnz     .fail_tls
    mov     qword [rbx + gw_session.state], GW_ST_WAIT_HELLO
    mov     qword [rbx + gw_session.hb_interval], 0
    mov     qword [rbx + gw_session.last_hb], 0
    mov     qword [rbx + gw_session.hb_acked], 1
    xor     eax, eax
    jmp     .out
.fail_tls:
    mov     rdi, [rbx + gw_session.t]
    call    tls_close
    mov     qword [rbx + gw_session.t], 0
    mov     rdi, [rbx + gw_session.fd]
    call    sock_close
    mov     qword [rbx + gw_session.fd], 0
    jmp     .fail_log
.fail_sock:
    mov     rdi, [rbx + gw_session.fd]
    call    sock_close
    mov     qword [rbx + gw_session.fd], 0
.fail_log:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_conn]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
.fail:
    mov     eax, -1
.out:
    add     rsp, 24
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void gw_disconnect(gw)       (K=1, sub 8)
; -----------------------------------------------------------------------------
global gw_disconnect
gw_disconnect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rax, [rbx + gw_session.t]
    test    rax, rax
    jz      .no_tls
    mov     rdi, rax
    call    ws_close
    mov     rdi, [rbx + gw_session.t]
    call    tls_close
    mov     qword [rbx + gw_session.t], 0
.no_tls:
    mov     rdi, [rbx + gw_session.fd]
    test    rdi, rdi
    jz      .no_fd
    call    sock_close
    mov     qword [rbx + gw_session.fd], 0
.no_fd:
    mov     qword [rbx + gw_session.state], GW_ST_CLOSED
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 gw_send_json(gw rdi, json rsi) -> 0/-1
; Rebuilds gw->out from a NUL-terminated json string, then flushes.
; (K=2, no sub)
; -----------------------------------------------------------------------------
global gw_send_json
gw_send_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    lea     rdi, [rbx + gw_session.out]
    call    buf_reset
    lea     rdi, [rbx + gw_session.out]
    mov     rsi, r12
    call    buf_append_str
    mov     rdi, rbx
    call    gw_flush_out
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: gw_flush_out(gw rdi) — NUL-terminate gw->out and send (when up).
; out.len includes the NUL; the wire payload is out.len - 1 bytes.
; (K=1, sub 8)
; -----------------------------------------------------------------------------
gw_flush_out:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rdi, [rbx + gw_session.out]
    xor     esi, esi
    call    buf_append_ch
    cmp     qword [rbx + gw_session.t], 0
    je      .nosend
    mov     rdi, [rbx + gw_session.t]
    mov     esi, WS_OP_TEXT
    mov     rdx, [rbx + gw_session.out + buf_t.data]
    mov     rcx, [rbx + gw_session.out + buf_t.len]
    dec     rcx
    mov     r8, GW_IO_TIMEOUT_MS
    call    ws_send_frame
    test    rax, rax
    js      .send_fail
    xor     eax, eax
    jmp     .out
.send_fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_send]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, -1
    jmp     .out
.nosend:
    xor     eax, eax
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void gw_send_identify(gw)    (K=1, sub 8)
; -----------------------------------------------------------------------------
global gw_send_identify
gw_send_identify:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rdi, [rbx + gw_session.out]
    call    buf_reset
    lea     rdi, [rbx + gw_session.out]
    lea     rsi, [j_identify]
    mov     rdx, [rbx + gw_session.token]
    mov     rcx, [rbx + gw_session.intents]
    mov     r8, [rbx + gw_session.shard_id]
    mov     r9, [rbx + gw_session.shard_count]
    call    buf_printf
    mov     rdi, rbx
    call    gw_flush_out
    mov     qword [rbx + gw_session.state], GW_ST_IDENTIFYING
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void gw_send_resume(gw)      (K=1, sub 8)
; -----------------------------------------------------------------------------
global gw_send_resume
gw_send_resume:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rdi, [rbx + gw_session.out]
    call    buf_reset
    lea     rdi, [rbx + gw_session.out]
    lea     rsi, [j_resume]
    mov     rdx, [rbx + gw_session.token]
    mov     rcx, [rbx + gw_session.session_id]
    test    rcx, rcx
    jnz     .have_sid
    mov     rcx, e_empty
.have_sid:
    mov     r8, [rbx + gw_session.seq]
    call    buf_printf
    mov     rdi, rbx
    call    gw_flush_out
    mov     qword [rbx + gw_session.state], GW_ST_IDENTIFYING
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void gw_send_heartbeat(gw)   (K=1, sub 8)
; -----------------------------------------------------------------------------
global gw_send_heartbeat
gw_send_heartbeat:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rdi, [rbx + gw_session.out]
    call    buf_reset
    lea     rdi, [rbx + gw_session.out]
    lea     rsi, [j_heartbeat]
    mov     rdx, [rbx + gw_session.seq]
    call    buf_printf
    mov     rdi, rbx
    call    gw_flush_out
    call    pg_now_ms
    mov     [rbx + gw_session.last_hb], rax
    mov     qword [rbx + gw_session.hb_acked], 0
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void gw_handle_payload(gw rdi, jval* root rsi)
; Pure gateway state machine; safe offline (sends only when connected).
; Frame: [rsp] gw, [rsp+8] root, [rsp+16] op, [rsp+24] d, [rsp+32] tmp.
; (K=4, sub 48)
; -----------------------------------------------------------------------------
global gw_handle_payload
gw_handle_payload:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 48
    mov     rbx, rdi                ; gw
    mov     r12, rsi                ; root
    ; op = get_u64(obj_get(root,"op"), -1)
    mov     rdi, r12
    lea     rsi, [k_op]
    call    json_obj_get
    mov     rdi, rax
    mov     rsi, -1
    call    json_get_u64
    mov     [rsp + 16], rax         ; op
    ; d = obj_get(root, "d")
    mov     rdi, r12
    lea     rsi, [k_d]
    call    json_obj_get
    mov     [rsp + 24], rax
    ; switch op
    cmp     qword [rsp + 16], GW_OP_HELLO
    je      .hello
    cmp     qword [rsp + 16], GW_OP_HEARTBEAT_ACK
    je      .ack
    cmp     qword [rsp + 16], GW_OP_HEARTBEAT
    je      .hb_req
    cmp     qword [rsp + 16], GW_OP_DISPATCH
    je      .dispatch
    cmp     qword [rsp + 16], GW_OP_RECONNECT
    je      .reconnect
    cmp     qword [rsp + 16], GW_OP_INVALID_SESS
    je      .invalid
    jmp     .out                    ; unknown op: ignore

.hello:
    ; heartbeat_interval
    mov     rdi, [rsp + 24]
    lea     rsi, [k_hbi]
    call    json_obj_get
    mov     rdi, rax
    mov     esi, 30000
    call    json_get_u64
    mov     [rbx + gw_session.hb_interval], rax
    mov     qword [rbx + gw_session.hb_acked], 1
    mov     qword [rbx + gw_session.last_hb], 0
    mov     rdi, LOG_DEBUG
    lea     rsi, [m_mod]
    lea     rdx, [i_hello]
    mov     rcx, [rbx + gw_session.hb_interval]
    mov     r8, [rbx + gw_session.shard_id]
    mov     r9, [rbx + gw_session.shard_count]
    call    pg_log
    cmp     qword [rbx + gw_session.session_id], 0
    je      .hello_identify
    mov     rdi, rbx
    call    gw_send_resume
    jmp     .out
.hello_identify:
    mov     rdi, rbx
    call    gw_send_identify
    jmp     .out

.ack:
    mov     qword [rbx + gw_session.hb_acked], 1
    jmp     .out

.hb_req:
    mov     rdi, rbx
    call    gw_send_heartbeat
    jmp     .out

.dispatch:
    ; seq
    mov     rdi, r12
    lea     rsi, [k_s]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    test    rax, rax
    jz      .no_seq
    mov     [rbx + gw_session.seq], rax
.no_seq:
    ; t
    mov     rdi, r12
    lea     rsi, [k_t]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .out
    mov     r13, rax                ; t
    ; READY?
    mov     rdi, r13
    lea     rsi, [e_ready]
    call    gw_streq
    test    eax, eax
    jnz     .ready
    mov     rdi, r13
    lea     rsi, [e_resumed]
    call    gw_streq
    test    eax, eax
    jnz     .resumed
    jmp     .cb
.ready:
    mov     rdi, [rsp + 24]
    lea     rsi, [k_sid]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_sid
    mov     r14, rax                ; keep new string across pg_free
    mov     rdi, [rbx + gw_session.session_id]
    test    rdi, rdi
    jz      .sid_free
    call    pg_free
.sid_free:
    mov     rdi, r14
    call    pg_strdup
    mov     [rbx + gw_session.session_id], rax
.no_sid:
    mov     rdi, [rsp + 24]
    lea     rsi, [k_rurl]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_rurl
    mov     r14, rax                ; keep new string across pg_free
    mov     rdi, [rbx + gw_session.resume_url]
    test    rdi, rdi
    jz      .rurl_free
    call    pg_free
.rurl_free:
    mov     rdi, r14
    call    pg_strdup
    mov     [rbx + gw_session.resume_url], rax
.no_rurl:
    mov     qword [rbx + gw_session.state], GW_ST_READY
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_ready]
    mov     rcx, [rbx + gw_session.session_id]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .cb
.resumed:
    mov     qword [rbx + gw_session.state], GW_ST_READY
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_resumed]
    mov     rcx, [rbx + gw_session.seq]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .cb
.cb:
    mov     rax, [rbx + gw_session.on_dispatch]
    test    rax, rax
    jz      .out
    mov     rdi, rbx
    mov     rsi, r13
    mov     rdx, [rsp + 24]
    call    rax
    jmp     .out

.reconnect:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_reconn]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rdi, rbx
    call    gw_disconnect
    jmp     .out

.invalid:
    ; d: true => resumable
    mov     rdi, [rsp + 24]
    xor     esi, esi
    call    json_get_bool
    mov     r13, rax
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_invalid]
    mov     rcx, r13
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    test    r13, r13
    jnz     .invalid_keep
    ; fresh identify: drop session state
    mov     rdi, [rbx + gw_session.session_id]
    test    rdi, rdi
    jz      .inv1
    call    pg_free
.inv1:
    mov     qword [rbx + gw_session.session_id], 0
    mov     qword [rbx + gw_session.seq], 0
.invalid_keep:
    ; wait 1-5s before reconnecting (short when offline/tests)
    cmp     qword [rbx + gw_session.t], 0
    je      .short_wait
    call    pg_now_ms
    and     rax, 3
    inc     rax
    imul    rax, rax, 1000
    mov     rdi, rax
    call    pg_sleep_ms
    jmp     .invalid_disc
.short_wait:
    mov     rdi, 100
    call    pg_sleep_ms
.invalid_disc:
    mov     rdi, rbx
    call    gw_disconnect
    jmp     .out

.out:
    add     rsp, 48
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; const char* compare helper: rdi, rsi -> eax 1/0
; -----------------------------------------------------------------------------
gw_streq:
    push    rbp
    mov     rbp, rsp
    xor     rcx, rcx
.l:
    movzx   eax, byte [rdi + rcx]
    movzx   edx, byte [rsi + rcx]
    cmp     al, dl
    jne     .no
    test    al, al
    jz      .yes
    inc     rcx
    jmp     .l
.no:
    xor     eax, eax
    jmp     .out
.yes:
    mov     eax, 1
.out:
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 gw_pump(gw rdi, timeout_ms rsi)
;   0 = processed event(s), 1 = idle (timeout), -1 = connection lost.
; Frame: [rsp] gw, [rsp+8] op byte, [rsp+16] r, [rsp+24] arena, [rsp+32] jv.
; (K=2, sub 40)
; -----------------------------------------------------------------------------
global gw_pump
gw_pump:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 48
    mov     rbx, rdi
    mov     r12, rsi
    cmp     qword [rbx + gw_session.t], 0
    je      .lost
    ; wait for readability (at most timeout_ms, capped)
    mov     rax, r12
    cmp     rax, GW_POLL_CAP_MS
    jbe     .to_ok
    mov     eax, GW_POLL_CAP_MS
.to_ok:
    mov     rdi, [rbx + gw_session.fd]
    mov     esi, POLLIN
    mov     rdx, rax
    call    sock_poll
    cmp     rax, 0
    jl      .idle                  ; EINTR etc: treat as idle, keep session
    jz      .idle
    ; receive one complete message
    lea     rdi, [rbx + gw_session.rbuf]
    call    buf_reset
    mov     rdi, [rbx + gw_session.t]
    lea     rsi, [rsp + 8]
    lea     rdx, [rbx + gw_session.rbuf]
    mov     rcx, GW_IO_TIMEOUT_MS
    call    ws_recv_frame
    mov     [rsp + 16], rax
    cmp     rax, 0
    jl      .lost
    je      .got
    ; rax == 1: closed by peer — inspect close code
    mov     rcx, [rbx + gw_session.rbuf + buf_t.len]
    cmp     rcx, 2
    jb      .closed
    mov     rax, [rbx + gw_session.rbuf + buf_t.data]
    RD16BE  rax
    movzx   eax, ax
    cmp     eax, GW_CLOSE_AUTHFAIL
    jne     .closed
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_auth]
    mov     ecx, eax
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     qword [rbx + gw_session.stop], 1
.closed:
    mov     rdi, rbx
    call    gw_disconnect
    mov     eax, -1
    jmp     .out
.got:
    ; parse
    call    arena_create
    mov     [rsp + 24], rax
    mov     rdi, rax
    mov     rsi, [rbx + gw_session.rbuf + buf_t.data]
    test    rsi, rsi
    jz      .bad
    mov     rdx, [rbx + gw_session.rbuf + buf_t.len]
    call    json_parse
    mov     [rsp + 32], rax
    test    rax, rax
    jz      .bad
    mov     rdi, rbx
    mov     rsi, [rsp + 32]
    call    gw_handle_payload
    mov     rdi, [rsp + 24]
    call    arena_destroy
    xor     eax, eax
    jmp     .out
.bad:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_badjson]
    mov     rcx, [rbx + gw_session.rbuf + buf_t.len]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rdi, [rsp + 24]
    call    arena_destroy
    xor     eax, eax
    jmp     .out
.idle:
    mov     eax, 1
    jmp     .out
.lost:
    mov     eax, -1
.out:
    add     rsp, 48
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 gw_run_loop(gw rdi)
; Blocking session driver: connect / hello / identify / heartbeat / resume.
; Returns 0 on stop, -1 on fatal auth error (stop flag set).
; Frame: [rsp] gw, [rsp+8] backoff_ms, [rsp+16] now, [rsp+24] due.
; (K=2, sub 32)
; -----------------------------------------------------------------------------
global gw_run_loop
gw_run_loop:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi
    mov     qword [rsp + 8], GW_BACKOFF_BASE_MS
.loop:
    cmp     qword [rbx + gw_session.stop], 0
    jne     .done
    cmp     qword [rbx + gw_session.t], 0
    jne     .connected
    ; (re)connect
    mov     rdi, rbx
    call    gw_connect
    test    eax, eax
    jnz     .wait_backoff
    mov     qword [rsp + 8], GW_BACKOFF_BASE_MS
    jmp     .loop
.connected:
    call    pg_now_ms
    mov     [rsp + 16], rax
    ; heartbeat due?
    cmp     qword [rbx + gw_session.hb_interval], 0
    je      .no_hb
    mov     rax, [rbx + gw_session.last_hb]
    add     rax, [rbx + gw_session.hb_interval]
    mov     [rsp + 24], rax
    mov     rcx, [rsp + 16]
    cmp     rcx, rax
    jb      .hb_not_due
    ; due. zombie check: unacked previous heartbeat
    cmp     qword [rbx + gw_session.last_hb], 0
    je      .send_hb
    cmp     qword [rbx + gw_session.hb_acked], 0
    jne     .send_hb
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_zombie]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rdi, rbx
    call    gw_disconnect
    jmp     .wait_backoff
.send_hb:
    mov     rdi, rbx
    call    gw_send_heartbeat
    jmp     .pump
.pump:
.hb_not_due:
    ; timeout = due - now
    mov     rax, [rsp + 24]
    sub     rax, [rsp + 16]
    jmp     .have_to
.no_hb:
    mov     eax, GW_POLL_CAP_MS
.have_to:
    mov     r12, rax
    mov     rdi, rbx
    mov     rsi, r12
    call    gw_pump
    cmp     rax, 0
    jge     .loop                   ; 0 processed or 1 idle
    ; connection lost
    cmp     qword [rbx + gw_session.stop], 0
    jne     .done
.wait_backoff:
    cmp     qword [rbx + gw_session.stop], 0
    jne     .done
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_drop]
    mov     rcx, [rsp + 8]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rdi, [rsp + 8]
    call    pg_sleep_ms
    mov     rax, [rsp + 8]
    shl     rax, 1
    cmp     rax, GW_BACKOFF_MAX_MS
    jbe     .wb_ok
    mov     eax, GW_BACKOFF_MAX_MS
.wb_ok:
    mov     [rsp + 8], rax
    jmp     .loop
.done:
    mov     rdi, rbx
    call    gw_disconnect
    xor     eax, eax
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
e_empty: db "", 0
