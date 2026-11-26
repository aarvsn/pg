; -----------------------------------------------------------------------------
; test_gateway.asm — gateway state machine tests (offline, canned payloads).
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern gw_create
extern gw_destroy
extern gw_send_json
extern gw_send_identify
extern gw_send_resume
extern gw_send_heartbeat
extern gw_handle_payload
extern buf_init
extern buf_free
extern buf_reset
extern arena_create
extern arena_destroy
extern json_parse
extern pg_strlen
extern test_check_str
extern exit

section .rodata
tok:     db "TESTTOKEN", 0
url:     db "wss://gateway.discord.gg/?v=10&encoding=json", 0

p_hello: db `{"op":10,"d":{"heartbeat_interval":41250,"_trace":[]}}`, 0
p_ready: db `{"t":"READY","s":1,"op":0,"d":{"v":10,"session_id":"sess-abc","resume_url":"wss://gateway.discord.gg","user":{"id":"999"}}}`, 0
p_hbreq: db `{"op":1,"d":null}`, 0
p_ack:   db `{"op":11,"d":null}`, 0
p_msg:   db `{"t":"MESSAGE_CREATE","s":7,"op":0,"d":{"content":"hi"}}`, 0
p_inv:   db `{"op":9,"d":false}`, 0
p_recon: db `{"op":7,"d":null}`, 0

exp_identify: db `{"op":2,"d":{"token":"TESTTOKEN","intents":129,"properties":{"os":"linux","browser":"pg","device":"pg"},"shard":[0,1]}}`, 0
exp_hb1:  db `{"op":1,"d":1}`, 0
exp_resume: db `{"op":6,"d":{"token":"TESTTOKEN","session_id":"sess-abc","seq":7}}`, 0

t_ready: db "READY", 0
t_msg:   db "MESSAGE_CREATE", 0
t_sid:   db "sess-abc", 0

m_create: db "gw_create failed", 0
m_sid:    db "session_id null", 0
m_rurl:   db "resume_url null", 0
m_parse:  db "canned payload failed to parse", 0

section .bss
alignb 8
gw:       resq 1
cb_type:  resb 64               ; copy of last callback type
cb_count: resq 1

section .text

%macro MARK 1
    sub     rsp, 8
    mov     eax, 1
    mov     edi, 2
    lea     rsi, [%%m]
    mov     edx, 1
    syscall
    add     rsp, 8
    jmp     %%over
%%m:
    db      %1
%%over:
%endmacro

; callback(gw rdi, type rsi, d rdx) — copies type into cb_type
cb_on_dispatch:
    lea     rax, [cb_type]
    xor     rcx, rcx
.l:
    cmp     rcx, 63
    jae     .done
    movzx   edx, byte [rsi + rcx]
    mov     [rax + rcx], dl
    test    dl, dl
    jz      .done
    inc     rcx
    jmp     .l
.done:
    mov     byte [rax + rcx], 0
    inc     qword [rel cb_count]
    ret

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

    ; ---- create ----
    mov     rdi, tok
    mov     rsi, url
    mov     rdx, GWI_DEFAULT
    xor     ecx, ecx                ; shard 0
    mov     r8d, 1                  ; count 1
    lea     r9, [cb_on_dispatch]
    push    0                       ; dummy (keeps 16-alignment)
    push    0                       ; userdata (7th arg)
    call    gw_create
    add     rsp, 16
    test    rax, rax
    jnz     .created
    lea     rdi, [m_create]
    call    test_fail
.created:
    mov     [gw], rax
    mov     rbx, rax
    mov     rax, [rbx + gw_session.hb_acked]
    CHECK_U64 rax, 1, "initial hb_acked"
    mov     rax, [rbx + gw_session.state]
    CHECK_U64 rax, GW_ST_CLOSED, "initial state"

    ; ---- HELLO -> identify ----
    lea     rdi, [p_hello]
    call    feed
    mov     rax, [rbx + gw_session.hb_interval]
    CHECK_U64 rax, 41250, "hello hb_interval"
    mov     rax, [rbx + gw_session.state]
    CHECK_U64 rax, GW_ST_IDENTIFYING, "hello state identifying"
    mov     rax, [rbx + gw_session.out + buf_t.data]
    CHECK_STR rax, exp_identify, "identify payload"

    ; ---- READY ----
    lea     rdi, [p_ready]
    call    feed
    mov     rax, [rbx + gw_session.state]
    CHECK_U64 rax, GW_ST_READY, "ready state"
    mov     rax, [rbx + gw_session.seq]
    CHECK_U64 rax, 1, "ready seq"
    mov     rax, [rbx + gw_session.session_id]
    test    rax, rax
    jnz     .sid_ok
    lea     rdi, [m_sid]
    call    test_fail
