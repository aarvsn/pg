; -----------------------------------------------------------------------------
; interactions.asm — interaction plumbing: REST helpers (mutexed), command
; registration, interaction parsing/dispatch, embed helpers.
;
;   void inter_register_commands(bot rdi)              ; bulk overwrite
;   void inter_handle(bot rdi, gw rsi, jval* inter rdx)
;   void inter_reply(bot rdi, id rsi, token rdx, data_json rcx)   ; type 4
;   void inter_defer(bot rdi, id rsi, token rdx)
;   void inter_update_now_playing(player rdi)
;
; REST helpers (rest client is shared -> mutex):
;   i64 bot_rest_perform(bot, method, path, body, body_len, resp)
;   i64 bot_rest_post_json(bot, path, json, resp)
;   i64 bot_rest_patch_json(bot, path, json, resp)
;   i64 bot_rest_get(bot, path, resp)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern bot_voice_lookup

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strdup
extern pg_strlen
extern pg_u64_to_dec
extern pg_log
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_str
extern buf_append_ch
extern buf_printf
extern buf_append_json_escaped
extern rest_perform
extern rest_post_json
extern rest_patch_json
extern rest_get
extern json_parse
extern json_obj_get
extern json_arr_get
extern json_get_str
extern json_get_u64
extern json_type
extern arena_create
extern arena_destroy
extern cmd_dispatch

extern pthread_mutex_lock
extern pthread_mutex_unlock

section .rodata
m_mod:     db "interactions", 0
p_me:      db "/applications/@me", 0
p_cmds_fmt: db "/applications/%s/commands", 0
p_cb_fmt:  db "/interactions/%s/%s/callback", 0
p_msg_fmt: db "/channels/%s/messages/%s", 0
k_id:      db "id", 0
k_token:   db "token", 0
k_guild:   db "guild_id", 0
k_chan:    db "channel_id", 0
k_type:    db "type", 0
k_data:    db "data", 0
k_name:    db "name", 0
k_value:   db "value", 0
k_options: db "options", 0
k_member:  db "member", 0
k_user:    db "user", 0
k_username: db "global_name", 0
k_vs:      db "voice_state", 0
k_custom_id: db "custom_id", 0

j_type4_prefix: db `{"type":4,"data":`, 0
j_type4_suffix: db `}`, 0
j_type4:   db `{"type":4,"data":%s}`, 0
j_type5:   db `{"type":5,"data":{"flags":64}}`, 0
j_type6:   db `{"type":6}`, 0
j_text:    db `{"content":"`, 0
j_tail:    db `","flags":64}`, 0

; now-playing embed (built at runtime; %s title, %s requester, %s footer,
; %u position, %u volume, colors per state)
np_fmt:     db `{"embeds":[{"title":"%s","color":%u,"fields":[{"name":"Requested by","value":"%s","inline":true},{"name":"Volume","value":"%u%%","inline":true},{"name":"Position in queue","value":"%u","inline":true}]}],"components":[{"type":1,"components":[{"type":2,"style":2,"label":"Pause","custom_id":"pg:pause"},{"type":2,"style":2,"label":"Skip","custom_id":"pg:skip"},{"type":2,"style":2,"label":"Stop","custom_id":"pg:stop"},{"type":2,"style":2,"label":"Queue","custom_id":"pg:queue"},{"type":2,"style":4,"label":"Leave","custom_id":"pg:leave"}]}]}`, 0
np_paused:  db "Paused", 0
np_playing: db "Now Playing", 0
np_nothing: db `{"embeds":[{"title":"Nothing playing","color":9109504,"description":"Use /play to add a track."}]}`, 0
s_unk:      db "unknown", 0

