; -----------------------------------------------------------------------------
; connection.asm — Discord voice gateway client + UDP media setup.
;
; Lifecycle (driven by vc_pump from the player thread):
;   connect wss://<endpoint>/?v=8 -> HELLO(8) -> IDENTIFY(0)
;   -> READY(2) -> udp open + ip discovery -> SELECT_PROTOCOL(1)
;   -> SESSION_DESCRIPTION(4) -> secret key, dave init -> READY state
;   DAVE: binary MLS frames (25/27/29/30) + transitions (21/22/24).
;
;   voice_conn* vc_create(guild_id rdi, channel_id rsi, user_id rdx)
;   void vc_destroy(voice_conn* vc)
;   i32  vc_connect(voice_conn* vc)                    -> 0/-1
;   void vc_disconnect(voice_conn* vc)
;   i32  vc_pump(voice_conn* vc, i64 timeout_ms)       -> 0 evt / 1 idle / -1 lost
;   i32  vc_send_audio(vc, const u8* opus_frame, u64 len) -> 0/-1
;   void vc_send_speaking(vc, u64 speaking)
;   void vc_close(voice_conn* vc)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strdup
extern pg_strlen
extern pg_u64_to_dec
extern pg_log
extern pg_now_ms
extern pg_sleep_ms
extern buf_init
extern buf_free
extern buf_reset
extern buf_reserve
extern buf_append
extern buf_append_str
extern buf_append_ch
extern buf_printf
extern http_url_split
extern sock_tcp_connect
extern sock_close
extern sock_poll
extern sock_udp_open
extern sock_udp_send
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
extern json_arr_get
extern json_get_u64
extern json_get_str
extern json_get_bool
extern json_get_strlen
extern memcpy_fast
extern rtp_header_build
extern voice_encrypt
extern vc_sockaddr_build
extern vc_ip_discovery
extern dave_max_version
extern dave_sess_create
extern dave_sess_destroy
extern dave_sess_key_package
extern dave_sess_set_external_sender
extern dave_sess_process_proposals
extern dave_sess_process_commit
extern dave_sess_process_welcome
extern dave_sess_key_ratchet
extern dave_enc_create
extern dave_enc_destroy
extern dave_enc_set_ratchet
extern dave_enc_set_passthrough
extern dave_enc_assign_ssrc
extern dave_enc_encrypt

%define VG_OP_IDENTIFY        0
%define VG_OP_SELECT_PROTO    1
%define VG_OP_READY           2
%define VG_OP_HEARTBEAT       3
%define VG_OP_SESSION_DESC    4
%define VG_OP_SPEAKING        5
%define VG_OP_HEARTBEAT_ACK   6
%define VG_OP_HELLO           8
%define VG_OP_PREP_TRANS      21
%define VG_OP_EXEC_TRANS      22
%define VG_OP_TRANS_READY     23
%define VG_OP_PREP_EPOCH      24

%define VOICE_PT              0x78
%define FRAME_SAMPLES         960
%define VWS_TIMEOUT_MS        15000
%define VWS_POLL_CAP          1000

section .rodata
m_mod:    db "voice", 0
p_443:    db "443", 0
url_fmt:  db "wss://%s/?v=8", 0
mode_x:   db "aead_xchacha20_poly1305_rtpsize", 0

j_identify: db `{"op":0,"d":{"server_id":"%s","user_id":"%s","session_id":"%s","token":"%s","max_dave_protocol_version":%u}}`, 0
j_select: db `{"op":1,"d":{"protocol":"udp","data":{"address":"%s","port":%u,"mode":"aead_xchacha20_poly1305_rtpsize"}}}`, 0
j_hb:     db `{"op":3,"d":%u}`, 0
j_speak:  db `{"op":5,"d":{"speaking":%u,"delay":0,"ssrc":%u}}`, 0
j_trans_ready: db `{"op":23,"d":{"transition_id":%u}}`, 0

k_op:     db "op", 0
k_d:      db "d", 0
k_hbi:    db "heartbeat_interval", 0
k_ssrc:   db "ssrc", 0
k_ip:     db "ip", 0
k_port:   db "port", 0
k_secret: db "secret_key", 0
k_dave_ver: db "dave_protocol_version", 0
k_trans_id: db "transition_id", 0
k_proto_ver: db "protocol_version", 0
k_epoch:  db "epoch", 0

