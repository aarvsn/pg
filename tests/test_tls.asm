%include "pg.inc"
default rel
extern tls_global_init
extern tls_add_ca
extern net_connect_tcp
extern tls_connect
extern tls_read
extern tls_write
extern tls_shutdown
extern tls_free
extern close
extern exit
section .rodata
host: db "localhost", 0
req: db "GET /api/v10/gateway HTTP/1.1", 13, 10, "Host: localhost", 13, 10, "Connection: close", 13, 10, 13, 10
req_len equ $ - req
m1: db "TLS INIT OK", 10, 0
m2: db "TCP OK", 10, 0
m3: db "TLS OK", 10, 0
m4: db "WRITE OK", 10, 0
mfail: db "FAIL", 10, 0
ca_file: db "/tmp/tlssrv/cert.pem", 0
section .text
global main
main:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    call    tls_global_init
    test    eax, eax
    jz      .t1
    jmp     .fail
.t1:mov     rax, 1
    mov     rdi, 2
    lea     rsi, [m1]
    mov     rdx, 12
    syscall
    lea     rdi, [ca_file]
    call    tls_add_ca
    lea     rdi, [host]
    mov     esi, 8443
    mov     rdx, 15000
    call    net_connect_tcp wrt ..plt
    test    rax, rax
    js      .fail
    mov     r12, rax
    mov     rax, 1
    mov     rdi, 2
    lea     rsi, [m2]
    mov     rdx, 7
    syscall
    lea     rdi, [host]
    mov     rsi, r12
    call    tls_connect wrt ..plt
    test    rax, rax
    jz      .fail
    mov     rbx, rax
    mov     rax, 1
    mov     rdi, 2
    lea     rsi, [m3]
    mov     rdx, 7
    syscall
    mov     rdi, rbx
    lea     rsi, [req]
    mov     rdx, req_len
    call    tls_write wrt ..plt
    cmp     rax, -2
    je      .wr
    test    rax, rax
    js      .fail
.wr:mov     rax, 1
    mov     rdi, 2
    lea     rsi, [m4]
    mov     rdx, 9
    syscall
    ; read response
.rd:mov     rdi, rbx
    lea     rsi, [rsp]
    mov     edx, 512
    call    tls_read wrt ..plt
    test    rax, rax
    jle     .done
    mov     rax, 1
    mov     rdi, 2
    lea     rsi, [rsp]
    mov     rdx, rax
    mov     rdx, 512
    cmp     rdx, 512
    ; write what we got
    mov     rax, 1
    mov     rdi, 1
    lea     rsi, [rsp]
    syscall
    jmp     .rd
.done:
    mov     rdi, rbx
    call    tls_shutdown wrt ..plt
    mov     rdi, rbx
    call    tls_free wrt ..plt
    mov     rdi, r12
    call    close wrt ..plt
    xor     eax, eax
    jmp     .out
.fail:
    mov     rax, 1
    mov     rdi, 2
    lea     rsi, [mfail]
    mov     rdx, 6
    syscall
    mov     eax, 1
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