cmds_json: db `[{"name":"play","description":"Play a track (YouTube URL, video ID, or search)","options":[{"name":"query","description":"What to play","type":3,"required":true}]},{"name":"pause","description":"Pause playback"},{"name":"resume","description":"Resume playback"},{"name":"skip","description":"Skip the current track"},{"name":"stop","description":"Stop playback and clear the queue"},{"name":"queue","description":"Show the queue"},{"name":"nowplaying","description":"Show the now playing panel"},{"name":"volume","description":"Set volume (0-150%)","options":[{"name":"level","description":"Volume percent","type":4,"required":true}]},{"name":"leave","description":"Leave the voice channel"},{"name":"setup","description":"Set this channel as the music channel"},{"name":"help","description":"Show help"}]`, 0

i_reg:     db "registered application commands (%d)", 0
e_reg:     db "Discord rejected application commands (HTTP %d): %s", 0
e_hdr:     db "Discord HTTP response headers: %s", 0
w_cb:      db "interaction callback failed (%d)", 0
w_parse:   db "malformed interaction", 0
e_appid:   db "cannot determine application id", 0

section .bss
alignb 16
np_buf:    resq 4                   ; embed json scratch
cb_payload: resq 4                   ; outer interaction callback JSON
path_buf:  resq 4
me_resp:   resq 4
cb_resp:   resq 4

section .text

; -----------------------------------------------------------------------------
; void inter_reply_text(ctx rdi, msg rsi) — ephemeral text reply
;   payload data = {"content":"...","flags":64}
; (K=3, sub 24)
; -----------------------------------------------------------------------------
global inter_reply_text
inter_reply_text:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     rbx, rdi                ; ctx
    mov     r12, rsi                ; msg
    lea     rdi, [np_buf]
    call    buf_reset
    lea     rdi, [np_buf]
    lea     rsi, [j_text]
    call    buf_append_str
    lea     rdi, [np_buf]
    mov     rsi, r12
    mov     rdi, r12
    call    pg_strlen
    mov     rdx, rax
    lea     rdi, [np_buf]
    mov     rsi, r12
    call    buf_append_json_escaped
    lea     rdi, [np_buf]
    lea     rsi, [j_tail]
    call    buf_append_str
    lea     rdi, [np_buf]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, [rbx + inter_ctx.bot]
    mov     rsi, [rbx + inter_ctx.id]
    mov     rdx, [rbx + inter_ctx.token]
    mov     rcx, [np_buf + buf_t.data]
    call    inter_reply
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret


; -----------------------------------------------------------------------------
; internal: rest_lock(bot rdi) / rest_unlock(bot rdi)
; -----------------------------------------------------------------------------
rest_lock:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    add     rdi, bot_ctx.rest_mutex
    call    pthread_mutex_lock
    add     rsp, 16
    pop     rbp
    ret

rest_unlock:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    add     rdi, bot_ctx.rest_mutex
    call    pthread_mutex_unlock
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 bot_rest_perform(bot rdi, method rsi, path rdx, body rcx,
;                      body_len r8, resp r9)
; Frame: [rsp] status, [rsp+8] bot.  (K=3, sub 24)
; -----------------------------------------------------------------------------
global bot_rest_perform
bot_rest_perform:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                ; bot
    mov     r12, rsi                ; method
    mov     r13, rdx                ; path
    mov     r14, rcx                ; body
    mov     [rsp], r8               ; body_len
    mov     [rsp + 8], r9           ; resp
    mov     rdi, rbx
    call    rest_lock
    mov     rax, [rbx + bot_ctx.rest]
    test    rax, rax
    jz      .none
    mov     rdi, rax
    mov     rsi, r12
    mov     rdx, r13
    mov     rcx, r14
    mov     r8, [rsp]
    mov     r9, [rsp + 8]
    call    rest_perform
    mov     r15, rax
    jmp     .unlock
.none:
    mov     r15, -1
.unlock:
    mov     rdi, rbx
    call    rest_unlock
    mov     rax, r15
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 bot_rest_post_json(bot rdi, path rsi, json rdx, resp rcx)
; (K=3, sub 24)
; -----------------------------------------------------------------------------
global bot_rest_post_json
bot_rest_post_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     r14, rdi                ; bot
    mov     rbx, rsi                ; path
    mov     r12, rdx                ; json
    mov     r13, rcx                ; resp
    mov     rdi, r14
    call    rest_lock
    mov     rax, [r14 + bot_ctx.rest]
    test    rax, rax
    jz      .none
    mov     rdi, rax
    mov     rsi, rbx
    mov     rdx, r12
    mov     rcx, r13
    call    rest_post_json
    mov     rbx, rax
    jmp     .unlock
