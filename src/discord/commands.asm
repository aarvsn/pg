; -----------------------------------------------------------------------------
; commands.asm — interaction dispatch by command name / button custom id.
;
;   void cmd_dispatch(inter_ctx* ctx rdi, u64 itype rsi)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern inter_ack_component
extern inter_reply
extern cmd_play
extern cmd_pause
extern cmd_resume
extern cmd_skip
extern cmd_stop
extern cmd_queue
extern cmd_nowplaying
extern cmd_volume
extern cmd_leave
extern cmd_setup
extern cmd_help

section .rodata
m_mod:   db "commands", 0
w_unk:   db "unknown command", 0
n_play:  db "play", 0
n_pause: db "pause", 0
n_res:   db "resume", 0
n_skip:  db "skip", 0
n_stop:  db "stop", 0
n_queue: db "queue", 0
n_np:    db "nowplaying", 0
n_vol:   db "volume", 0
n_leave: db "leave", 0
n_setup: db "setup", 0
n_help:  db "help", 0
b_pause: db "pg:pause", 0
b_skip:  db "pg:skip", 0
b_stop:  db "pg:stop", 0
b_queue: db "pg:queue", 0
b_leave: db "pg:leave", 0

section .text

; internal: streq(rdi, rsi) -> 1/0
streq:
    push    rbp
    mov     rbp, rsp
    xor     rcx, rcx
.l:
    movzx   eax, byte [rdi + rcx]
    movzx   edx, byte [rsi + rcx]
    cmp     al, dl
    jne     .no
    test    al, al
    jz      .yes
    inc     rcx
    jmp     .l
.no:
    xor     eax, eax
    pop     rbp
    ret
.yes:
    mov     eax, 1
    pop     rbp
    ret

; internal: route(ctx rdi, handler rsi)
route:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    mov     rax, rsi
    mov     rdi, rdi
    call    rax
    add     rsp, 16
    pop     rbp
    ret

global cmd_dispatch
cmd_dispatch:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi                ; ctx
    mov     r12, rsi                ; itype
    ; component (3): ack first, then route by custom_id
    cmp     r12, 3
    jne     .command
    ; ack type 6
    mov     rdi, [rbx + inter_ctx.bot]
    mov     rsi, [rbx + inter_ctx.id]
    mov     rdx, [rbx + inter_ctx.token]
    call    inter_ack_component
    ; custom_id
    mov     rdi, [rbx + inter_ctx.custom_id]
    test    rdi, rdi
    jz      .out
    lea     rsi, [b_pause]
    call    streq
    test    eax, eax
    jnz     .do_pause
    mov     rdi, [rbx + inter_ctx.custom_id]
    lea     rsi, [b_skip]
    call    streq
    test    eax, eax
    jnz     .do_skip
    mov     rdi, [rbx + inter_ctx.custom_id]
    lea     rsi, [b_stop]
    call    streq
    test    eax, eax
    jnz     .do_stop
    mov     rdi, [rbx + inter_ctx.custom_id]
    lea     rsi, [b_queue]
    call    streq
    test    eax, eax
    jnz     .do_queue
    mov     rdi, [rbx + inter_ctx.custom_id]
    lea     rsi, [b_leave]
    call    streq
    test    eax, eax
    jnz     .do_leave
    jmp     .out
.command:
    mov     rdi, [rbx + inter_ctx.name]
    test    rdi, rdi
    jz      .out
    lea     rsi, [n_play]
    call    streq
    test    eax, eax
    jnz     .do_play
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_pause]
    call    streq
    test    eax, eax
    jnz     .do_pause
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_res]
    call    streq
    test    eax, eax
    jnz     .do_resume
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_skip]
    call    streq
    test    eax, eax
    jnz     .do_skip
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_stop]
    call    streq
    test    eax, eax
    jnz     .do_stop
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_queue]
    call    streq
    test    eax, eax
    jnz     .do_queue
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_np]
    call    streq
    test    eax, eax
    jnz     .do_np
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_vol]
    call    streq
    test    eax, eax
    jnz     .do_vol
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_leave]
    call    streq
    test    eax, eax
    jnz     .do_leave
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_setup]
    call    streq
    test    eax, eax
    jnz     .do_setup
    mov     rdi, [rbx + inter_ctx.name]
    lea     rsi, [n_help]
    call    streq
    test    eax, eax
    jnz     .do_help
    jmp     .out
.do_play:
    mov     rdi, rbx
    lea     rsi, [cmd_play]
    call    route
    jmp     .out
.do_pause:
    mov     rdi, rbx
    lea     rsi, [cmd_pause]
    call    route
    jmp     .out
.do_resume:
    mov     rdi, rbx
    lea     rsi, [cmd_resume]
    call    route
    jmp     .out
.do_skip:
    mov     rdi, rbx
    lea     rsi, [cmd_skip]
    call    route
    jmp     .out
.do_stop:
    mov     rdi, rbx
    lea     rsi, [cmd_stop]
    call    route
    jmp     .out
.do_queue:
    mov     rdi, rbx
    lea     rsi, [cmd_queue]
    call    route
    jmp     .out
.do_np:
    mov     rdi, rbx
    lea     rsi, [cmd_nowplaying]
    call    route
    jmp     .out
.do_vol:
    mov     rdi, rbx
    lea     rsi, [cmd_volume]
    call    route
    jmp     .out
.do_leave:
    mov     rdi, rbx
    lea     rsi, [cmd_leave]
    call    route
    jmp     .out
.do_setup:
    mov     rdi, rbx
    lea     rsi, [cmd_setup]
    call    route
    jmp     .out
.do_help:
    mov     rdi, rbx
    lea     rsi, [cmd_help]
    call    route
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret
