; -----------------------------------------------------------------------------
; cmd_nowplaying — /nowplaying command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern inter_update_now_playing

section .rodata
m_ok: db "Now playing panel refreshed.", 0
section .text
global cmd_nowplaying
cmd_nowplaying:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, [rbx + inter_ctx.guild_id]
    call    pl_find
    test    rax, rax
    jz      .none
    ; force a fresh panel
    mov     rax, [rax + player.bot]
    mov     rax, [rax + bot_ctx.db]
    ; (msg reset below via pl ptr)
    mov     rcx, [rbx + inter_ctx.guild_id]
    call    pl_find
    mov     qword [rax + player.msg_id], 0
    mov     rdi, rax
    call    inter_update_now_playing
    jmp     .done
.none:
.done:
    mov     rdi, rbx
    lea     rsi, [m_ok]
    call    inter_reply_text
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
