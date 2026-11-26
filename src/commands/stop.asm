; -----------------------------------------------------------------------------
; cmd_stop — /stop command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern queue_destroy
extern queue_init

section .rodata
m_ok: db "Stopped and cleared the queue.", 0
section .text
global cmd_stop
cmd_stop:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, [rbx + inter_ctx.guild_id]
    call    pl_find
    test    rax, rax
    jz      .none
    ; clear pending queue
    lea     rdi, [rax + player.queue]
    call    queue_destroy
    lea     rdi, [rax + player.queue]
    call    queue_init
    mov     qword [rax + player.skip_flag], 1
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