i_hello:  db "voice hello: hb %u ms (guild %s)", 0
i_ready:  db "voice ready: ssrc %u %s:%u", 0
i_desc:   db "voice session: mode set, dave v%u", 0
i_ourip:  db "ip discovery: %s:%u", 0
w_lost:   db "voice connection lost", 0
e_conn:   db "voice connect failed to %s", 0
e_udp:    db "udp setup failed", 0
e_oom:    db "voice oom", 0

section .text

; -----------------------------------------------------------------------------
; voice_conn* vc_create(guild_id rdi, channel_id rsi, user_id rdx)
; Frame: [rsp] vc.  (K=3, sub 24)
; -----------------------------------------------------------------------------
global vc_create
vc_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     r12, rdi
    mov     r13, rsi
    mov     rbx, rdx
    mov     rdi, VOICE_CONN_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .out
    mov     [rsp], rax
    mov     [rax + voice_conn.guild_id], r12
    mov     [rax + voice_conn.channel_id], r13
    mov     [rax + voice_conn.user_id], rbx
    mov     qword [rax + voice_conn.udp_fd], -1
    lea     rdi, [rax + voice_conn.rbuf]
    call    buf_init
    mov     rax, [rsp]
    lea     rdi, [rax + voice_conn.out]
    call    buf_init
    mov     rax, [rsp]
    lea     rdi, [rax + voice_conn.hbuf]
    call    buf_init
    mov     rax, [rsp]
    lea     rdi, [rax + voice_conn.pbuf]
    call    buf_init
    call    tls_global_init
    mov     rax, [rsp]
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void vc_destroy(vc rdi)      (K=1, sub 8)
; -----------------------------------------------------------------------------
global vc_destroy
vc_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rdi, rbx
    call    vc_close
    ; dave teardown
    mov     rax, [rbx + voice_conn.dave_enc]
    test    rax, rax
    jz      .nd
    mov     rdi, rax
    call    dave_enc_destroy
.nd:
    mov     rax, [rbx + voice_conn.dave_session]
    test    rax, rax
    jz      .ns
    mov     rdi, rax
    call    dave_sess_destroy
.ns:
    lea     rdi, [rbx + voice_conn.rbuf]
    call    buf_free
    lea     rdi, [rbx + voice_conn.out]
    call    buf_free
    lea     rdi, [rbx + voice_conn.hbuf]
    call    buf_free
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_free
    mov     rdi, [rbx + voice_conn.session_id]
    test    rdi, rdi
    jz      .n1
    call    pg_free
.n1:
    mov     rdi, [rbx + voice_conn.token]
    test    rdi, rdi
    jz      .n2
    call    pg_free
.n2:
    mov     rdi, [rbx + voice_conn.endpoint]
    test    rdi, rdi
    jz      .n3
    call    pg_free
.n3:
    mov     rdi, rbx
    call    pg_free
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_send_json(vc rdi, json rsi)
; -----------------------------------------------------------------------------
vc_send_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    cmp     qword [rbx + voice_conn.t], 0
    je      .out
    mov     rdi, r12
    call    pg_strlen
    mov     rcx, rax
    mov     rdi, [rbx + voice_conn.t]
    mov     esi, WS_OP_TEXT
    mov     rdx, r12
    mov     r8, VWS_TIMEOUT_MS
    call    ws_send_frame
.out:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: vc_send_binary(vc rdi, opcode_byte rsi, data rdx, len rcx)
vc_send_binary:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi                ; opcode byte
    mov     r13, rdx                ; data
    mov     r14, rcx                ; len
    cmp     qword [rbx + voice_conn.t], 0
    je      .out
    ; out = [opcode] || data  (reuse vc->out as scratch? need binary safe)
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    mov     rsi, r12
    call    buf_append_ch
    test    r13, r13
    jz      .send
    lea     rdi, [rbx + voice_conn.out]
    mov     rsi, r13
    mov     rdx, r14
    call    buf_append
.send:
    mov     rdi, [rbx + voice_conn.t]
    mov     esi, WS_OP_BINARY
    mov     rdx, [rbx + voice_conn.out + buf_t.data]
    mov     rcx, [rbx + voice_conn.out + buf_t.len]
    mov     r8, VWS_TIMEOUT_MS
    call    ws_send_frame
