; -----------------------------------------------------------------------------
; cmd_volume — /volume command handler.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_reply
extern inter_reply_text
extern pl_find
extern pl_get_or_create
extern db_save_guild_prefs
extern buf_reset
extern buf_printf
extern buf_append_ch

section .rodata
m_bad: db "Volume must be 0-150.", 0
j_vol: db `{"embeds":[{"title":"Volume","description":"Set to %u%%","color":3066993}]}`, 0

section .bss
alignb 16
vbuf: resq 4
section .text
global cmd_volume
cmd_volume:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     rdi, [rbx + inter_ctx.value]
    test    rdi, rdi
    jz      .bad
    call    dec_str_u64
    cmp     rax, 0
    jl      .bad
    cmp     rax, 150
    jbe     .clamp_ok
    mov     eax, 150
.clamp_ok:
    mov     r12, rax
    mov     rdi, [rbx + inter_ctx.guild_id]
    call    pl_find
    test    rax, rax
    jz      .none
    mov     [rax + player.volume], r12
    ; persist prefs
    mov     rcx, [rbx + inter_ctx.bot]
    mov     rdi, [rcx + bot_ctx.db]
    test    rdi, rdi
    jz      .reply
    mov     rsi, [rbx + inter_ctx.guild_id]
    mov     rdx, r12
    xor     ecx, ecx
    xor     r8d, r8d
    call    db_save_guild_prefs
    jmp     .reply
.none:
.reply:
    lea     rdi, [vbuf]
    call    buf_reset
    lea     rdi, [vbuf]
    lea     rsi, [j_vol]
    mov     rdx, r12
    call    buf_printf
    lea     rdi, [vbuf]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, [rbx + inter_ctx.bot]
    mov     rsi, [rbx + inter_ctx.id]
    mov     rdx, [rbx + inter_ctx.token]
    mov     rcx, [vbuf + buf_t.data]
    call    inter_reply
    jmp     .out
.bad:
    mov     rdi, rbx
    lea     rsi, [m_bad]
    call    inter_reply_text
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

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
