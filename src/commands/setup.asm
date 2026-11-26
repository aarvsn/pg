; -----------------------------------------------------------------------------
; cmd_setup — /setup command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern db_save_guild_config

section .rodata
m_ok: db "This channel is now the music channel.", 0
section .text
global cmd_setup
cmd_setup:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rax, [rbx + inter_ctx.bot]
    mov     rdi, [rax + bot_ctx.db]
    test    rdi, rdi
    jz      .reply
    mov     rsi, [rbx + inter_ctx.guild_id]
    mov     rdx, [rbx + inter_ctx.channel_id]
    xor     ecx, ecx
    xor     r8d, r8d
    call    db_save_guild_config
.reply:
    mov     rdi, rbx
    lea     rsi, [m_ok]
    call    inter_reply_text
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