.none:
    mov     rbx, -1
.unlock:
    mov     rdi, r14
    call    rest_unlock
    mov     rax, rbx
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 bot_rest_patch_json(bot rdi, path rsi, json rdx, resp rcx)
; (K=3, sub 8)
; -----------------------------------------------------------------------------
global bot_rest_patch_json
bot_rest_patch_json:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     r14, rdi                ; bot
    mov     rbx, rsi                ; path
    mov     r12, rdx                ; json
    mov     r13, rcx                ; resp
    mov     rdi, r14
    call    rest_lock
    mov     rax, [r14 + bot_ctx.rest]
    test    rax, rax
    jz      .none
    mov     rdi, rax
    mov     rsi, rbx
    mov     rdx, r12
    mov     rcx, r13
    call    rest_patch_json
    mov     rbx, rax
    jmp     .unlock
.none:
    mov     rbx, -1
.unlock:
    mov     rdi, r14
    call    rest_unlock
    mov     rax, rbx
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 bot_rest_get(bot rdi, path rsi, resp rdx)
; (K=2, sub 16)
; -----------------------------------------------------------------------------
global bot_rest_get
bot_rest_get:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     r14, rdi                ; bot
    mov     rbx, rsi                ; path
    mov     r12, rdx                ; resp
    mov     rdi, r14
    call    rest_lock
    mov     rax, [r14 + bot_ctx.rest]
    test    rax, rax
    jz      .none
    mov     rdi, rax
    mov     rsi, rbx
    mov     rdx, r12
    call    rest_get
    mov     rbx, rax
    jmp     .unlock
.none:
    mov     rbx, -1
.unlock:
    mov     rdi, r14
    call    rest_unlock
    mov     rax, rbx
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_register_commands(bot rdi)
;   GET /applications/@me -> app id; PUT /applications/{id}/commands
; Frame: [rsp] bot, [rsp+8] arena, [rsp+16] root, [rsp+24] appid ptr,
;        [rsp+32] status.
; (K=3, sub 48)
; -----------------------------------------------------------------------------
global inter_register_commands
inter_register_commands:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     rbx, rdi
    lea     rdi, [me_resp]
    call    buf_init
    ; app id known already?
    cmp     qword [rbx + bot_ctx.app_id], 0
    jne     .have_id
    ; GET /applications/@me
    mov     rdi, rbx
    lea     rsi, [p_me]
    lea     rdx, [me_resp]
    call    bot_rest_get
    cmp     rax, 200
    jl      .no_id
    cmp     rax, 300
    jl      .id_ok
.no_id:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_appid]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .out
.id_ok:
    call    arena_create
    mov     r12, rax
    mov     rdi, r12
    mov     rsi, [me_resp + buf_t.data]
    test    rsi, rsi
    jz      .id_bad
    mov     rdx, [me_resp + buf_t.len]
    call    json_parse
    test    rax, rax
    jz      .id_bad
    mov     rdi, rax
    lea     rsi, [k_id]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .id_bad
    mov     rdi, rax
    call    pg_strdup
    mov     [rbx + bot_ctx.app_id], rax
    mov     rdi, r12
    call    arena_destroy
    jmp     .have_id
.id_bad:
    mov     rdi, r12
    call    arena_destroy
    jmp     .no_id