.sid_ok:
    mov     rax, [rbx + gw_session.session_id]
    CHECK_STR rax, t_sid, "session_id"
    mov     rax, [rbx + gw_session.resume_url]
    test    rax, rax
    jnz     .rurl_ok
    lea     rdi, [m_rurl]
    call    test_fail
.rurl_ok:
    mov     rax, [cb_count]
    CHECK_U64 rax, 1, "ready callback count"
    lea     rax, [cb_type]
    CHECK_STR rax, t_ready, "ready callback type"

    ; ---- server heartbeat request (op 1) ----
    lea     rdi, [p_hbreq]
    call    feed
    mov     rax, [rbx + gw_session.out + buf_t.data]
    CHECK_STR rax, exp_hb1, "heartbeat payload"

    ; ---- dispatch advances seq, fires callback ----
    lea     rdi, [p_msg]
    call    feed
    mov     rax, [rbx + gw_session.seq]
    CHECK_U64 rax, 7, "message seq"
    mov     rax, [cb_count]
    CHECK_U64 rax, 2, "message callback count"
    lea     rax, [cb_type]
    CHECK_STR rax, t_msg, "message callback type"

    ; ---- heartbeat ack ----
    mov     qword [rbx + gw_session.hb_acked], 0
    lea     rdi, [p_ack]
    call    feed
    mov     rax, [rbx + gw_session.hb_acked]
    CHECK_U64 rax, 1, "heartbeat acked"

    ; ---- HELLO again -> resume ----
    lea     rdi, [p_hello]
    call    feed
    mov     rax, [rbx + gw_session.out + buf_t.data]
    CHECK_STR rax, exp_resume, "resume payload"

    ; ---- invalid session (d=false) -> clear session ----
    lea     rdi, [p_inv]
    call    feed
    mov     rax, [rbx + gw_session.session_id]
    CHECK_U64 rax, 0, "invalid session cleared"
    mov     rax, [rbx + gw_session.seq]
    CHECK_U64 rax, 0, "invalid session seq reset"
    mov     rax, [rbx + gw_session.state]
    CHECK_U64 rax, GW_ST_CLOSED, "invalid session closed"
    lea     rdi, [p_hello]
    call    feed
    mov     rax, [rbx + gw_session.out + buf_t.data]
    CHECK_STR rax, exp_identify, "identify after invalid"

    ; ---- reconnect (op 7) -> closed ----
    lea     rdi, [p_recon]
    call    feed
    mov     rax, [rbx + gw_session.state]
    CHECK_U64 rax, GW_ST_CLOSED, "reconnect closed"

    ; ---- destroy ----
    mov     rdi, rbx
    call    gw_destroy
    mov     qword [gw], 0

    ; ---- summary ----
    lea     rdi, [okmsg]
    xor     esi, esi
    xor     edx, edx
    call    print_line
    xor     edi, edi
    call    exit wrt ..plt

; ---- helper: feed(json rdi) -----------------------------------------------
; arena -> parse -> gw_handle_payload -> arena_destroy
feed:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    call    arena_create
    mov     r12, rax
    mov     rdi, rbx
    call    pg_strlen
    mov     rdx, rax
    mov     rdi, r12
    mov     rsi, rbx
    call    json_parse
    test    rax, rax
    jnz     .parsed
    lea     rdi, [m_parse]
    call    test_fail
.parsed:
    mov     rdi, [gw]
    mov     rsi, rax
    call    gw_handle_payload
    mov     rdi, r12
    call    arena_destroy
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret


print_line:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, rbx
    call    pg_strlen
    mov     rdx, rax
    mov     rax, 1                   ; SYS_write
    mov     rsi, rbx
    mov     rdi, 1                   ; stdout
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
okmsg: db "test_gateway: all checks passed", 0
nl:    db 10