.out:
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 vc_connect(vc rdi)
; Frame: [rsp] vc.  (K=2, sub 24)
; -----------------------------------------------------------------------------
global vc_connect
vc_connect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi
    ; url = wss://<endpoint>/?v=8  (in pbuf)
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.pbuf]
    lea     rsi, [url_fmt]
    mov     rdx, [rbx + voice_conn.endpoint]
    call    buf_printf
    lea     rdi, [rbx + voice_conn.pbuf]
    xor     esi, esi
    call    buf_append_ch
    ; split url
    lea     rdi, [rbx + voice_conn.hbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    mov     rdi, [rbx + voice_conn.pbuf + buf_t.data]
    lea     rsi, [rbx + voice_conn.hbuf]
    lea     rdx, [rbx + voice_conn.out]
    call    http_url_split
    cmp     rax, 0
    jl      .fail
    ; tcp
    mov     rdi, [rbx + voice_conn.hbuf + buf_t.data]
    lea     rsi, [p_443]
    mov     rdx, 15000
    call    sock_tcp_connect
    cmp     rax, 0
    jl      .fail
    mov     [rbx + voice_conn.fd], rax
    ; tls
    mov     rdi, rax
    mov     rsi, [rbx + voice_conn.hbuf + buf_t.data]
    call    tls_connect
    test    rax, rax
    jz      .fail_sock
    mov     [rbx + voice_conn.t], rax
    ; ws
    mov     rdi, rax
    mov     rsi, [rbx + voice_conn.hbuf + buf_t.data]
    mov     rdx, [rbx + voice_conn.out + buf_t.data]
    mov     ecx, 15000
    call    ws_handshake
    test    eax, eax
    jnz     .fail_all
    mov     qword [rbx + voice_conn.state], VC_ST_WAIT_HELLO
    mov     qword [rbx + voice_conn.hb_interval], 0
    mov     qword [rbx + voice_conn.last_hb], 0
    xor     eax, eax
    jmp     .out
.fail_all:
    mov     rdi, [rbx + voice_conn.t]
    call    tls_close
    mov     qword [rbx + voice_conn.t], 0
    mov     rdi, [rbx + voice_conn.fd]
    call    sock_close
    mov     qword [rbx + voice_conn.fd], 0
    jmp     .fail_log
.fail_sock:
    mov     rdi, [rbx + voice_conn.fd]
    call    sock_close
    mov     qword [rbx + voice_conn.fd], 0
.fail_log:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_conn]
    mov     rcx, [rbx + voice_conn.endpoint]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
.fail:
    mov     eax, -1
.out:
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void vc_disconnect(vc rdi)      (K=1, sub 8)
; -----------------------------------------------------------------------------
global vc_disconnect
vc_disconnect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rax, [rbx + voice_conn.t]
    test    rax, rax
    jz      .no_ws
    mov     rdi, rax
    call    ws_close
    mov     rdi, [rbx + voice_conn.t]
    call    tls_close
    mov     qword [rbx + voice_conn.t], 0
.no_ws:
    mov     rax, [rbx + voice_conn.fd]
    test    rax, rax
    jz      .no_fd
    mov     rdi, rax
    call    sock_close
    mov     qword [rbx + voice_conn.fd], 0
.no_fd:
    mov     qword [rbx + voice_conn.state], VC_ST_DISCONNECTED
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void vc_close(vc rdi) — full teardown incl. udp
; -----------------------------------------------------------------------------
global vc_close
vc_close:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rdi, rbx
    call    vc_disconnect
    mov     rax, [rbx + voice_conn.udp_fd]
    cmp     rax, 0
    jl      .no_udp
    mov     rdi, rax
    call    sock_close
