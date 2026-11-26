; -----------------------------------------------------------------------------
; cmd_leave — /leave command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern pl_send_gateway_leave
extern pl_destroy

section .rodata
m_ok: db "Left the voice channel.", 0
section .text
global cmd_leave
cmd_leave:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, [rbx + inter_ctx.gw]
    mov     rsi, [rbx + inter_ctx.guild_id]
    call    pl_send_gateway_leave
    mov     rdi, [rbx + inter_ctx.guild_id]
    call    pl_destroy
    mov     rdi, rbx
    lea     rsi, [m_ok]
    call    inter_reply_text
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
