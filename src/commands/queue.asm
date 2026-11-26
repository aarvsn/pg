; -----------------------------------------------------------------------------
; cmd_queue — /queue command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern buf_reset
extern buf_printf
extern buf_append_str
extern buf_append_ch

section .rodata
m_empty: db "The queue is empty.", 0
s_now: db "**Now:** %s\\n", 0
s_nocur: db "**Nothing playing.**\\n", 0
s_item: db "%u. %s — %s\\n", 0
s_more: db "… and %u more", 0
j_queue: db `{"embeds":[{"title":"Queue","description":"%s","color":3066993}]}`, 0

section .bss
alignb 16
qbuf: resq 4
ebuf: resq 4
section .text
global cmd_queue
cmd_queue:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     rbx, rdi
    mov     rdi, [rbx + inter_ctx.guild_id]
    call    pl_find
    test    rax, rax
    jz      .none
    mov     r12, rax
    lea     rdi, [qbuf]
    call    buf_reset
    ; current
    mov     rax, [r12 + player.current]
    test    rax, rax
    jz      .no_current
    lea     rdi, [qbuf]
    lea     rsi, [s_now]
    mov     rdx, [rax + track_t.title]
    call    buf_printf
    jmp     .list
.no_current:
    lea     rdi, [qbuf]
    lea     rsi, [s_nocur]
    call    buf_append_str
.list:
    ; walk queue up to 10
    mov     r13, [r12 + player.queue + queue_t.head]
    xor     r14, r14
.l:
    test    r13, r13
    jz      .done
    cmp     r14, 10
    jae     .more
    lea     rdi, [qbuf]
    lea     rsi, [s_item]
    mov     rdx, r14
    add     rdx, 1
    mov     rcx, [r13 + track_t.title]
    mov     r8, [r13 + track_t.requester]
    call    buf_printf
    mov     r13, [r13 + track_t.next]
    inc     r14
    jmp     .l
.more:
    lea     rdi, [qbuf]
    lea     rsi, [s_more]
    mov     rdx, [r12 + player.queue + queue_t.count]
    sub     rdx, 10
    call    buf_printf
.done:
    lea     rdi, [qbuf]
    xor     esi, esi
    call    buf_append_ch
    ; embed reply
    lea     rdi, [ebuf]
    call    buf_reset
    lea     rdi, [ebuf]
    lea     rsi, [j_queue]
    mov     rdx, [qbuf + buf_t.data]
    call    buf_printf
    lea     rdi, [ebuf]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, [rbx + inter_ctx.bot]
    mov     rsi, [rbx + inter_ctx.id]
    mov     rdx, [rbx + inter_ctx.token]
    mov     rcx, [ebuf + buf_t.data]
    call    inter_reply
    jmp     .out
.none:
    mov     rdi, rbx
    lea     rsi, [m_empty]
    call    inter_reply_text
.out:
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