.no_udp:
    mov     qword [rbx + voice_conn.udp_fd], -1
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; Append a u64 as decimal digits to buf_t.
; vc_buf_append_u64(buf rdi, value rsi)
vc_buf_append_u64:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 24
    mov     rbx, rdi                ; destination buf_t
    mov     r12, rsi                ; numeric value
    mov     rdi, r12
    lea     rsi, [rsp]              ; 24-byte scratch
    call    pg_u64_to_dec
    mov     rdi, rbx
    lea     rsi, [rsp]
    mov     rdx, rax                ; digit count
    call    buf_append
    add     rsp, 24
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: vc_send_identify(vc rdi)
; -----------------------------------------------------------------------------
vc_send_identify:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 24
    mov     rbx, rdi
    ; guild id / user id as decimal strings (pbuf / hbuf)
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.pbuf]
    mov     rsi, [rbx + voice_conn.guild_id]
    call    vc_buf_append_u64
    lea     rdi, [rbx + voice_conn.pbuf]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rbx + voice_conn.hbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.hbuf]
    mov     rsi, [rbx + voice_conn.user_id]
    call    vc_buf_append_u64
    lea     rdi, [rbx + voice_conn.hbuf]
    xor     esi, esi
    call    buf_append_ch
    ; max dave version
    call    dave_max_version
    mov     [rsp], rax              ; 5th vararg (stack slot 1)
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    lea     rsi, [j_identify]
    mov     rdx, [rbx + voice_conn.pbuf + buf_t.data]  ; guild str
    mov     rcx, [rbx + voice_conn.hbuf + buf_t.data]  ; user str
    mov     r8, [rbx + voice_conn.session_id]
    mov     r9, [rbx + voice_conn.token]
    call    buf_printf
    lea     rdi, [rbx + voice_conn.out]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, rbx
    mov     rsi, [rbx + voice_conn.out + buf_t.data]
    call    vc_send_json
    mov     qword [rbx + voice_conn.state], VC_ST_WAIT_READY
    add     rsp, 24
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_send_heartbeat(vc rdi)
; -----------------------------------------------------------------------------
vc_send_heartbeat:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    call    pg_now_ms
    mov     rdi, rbx
    mov     [rbx + voice_conn.last_hb], rax
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    lea     rsi, [j_hb]
    mov     rdx, rax
    call    buf_printf
    lea     rdi, [rbx + voice_conn.out]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, rbx
    mov     rsi, [rbx + voice_conn.out + buf_t.data]
    call    vc_send_json
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_send_speaking(vc rdi, speaking rsi)
; -----------------------------------------------------------------------------
global vc_send_speaking
vc_send_speaking:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdx, rsi                ; speaking value (save before fmt load)
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    lea     rsi, [j_speak]
    mov     rcx, [rbx + voice_conn.ssrc]
    call    buf_printf
    lea     rdi, [rbx + voice_conn.out]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, rbx
    mov     rsi, [rbx + voice_conn.out + buf_t.data]
    call    vc_send_json
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_setup_udp(vc rdi, d jval rsi) — READY payload handling
; Frame: [rsp] vc, [rsp+8] d, [rsp+16..39] ip buf, [rsp+40] our_port,
;        [rsp+48] their_ip str, [rsp+56] their_port.
; (K=3, sub 72)
; -----------------------------------------------------------------------------
vc_setup_udp:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 72
    mov     rbx, rdi
    mov     [rsp + 8], rsi
    ; ssrc
    mov     rdi, rsi
    lea     rsi, [k_ssrc]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    mov     [rbx + voice_conn.ssrc], rax
    ; their ip/port
    mov     rdi, [rsp + 8]
    lea     rsi, [k_ip]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     [rsp + 48], rax
    mov     rdi, [rsp + 8]
    lea     rsi, [k_port]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    mov     [rsp + 56], rax
    ; udp socket
    call    sock_udp_open
    cmp     rax, 0
    jl      .fail
    mov     [rbx + voice_conn.udp_fd], rax
    ; sockaddr
    mov     rdi, rbx
    add     rdi, voice_conn.addr
    mov     rsi, [rsp + 48]
    mov     rdx, [rsp + 56]
    call    vc_sockaddr_build
    ; ip discovery
    mov     rdi, [rbx + voice_conn.udp_fd]
    lea     rsi, [rbx + voice_conn.addr]
    mov     edx, 16
    mov     rcx, [rbx + voice_conn.ssrc]
    lea     r8, [rsp + 16]
    lea     r9, [rsp + 40]
    call    vc_ip_discovery
    test    rax, rax
    js      .fail
    ; select protocol with OUR ip/port
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    lea     rsi, [j_select]
    lea     rdx, [rsp + 16]
    mov     rcx, [rsp + 40]
    call    buf_printf
    lea     rdi, [rbx + voice_conn.out]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, rbx
    mov     rsi, [rbx + voice_conn.out + buf_t.data]
    call    vc_send_json
    mov     qword [rbx + voice_conn.state], VC_ST_WAIT_DESC
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_ready]
    mov     rcx, [rbx + voice_conn.ssrc]
    mov     r8, [rsp + 48]
    mov     r9, [rsp + 56]
    call    pg_log
    xor     eax, eax
    jmp     .out
.fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_udp]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, -1
.out:
    add     rsp, 72
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_handle_desc(vc rdi, d jval rsi) — SESSION_DESCRIPTION
; Frame: [rsp] vc, [rsp+8] d, [rsp+16] i, [rsp+24] v, [rsp+32] count.
; (K=3, sub 48)
; -----------------------------------------------------------------------------
vc_handle_desc:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     rbx, rdi
    mov     [rsp + 8], rsi
    ; secret_key: array of u32 -> 32 bytes LE
    mov     rdi, rsi
    lea     rsi, [k_secret]
    call    json_obj_get
    mov     r12, rax
    xor     r13, r13
    ; zero secret
    lea     rdi, [rbx + voice_conn.secret]
    xor     rax, rax
    mov     ecx, 4
.z:
    mov     [rdi], rax
    add     rdi, 8
    dec     ecx
    jnz     .z
.kloop:
    mov     rdi, r12
    mov     rsi, r13
    call    json_arr_get
    test    rax, rax
    jz      .kdone
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    mov     [rbx + voice_conn.secret + r13], al
    inc     r13
    cmp     r13, 32
    jb      .kloop
.kdone:
    mov     qword [rbx + voice_conn.have_secret], 1
    ; dave version
    mov     rdi, [rsp + 8]
    lea     rsi, [k_dave_ver]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    mov     [rbx + voice_conn.dave_ver], rax
    ; init dave if version > 0
    test    rax, rax
    jz      .no_dave
    ; guild/user id strings via pbuf/hbuf
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.pbuf]
    mov     rsi, [rbx + voice_conn.channel_id]
    call    vc_buf_append_u64
    lea     rdi, [rbx + voice_conn.hbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.hbuf]
    mov     rsi, [rbx + voice_conn.user_id]
    call    vc_buf_append_u64
    lea     rdi, [rbx + voice_conn.pbuf]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rbx + voice_conn.hbuf]
    xor     esi, esi
    call    buf_append_ch
    ; destroy old session
    mov     rax, [rbx + voice_conn.dave_session]
    test    rax, rax
    jz      .fresh
    mov     rdi, rax
    call    dave_sess_destroy
    mov     qword [rbx + voice_conn.dave_session], 0
.fresh:
    movzx   edi, word [rbx + voice_conn.dave_ver]
    mov     rsi, [rbx + voice_conn.hbuf + buf_t.data]
    mov     rdx, [rbx + voice_conn.pbuf + buf_t.data]
    call    dave_sess_create
    mov     [rbx + voice_conn.dave_session], rax
    test    rax, rax
    jz      .no_dave
    ; encryptor
    mov     rax, [rbx + voice_conn.dave_enc]
    test    rax, rax
    jz      .enc_fresh
    mov     rdi, rax
    call    dave_enc_destroy
.enc_fresh:
    call    dave_enc_create
    mov     [rbx + voice_conn.dave_enc], rax
    ; ratchet for self
    mov     rdi, [rbx + voice_conn.dave_session]
    mov     rsi, [rbx + voice_conn.hbuf + buf_t.data]
    call    dave_sess_key_ratchet
    test    rax, rax
    jz      .no_keypkg
    mov     rdi, [rbx + voice_conn.dave_enc]
    mov     rsi, rax
    call    dave_enc_set_ratchet
    mov     rdi, [rbx + voice_conn.dave_enc]
    mov     rsi, [rbx + voice_conn.ssrc]
    call    dave_enc_assign_ssrc
    ; send key package (binary op 26)
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_reset
    mov     rdi, [rbx + voice_conn.dave_session]
    lea     rsi, [rbx + voice_conn.pbuf]
    call    dave_sess_key_package
    test    eax, eax
    jz      .no_keypkg
    mov     rdi, rbx
    mov     esi, 26
    mov     rdx, [rbx + voice_conn.pbuf + buf_t.data]
    mov     rcx, [rbx + voice_conn.pbuf + buf_t.len]
    call    vc_send_binary
    jmp     .dave_done
.no_keypkg:
.dave_done:
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_desc]
    mov     rcx, [rbx + voice_conn.dave_ver]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .ready
.no_dave:
    mov     qword [rbx + voice_conn.dave_ver], 0
.ready:
    mov     qword [rbx + voice_conn.state], VC_ST_READY
    ; announce ssrc (speaking 0)
    mov     rdi, rbx
    xor     esi, esi
    call    vc_send_speaking
    ; notify player
    mov     rax, [rbx + voice_conn.on_ready]
    test    rax, rax
    jz      .out
    mov     rdi, rbx
    call    rax