.have_id:
    ; PUT /applications/{id}/commands
    lea     rdi, [path_buf]
    call    buf_reset
    lea     rdi, [path_buf]
    lea     rsi, [p_cmds_fmt]
    mov     rdx, [rbx + bot_ctx.app_id]
    call    buf_printf
    lea     rdi, [path_buf]
    xor     esi, esi
    call    buf_append_ch
    ; PUT with cmds_json via bot_rest_perform
    lea     rdi, [cb_resp]
    call    buf_reset
    mov     rdi, rbx
    lea     rsi, [m_put]
    mov     rdx, [path_buf + buf_t.data]
    lea     rcx, [cmds_json]
    mov     rdi, rbx
    mov     rsi, rdx
    ; method = PUT (string), path, body, len, resp
    mov     rax, [path_buf + buf_t.data]
    mov     [rsp + 24], rax
    lea     rdi, [cmds_json]
    call    pg_strlen
    mov     r8, rax                 ; body length
    mov     rdi, rbx                ; bot
    lea     rsi, [m_put]            ; method
    mov     rdx, [rsp + 24]         ; path
    lea     rcx, [cmds_json]        ; body
    lea     r9, [cb_resp]           ; response buffer
    call    bot_rest_perform
    mov     [rsp + 32], rax
    ; Only 2xx means Discord accepted the command registration.
    cmp     qword [rsp + 32], 200
    jl      .reg_failed
    cmp     qword [rsp + 32], 300
    jl      .reg_success

.reg_failed:
    ; Log raw HTTP response headers (separate from response body).
    mov     rax, [rbx + bot_ctx.rest]
    test    rax, rax
    jz      .reg_no_headers
    lea     rdi, [rax + rest_client.hdrbuf]
    xor     esi, esi
    call    buf_append_ch
    mov     rax, [rbx + bot_ctx.rest]
    mov     r8, [rax + rest_client.hdrbuf + buf_t.data]
    test    r8, r8
    jz      .reg_no_headers
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_hdr]
    xor     ecx, ecx
    xor     r9d, r9d
    call    pg_log
.reg_no_headers:
    ; Null-terminate response body for the logger's %s formatter.
    lea     rdi, [cb_resp]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_reg]
    mov     rcx, [rsp + 32]
    mov     r8, [cb_resp + buf_t.data]
    test    r8, r8
    jnz     .reg_log_error
    lea     r8, [e_appid]
.reg_log_error:
    xor     r9d, r9d
    call    pg_log
    jmp     .out

.reg_success:
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_reg]
    mov     rcx, [rsp + 32]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
.out:
    lea     rdi, [me_resp]
    call    buf_free
    lea     rdi, [path_buf]
    call    buf_free
    lea     rdi, [cb_resp]
    call    buf_free
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_send_cb(bot rdi, id rsi, token rdx, payload_json rcx)
; (K=3, sub 24)
; -----------------------------------------------------------------------------
inter_send_cb:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     rbx, rdi                ; bot
    mov     r12, rsi                ; id
    mov     r13, rdx                ; token
    mov     [rsp], rcx              ; payload
    lea     rdi, [path_buf]
    call    buf_reset
    lea     rdi, [path_buf]
    lea     rsi, [p_cb_fmt]
    mov     rdx, r12
    mov     rcx, r13
    call    buf_printf
    lea     rdi, [path_buf]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [cb_resp]
    call    buf_reset
    mov     rdi, rbx
    mov     rsi, [path_buf + buf_t.data]
    mov     rdx, [rsp]

    ; TEMP diagnostic: print callback JSON body only (never the URL/token).
    mov     rdi, rdx
    call    pg_strlen
    mov     [rsp + 8], rax
    mov     rsi, [rsp]
    mov     rdx, [rsp + 8]
    cmp     rdx, 4096
    jbe     .diag_body_len_ok
    mov     edx, 4096
.diag_body_len_ok:
    test    rsi, rsi
    jz      .diag_body_done
    test    rdx, rdx
    jz      .diag_body_done
    mov     eax, 1
    mov     edi, 2
    syscall
    mov     byte [rsp + 16], 10
    mov     eax, 1
    mov     edi, 2
    lea     rsi, [rsp + 16]
    mov     edx, 1
    syscall
