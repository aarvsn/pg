%include "pg.inc"
default rel
extern net_connect_tcp
extern close
extern exit
section .rodata
host: db "localhost", 0
msg_ok: db "CONNECT OK fd=", 0
msg_fail: db "CONNECT FAIL", 10, 0
section .text
global main
main:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    lea     rdi, [host]
    mov     esi, 8443
    mov     rdx, 15000
    call    net_connect_tcp wrt ..plt
    mov     r12, rax
    test    rax, rax
    js      .fail
    ; success: print "CONNECT OK fd=<num>\n"
    mov     rax, 1
    mov     rdi, 2
    lea     rsi, [msg_ok]
    mov     rdx, 14
    syscall
    ; convert fd to decimal
    mov     rdi, r12
    sub     rsp, 32
    mov     rcx, 19
    lea     rsi, [rsp + 19]
    mov     byte [rsi], 10
.d: mov     rax, rdi
    xor     rdx, rdx
    mov     rcx, 10
    div     rcx
    add     dl, '0'
    dec     rsi
    mov     [rsi], dl
    mov     rdi, rax
    test    rax, rax
    jnz     .d
    ; write the number + newline
    mov     rdx, rsp
    add     rdx, 20
    sub     rdx, rsi
    mov     rax, 1
    mov     rdi, 2
    syscall
    add     rsp, 32
    mov     rdi, r12
    call    close wrt ..plt
    xor     eax, eax
    jmp     .out
.fail:
    mov     rax, 1
    mov     rdi, 2
    lea     rsi, [msg_fail]
    mov     rdx, 13
    syscall
    mov     eax, 1
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