.out:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_handle_binary(vc rdi, msg rsi, len rdx) — MLS frames
; Frame: [rsp] vc, [rsp+8] msg, [rsp+16] len, [rsp+24] transition_id.
; (K=3, sub 32)
; -----------------------------------------------------------------------------
vc_handle_binary:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40
    mov     rbx, rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    cmp     rdx, 3
    jb      .out
    movzx   r12, byte [rsi]          ; binary opcode
    ; dave session required
    mov     rax, [rbx + voice_conn.dave_session]
    test    rax, rax
    jz      .out
    mov     r13, rax
    cmp     r12, 25                  ; MLS_EXTERNAL_SENDER
    je      .ext_sender
    cmp     r12, 27                  ; MLS_PROPOSALS
    je      .proposals
    cmp     r12, 29                  ; MLS_ANNOUNCE_COMMIT_TRANSITION
    je      .commit
    cmp     r12, 30                  ; MLS_WELCOME
    je      .welcome
    jmp     .out
.ext_sender:
    mov     rdi, r13
    mov     rsi, [rsp + 8]
    add     rsi, 3
    mov     rdx, [rsp + 16]
    sub     rdx, 3
    call    dave_sess_set_external_sender
    jmp     .out
.proposals:
    ; optype = msg[3]
    mov     rax, [rsp + 8]
    movzx   r12d, byte [rax + 3]
    mov     rdi, r13
    mov     rsi, [rsp + 8]
    add     rsi, 4
    mov     rdx, [rsp + 16]
    sub     rdx, 4
    ; append (0) processes; revoke (1) is also fed through proposals api
    lea     rcx, [rbx + voice_conn.pbuf]
    call    dave_sess_process_proposals
    test    eax, eax
    jz      .out
    mov     rdi, rbx
    mov     esi, 28
    mov     rdx, [rbx + voice_conn.pbuf + buf_t.data]
    mov     rcx, [rbx + voice_conn.pbuf + buf_t.len]
    call    vc_send_binary
    jmp     .out
.commit:
    ; transition_id BE16 at [3], commit bytes at [5]
    mov     rax, [rsp + 8]
    RD16BE  rax
    movzx   eax, ax
    add     rax, [rsp + 8]
    sub     rax, [rsp + 8]           ; (nop keep)
    mov     rax, [rsp + 8]
    movzx   ecx, word [rax + 3]
    rol     cx, 8
    movzx   ecx, cx
    mov     [rsp + 24], rcx
    mov     rdi, r13
    mov     rsi, [rsp + 8]
    add     rsi, 5
    mov     rdx, [rsp + 16]
    sub     rdx, 5
    call    dave_sess_process_commit
    ; reply transition ready (23) if id != 0
    cmp     qword [rsp + 24], 0
    je      .out
    mov     rdi, rbx
    mov     rsi, [rsp + 24]
    call    vc_send_trans_ready
    jmp     .out
.welcome:
    mov     rax, [rsp + 8]
    movzx   ecx, word [rax + 3]
    rol     cx, 8
    movzx   ecx, cx
    mov     [rsp + 24], rcx
    mov     rdi, r13
    mov     rsi, [rsp + 8]
    add     rsi, 5
    mov     rdx, [rsp + 16]
    sub     rdx, 5
    call    dave_sess_process_welcome
    cmp     qword [rsp + 24], 0
    je      .out
    mov     rdi, rbx
    mov     rsi, [rsp + 24]
    call    vc_send_trans_ready
.out:
    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: vc_send_trans_ready(vc rdi, transition_id rsi)
vc_send_trans_ready:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdx, rsi                ; transition_id (save before fmt load)
    lea     rdi, [rbx + voice_conn.out]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.out]
    lea     rsi, [j_trans_ready]
    call    buf_printf
    lea     rdi, [rbx + voice_conn.out]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, rbx
    mov     rsi, [rbx + voice_conn.out + buf_t.data]
    call    vc_send_json
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: vc_handle_json(vc rdi, jval root rsi)
; Frame: [rsp] vc, [rsp+8] root, [rsp+16] op, [rsp+24] d.
; (K=4, sub 32)
; -----------------------------------------------------------------------------
vc_handle_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     rbx, rdi
    mov     r12, rsi
    mov     rdi, rsi
    lea     rsi, [k_op]
    call    json_obj_get
    mov     rdi, rax
    mov     rsi, -1
    call    json_get_u64
    mov     [rsp + 16], rax
    mov     rdi, r12
    lea     rsi, [k_d]
    call    json_obj_get
    mov     [rsp + 24], rax
    mov     rax, [rsp + 16]
    cmp     rax, VG_OP_HELLO
    je      .hello
    cmp     rax, VG_OP_HEARTBEAT_ACK
    je      .ack
    cmp     rax, VG_OP_HEARTBEAT
    je      .hb_req
    cmp     rax, VG_OP_READY
    je      .ready
    cmp     rax, VG_OP_SESSION_DESC
    je      .desc
    cmp     rax, VG_OP_PREP_TRANS
    je      .prep_trans
    cmp     rax, VG_OP_EXEC_TRANS
    je      .exec_trans
    cmp     rax, VG_OP_PREP_EPOCH
    je      .prep_epoch
    jmp     .out