.diag_body_done:
    mov     rdi, rbx
    mov     rsi, [path_buf + buf_t.data]
    mov     rdx, [rsp]
    lea     rcx, [cb_resp]
    call    bot_rest_post_json

    ; TEMP: print Discord's error response body, never the callback URL.
    cmp     rax, 400
    jl      .cb_status_check
    mov     [rsp + 8], rax
    mov     rsi, [cb_resp + buf_t.data]
    mov     rdx, [cb_resp + buf_t.len]
    test    rsi, rsi
    jz      .cb_body_done
    test    rdx, rdx
    jz      .cb_body_done
    cmp     rdx, 4096
    jbe     .cb_body_write
    mov     edx, 4096
.cb_body_write:
    mov     eax, 1
    mov     edi, 2
    syscall
    mov     byte [rsp + 16], 10
    mov     eax, 1
    mov     edi, 2
    lea     rsi, [rsp + 16]
    mov     edx, 1
    syscall
.cb_body_done:
    mov     rax, [rsp + 8]
.cb_status_check:
    cmp     rax, 200
    jl      .warn
    cmp     rax, 300
    jl      .out
.warn:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_cb]
    mov     rcx, rax
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_reply(bot rdi, id rsi, token rdx, data_json rcx)
;   payload = {"type":4,"data":DATA}
; Frame: [rsp] bot... (K=3, sub 40)
; -----------------------------------------------------------------------------
global inter_reply
inter_reply:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     [rsp], rcx

    ; Build {"type":4,"data":DATA} without printf.
    lea     rdi, [cb_payload]
    call    buf_reset

    lea     rdi, [cb_payload]
    lea     rsi, [j_type4_prefix]
    call    buf_append_str

    lea     rdi, [cb_payload]
    mov     rdi, [rsp]
    call    pg_strlen
    mov     rdx, rax
    lea     rdi, [cb_payload]
    mov     rsi, [rsp]
    call    buf_append

    lea     rdi, [cb_payload]
    lea     rsi, [j_type4_suffix]
    call    buf_append_str

    lea     rdi, [cb_payload]
    xor     esi, esi
    call    buf_append_ch

    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    mov     rcx, [cb_payload + buf_t.data]
    call    inter_send_cb

    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_defer(bot rdi, id rsi, token rdx)
; -----------------------------------------------------------------------------
global inter_defer
inter_defer:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rcx, [j_type5]
    call    inter_send_cb
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_ack_component(bot rdi, id rsi, token rdx)
; -----------------------------------------------------------------------------
global inter_ack_component
inter_ack_component:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    lea     rcx, [j_type6]
    call    inter_send_cb
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_update_now_playing(player rdi)
;   PATCH /channels/{ch}/messages/{msg} with the embed.
; Frame: [rsp] player, [rsp+8] vc state, [rsp+16] color, [rsp+24] title.
; (K=3, sub 40)
; -----------------------------------------------------------------------------
global inter_update_now_playing
inter_update_now_playing:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40
    mov     rbx, rdi
    cmp     qword [rbx + player.channel_id], 0
    je      .out
    ; ---- build embed json into np_buf ----
    lea     rdi, [np_buf]
    call    buf_reset
    mov     rax, [rbx + player.current]
    test    rax, rax
    jz      .nothing
    mov     rcx, 3066993             ; green
    cmp     qword [rbx + player.playing], 2
    jne     .col_ok
    mov     rcx, 15844367            ; orange (paused)
.col_ok:
    mov     [rsp + 16], rcx
    mov     rax, [rbx + player.current]
    mov     rax, [rax + track_t.title]
    test    rax, rax
    jnz     .t_ok
    lea     rax, [s_unk]
.t_ok:
    mov     [rsp + 24], rax
    mov     rax, [rbx + player.current]
    mov     r12, [rax + track_t.requester]
    test    r12, r12
    jnz     .r_ok
    lea     r12, [s_unk]
