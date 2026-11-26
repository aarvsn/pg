; -----------------------------------------------------------------------------
; cmd_resume — /resume command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create

section .rodata
m_none: db "Nothing is playing.", 0
m_ok: db "Resumed.", 0
section .text
global cmd_resume
cmd_resume:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, [rbx + inter_ctx.guild_id]
    call    pl_find
    test    rax, rax
    jz      .none
    mov     rcx, rax
    cmp     qword [rcx + player.current], 0
    je      .none
    mov     qword [rcx + player.playing], 1
    jmp     .done
.none:
    mov     rdi, rbx
    lea     rsi, [m_none]
    call    inter_reply_text
    jmp     .out
.done:
    mov     rdi, rbx
    lea     rsi, [m_ok]
    call    inter_reply_text
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