.hello:
    mov     rdi, [rsp + 24]
    lea     rsi, [k_hbi]
    call    json_obj_get
    mov     rdi, rax
    mov     esi, 5000
    call    json_get_u64
    mov     [rbx + voice_conn.hb_interval], rax
    mov     rdi, rbx
    call    vc_send_identify
    ; log guild via pbuf
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.pbuf]
    mov     rsi, [rbx + voice_conn.guild_id]
    call    vc_buf_append_u64
    lea     rdi, [rbx + voice_conn.pbuf]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_hello]
    mov     rcx, [rbx + voice_conn.hb_interval]
    mov     r8, [rbx + voice_conn.pbuf + buf_t.data]
    xor     r9d, r9d
    call    pg_log
    jmp     .out
.ack:
    jmp     .out
.hb_req:
    mov     rdi, rbx
    call    vc_send_heartbeat
    jmp     .out
.ready:
    mov     rdi, rbx
    mov     rsi, [rsp + 24]
    call    vc_setup_udp
    jmp     .out
.desc:
    mov     rdi, rbx
    mov     rsi, [rsp + 24]
    call    vc_handle_desc
    jmp     .out
.prep_trans:
    ; record pending transition (version 0 => passthrough)
    mov     rdi, [rsp + 24]
    lea     rsi, [k_proto_ver]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    test    rax, rax
    jnz     .pt_done
    mov     rax, [rbx + voice_conn.dave_enc]
    test    rax, rax
    jz      .pt_done
    mov     rdi, rax
    mov     esi, 1
    call    dave_enc_set_passthrough
.pt_done:
    jmp     .out
.exec_trans:
    jmp     .out
.prep_epoch:
    ; epoch 1 => new MLS group; keep session as-is (init happens at desc)
    jmp     .out
.out:
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 vc_pump(vc rdi, timeout_ms rsi)
; Frame: [rsp] vc, [rsp+8] op, [rsp+16] rc, [rsp+24] arena, [rsp+32] jv.
; (K=2, sub 48 — 8+16+48=72 -> rsp 8 at body; calls aligned (0 mod16) OK)
; -----------------------------------------------------------------------------
global vc_pump
vc_pump:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 48
    mov     rbx, rdi
    mov     r12, rsi
    cmp     qword [rbx + voice_conn.t], 0
    je      .lost
    ; heartbeat due?
    call    pg_now_ms
    cmp     qword [rbx + voice_conn.hb_interval], 0
    je      .poll
    mov     rcx, [rbx + voice_conn.last_hb]
    add     rcx, [rbx + voice_conn.hb_interval]
    cmp     rax, rcx
    jb      .poll
    mov     rdi, rbx
    call    vc_send_heartbeat
.poll:
    mov     rax, r12
    cmp     rax, VWS_POLL_CAP
    jbe     .to_ok
    mov     eax, VWS_POLL_CAP
.to_ok:
    mov     rdi, [rbx + voice_conn.fd]
    mov     esi, POLLIN
    mov     rdx, rax
    call    sock_poll
    cmp     rax, 0
    jl      .idle
    jz      .idle
    lea     rdi, [rbx + voice_conn.rbuf]
    call    buf_reset
    mov     rdi, [rbx + voice_conn.t]
    lea     rsi, [rsp + 8]
    lea     rdx, [rbx + voice_conn.rbuf]
    mov     rcx, VWS_TIMEOUT_MS
    call    ws_recv_frame
    mov     [rsp + 16], rax
    cmp     rax, 0
    jl      .lost
    je      .got
    ; closed
    jmp     .lost
.got:
    movzx   eax, byte [rsp + 8]
    cmp     eax, WS_OP_TEXT
    je      .text
    cmp     eax, WS_OP_BINARY
    je      .binary
    xor     eax, eax
    jmp     .out