.r_ok:
    lea     rdi, [np_buf]
    lea     rsi, [np_fmt]
    mov     rdx, [rsp + 24]          ; title
    mov     rcx, [rsp + 16]          ; color
    mov     r8, r12                  ; requester
    mov     r9, [rbx + player.volume]
    sub     rsp, 16
    mov     rax, [rbx + player.queue + queue_t.count]
    mov     [rsp], rax
    mov     qword [rsp + 8], 0
    call    buf_printf
    add     rsp, 16
    lea     rdi, [np_buf]
    xor     esi, esi
    call    buf_append_ch
    jmp     .have_json
.nothing:
    lea     rdi, [np_buf]
    lea     rsi, [np_nothing]
    call    buf_append_str
    lea     rdi, [np_buf]
    xor     esi, esi
    call    buf_append_ch
    cmp     qword [rbx + player.msg_id], 0
    je      .out                     ; nothing playing and no panel yet
.have_json:
    ; ---- build path ----
    mov     rdi, [rbx + player.channel_id]
    lea     rsi, [idbuf1]
    call    u64str
    lea     rdi, [path_buf]
    call    buf_reset
    cmp     qword [rbx + player.msg_id], 0
    je      .post_msg
    mov     rdi, [rbx + player.msg_id]
    lea     rsi, [idbuf2]
    call    u64str
    lea     rdi, [path_buf]
    lea     rsi, [p_chmsg_fmt]
    mov     rdx, idbuf1
    lea     rcx, [idbuf2]
    call    buf_printf
    jmp     .path_done
.post_msg:
    lea     rdi, [path_buf]
    lea     rsi, [p_ch_fmt]
    mov     rdx, idbuf1
    call    buf_printf
.path_done:
    lea     rdi, [path_buf]
    xor     esi, esi
    call    buf_append_ch
    ; ---- send ----
    cmp     qword [rbx + player.msg_id], 0
    je      .do_post
    mov     rax, [rbx + player.bot]
    mov     rdi, rax
    mov     rsi, [path_buf + buf_t.data]
    mov     rdx, [np_buf + buf_t.data]
    lea     rcx, [cb_resp]
    call    bot_rest_patch_json
    jmp     .out
.do_post:
    mov     rax, [rbx + player.bot]
    mov     rdi, rax
    mov     rsi, [path_buf + buf_t.data]
    mov     rdx, [np_buf + buf_t.data]
    lea     rcx, [cb_resp]
    call    bot_rest_post_json
    ; capture message id
    lea     rdi, [cb_resp]
    call    arena_create
    mov     r12, rax
    mov     rdi, r12
    mov     rsi, [cb_resp + buf_t.data]
    test    rsi, rsi
    jz      .no_msgid
    mov     rdx, [cb_resp + buf_t.len]
    call    json_parse
    test    rax, rax
    jz      .no_msgid
    mov     rdi, rax
    lea     rsi, [k_id]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_msgid
    mov     rdi, rax
    call    dec_str_u64
    mov     [rbx + player.msg_id], rax
.no_msgid:
    mov     rdi, r12
    call    arena_destroy
.out:
    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: dec_str_u64(cstr rdi) -> u64
dec_str_u64:
    push    rbp
    mov     rbp, rsp
    xor     rax, rax
    xor     rcx, rcx
.l:
    movzx   edx, byte [rdi + rcx]
    cmp     dl, '0'
    jb      .d
    cmp     dl, '9'
    ja      .d
    imul    rax, rax, 10
    sub     edx, '0'
    add     rax, rdx
    inc     rcx
    jmp     .l
.d:
    pop     rbp
    ret

section .bss
alignb 16
idbuf1:  resb 32
idbuf2:  resb 32

section .rodata
p_chmsg_fmt: db "/channels/%s/messages/%s", 0
p_ch_fmt:    db "/channels/%s/messages", 0

