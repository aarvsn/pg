; -----------------------------------------------------------------------------
; cmd_help — /help command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create

section .rodata
m_help: db "PG — pure-assembly Discord music bot. Commands: /play <query> — queue a track (YouTube URL/ID/search or direct media URL); /pause, /resume, /skip, /stop, /queue — list, /nowplaying — panel with buttons, /volume <0-150>, /leave, /setup — bind this text channel, /help.", 0
section .text
global cmd_help
cmd_help:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, rbx
    lea     rsi, [m_help]
    call    inter_reply_text
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