.text:
    call    arena_create
    mov     [rsp + 24], rax
    mov     rdi, rax
    mov     rsi, [rbx + voice_conn.rbuf + buf_t.data]
    test    rsi, rsi
    jz      .bad
    mov     rdx, [rbx + voice_conn.rbuf + buf_t.len]
    call    json_parse
    mov     [rsp + 32], rax
    test    rax, rax
    jz      .bad
    mov     rdi, rbx
    mov     rsi, [rsp + 32]
    call    vc_handle_json
    mov     rdi, [rsp + 24]
    call    arena_destroy
    xor     eax, eax
    jmp     .out
.bad:
    mov     rdi, [rsp + 24]
    call    arena_destroy
    xor     eax, eax
    jmp     .out
.binary:
    mov     rdi, rbx
    mov     rsi, [rbx + voice_conn.rbuf + buf_t.data]
    test    rsi, rsi
    jz      .out0
    mov     rdx, [rbx + voice_conn.rbuf + buf_t.len]
    call    vc_handle_binary
.out0:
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
; i32 vc_send_audio(vc rdi, frame rsi, len rdx)
;   Builds RTP header, encrypts (dave or xchacha), sends via UDP.
; Frame: [rsp] vc, [rsp+8] frame, [rsp+16] len, [rsp+20..31] hdr(12),
;        [rsp+32] n.
; (K=3, sub 48)
; -----------------------------------------------------------------------------
global vc_send_audio
vc_send_audio:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     rbx, rdi
    mov     [rsp + 8], rsi          ; frame
    mov     [rsp + 16], rdx         ; len
    mov     r12, rdx
    mov     rax, [rbx + voice_conn.udp_fd]
    cmp     rax, 0
    jl      .fail
    cmp     qword [rbx + voice_conn.have_secret], 0
    je      .fail
    ; RTP header at [rsp+20..31]
    lea     rdi, [rsp + 20]
    mov     rsi, [rbx + voice_conn.ssrc]
    movzx   edx, word [rbx + voice_conn.seq]
    mov     ecx, [rbx + voice_conn.ts]
    mov     r8d, VOICE_PT
    call    rtp_header_build
    inc     word [rbx + voice_conn.seq]
    add     qword [rbx + voice_conn.ts], FRAME_SAMPLES
    ; packet buffer = pbuf (raw write, len set manually)
    lea     rdi, [rbx + voice_conn.pbuf]
    call    buf_reset
    lea     rdi, [rbx + voice_conn.pbuf]
    lea     rsi, [rsp + 20]
    mov     edx, 12
    call    buf_append              ; header first
    mov     rax, [rbx + voice_conn.dave_enc]
    test    rax, rax
    jz      .xchacha
    ; ---- dave path: reserve len+512, encrypt at data+len ----
    lea     rdi, [rbx + voice_conn.pbuf]
    mov     rsi, r12
    add     rsi, 512
    call    buf_reserve
    mov     rdi, [rbx + voice_conn.dave_enc]
    mov     rsi, [rbx + voice_conn.ssrc]
    mov     rdx, [rsp + 8]
    mov     rcx, r12
    mov     r8, [rbx + voice_conn.pbuf + buf_t.data]
    add     r8, [rbx + voice_conn.pbuf + buf_t.len]
    mov     r9, r12
    add     r9, 512
    call    dave_enc_encrypt
    cmp     rax, 0
    jl      .fail
    add     [rbx + voice_conn.pbuf + buf_t.len], rax
    jmp     .send
.xchacha:
    ; ---- transport encryption path ----
    lea     rdi, [rbx + voice_conn.pbuf]
    mov     rsi, r12
    add     rsi, 64
    call    buf_reserve
    mov     rdi, [rbx + voice_conn.pbuf + buf_t.data]
    mov     rsi, [rbx + voice_conn.secret]
    mov     rdx, [rbx + voice_conn.ctr]
    lea     rcx, [rsp + 20]
    mov     r8d, 12
    mov     r9, [rsp + 8]
    push    0                        ; alignment pad
    push    qword [rsp + 16 + 8]     ; len (shift +16 from two pushes)
    call    voice_encrypt
    add     rsp, 16
    cmp     rax, 0
    jl      .fail
    mov     [rbx + voice_conn.pbuf + buf_t.len], rax
    inc     qword [rbx + voice_conn.ctr]
.send:
    mov     rdi, [rbx + voice_conn.udp_fd]
    mov     rsi, [rbx + voice_conn.pbuf + buf_t.data]
    mov     rdx, [rbx + voice_conn.pbuf + buf_t.len]
    lea     rcx, [rbx + voice_conn.addr]
    mov     r8d, 16
    call    sock_udp_send
    cmp     rax, 0
    jl      .fail
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, -1
.out:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