section .text
; internal: u64str(value rdi, out32 rsi)
u64str:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 24
    mov     rbx, rsi
    mov     rsi, rbx
    mov     rdi, rdi                ; value
    ; pg_u64_to_dec(v rdi, out rsi)
    call    pg_u64_to_dec
    ; NUL-terminate at rax
    mov     byte [rbx + rax], 0
    add     rsp, 24
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void inter_handle(bot rdi, gw rsi, jval* inter rdx)
;   Parses the interaction and calls cmd_dispatch with an inter_ctx.
; Frame: [rsp] bot, [rsp+8] gw, [rsp+16] inter, [rsp+24] ctx, [rsp+32] d,
;        [rsp+40] data, [rsp+48] member.
; (K=3, sub 64)
; -----------------------------------------------------------------------------
global inter_handle
inter_handle:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 72
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    ; ctx = zalloc(INTER_CTX_SIZE)
    mov     rdi, INTER_CTX_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .out
    mov     [rsp + 24], rax
    mov     rbx, rax
    mov     rax, [rsp]
    mov     [rbx + inter_ctx.bot], rax
    mov     rax, [rsp + 8]
    mov     [rbx + inter_ctx.gw], rax
    ; id / token
    mov     rdi, [rsp + 16]
    lea     rsi, [k_id]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     [rbx + inter_ctx.id], rax
    mov     rdi, [rsp + 16]
    lea     rsi, [k_token]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     [rbx + inter_ctx.token], rax
    ; guild / channel ids (strings -> u64)
    mov     rdi, [rsp + 16]
    lea     rsi, [k_guild]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_guild
    mov     rdi, rax
    call    dec_str_u64
    mov     [rbx + inter_ctx.guild_id], rax
.no_guild:
    mov     rdi, [rsp + 16]
    lea     rsi, [k_chan]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_chan
    mov     rdi, rax
    call    dec_str_u64
    mov     [rbx + inter_ctx.channel_id], rax
.no_chan:
    ; type: 2 = command, 3 = component
    mov     rdi, [rsp + 16]
    lea     rsi, [k_type]
    call    json_obj_get
    mov     rdi, rax
    mov     esi, 2
    call    json_get_u64
    mov     r12, rax
    ; member.user.id + name
    mov     rdi, [rsp + 16]
    lea     rsi, [k_member]
    call    json_obj_get
    mov     [rsp + 48], rax
    test    rax, rax
    jz      .no_member
    mov     rdi, rax
    lea     rsi, [k_user]
    call    json_obj_get
    mov     [rsp + 40], rax
    test    rax, rax
    jz      .no_member
    mov     rdi, rax
    lea     rsi, [k_id]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_member
    mov     rdi, rax
    call    dec_str_u64
    mov     [rbx + inter_ctx.user_id], rax
    ; display name
    mov     rdi, [rsp + 40]
    lea     rsi, [k_username]
    call    json_obj_get
    mov     rdi, rax
    lea     rsi, [s_unk]
    call    json_get_str
    mov     [rbx + inter_ctx.user_name], rax
    ; Look up the invoking user's cached voice channel.
    mov     rdi, [rbx + inter_ctx.guild_id]
    mov     rsi, [rbx + inter_ctx.user_id]
    call    bot_voice_lookup
    mov     [rbx + inter_ctx.voice_ch], rax
.no_member:
    ; data: name / value / custom_id
    mov     rdi, [rsp + 16]
    lea     rsi, [k_data]
    call    json_obj_get
    mov     [rsp + 32], rax
    test    rax, rax
    jz      .dispatch
    mov     rdi, rax
    lea     rsi, [k_name]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     [rbx + inter_ctx.name], rax
    mov     rdi, [rsp + 32]
    lea     rsi, [k_custom_id]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     [rbx + inter_ctx.custom_id], rax
    ; options[0].value
    mov     rdi, [rsp + 32]
    lea     rsi, [k_options]
    call    json_obj_get
    test    rax, rax
    jz      .dispatch
    mov     rdi, rax
    xor     esi, esi
    call    json_arr_get
    test    rax, rax
    jz      .dispatch
    mov     rdi, rax
    lea     rsi, [k_value]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     [rbx + inter_ctx.value], rax
.dispatch:
    mov     rdi, rbx
    mov     rsi, r12                ; interaction type
    call    cmd_dispatch
    mov     rdi, [rsp + 24]
    call    pg_free
.out:
    add     rsp, 72
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
m_put: db "PUT", 0
