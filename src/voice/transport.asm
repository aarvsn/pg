; -----------------------------------------------------------------------------
; transport.asm — voice UDP transport: sockaddr build, IP discovery, keepalive.
;
;   u64  vc_sockaddr_build(void* out16 rdi, const char* ip rsi, u16 port dx)
;   i64  vc_ip_discovery(fd rdi, const void* addr rsi, u64 addrlen rdx,
;                         u32 ssrc ecx, char* out_ip r8, u64* out_port r9)
;         -> 0 / -1
;   i64  vc_udp_keepalive(fd rdi, const void* addr rsi, u64 addrlen rdx)
;         -> 0 / -1   (8-byte packet, LE type 0x9)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern sock_udp_send
extern sock_udp_recv
extern pg_log

%define AF_INET2         2

section .rodata
m_mod:  db "transport", 0
e_disc: db "ip discovery failed", 0
e_discfmt: db "ip discovery response malformed", 0

section .bss
alignb 16
disc_req:  resb 80
disc_resp: resb 80

section .text

; -----------------------------------------------------------------------------
; u64 vc_sockaddr_build(out rdi, ip rsi, port dx)
;   sockaddr_in: family u16(LE), port u16(BE), addr u32(LE), zero[8]
; -----------------------------------------------------------------------------
global vc_sockaddr_build
vc_sockaddr_build:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     word [rbx], AF_INET2
    mov     [rbx + 2], dh           ; port high (BE)
    mov     [rbx + 3], dl           ; port low
    ; parse dotted quad -> u32 LE at [rbx+4]
    xor     eax, eax                ; accumulated ip
    xor     rcx, rcx                ; byte index
    xor     r8d, r8d                ; octet
    xor     r9d, r9d                ; octet count
.p:
    movzx   edx, byte [r12 + rcx]
    cmp     dl, '.'
    je      .octet
    test    dl, dl
    je      .octet
    imul    r8d, r8d, 10
    sub     edx, '0'
    add     r8d, edx
    inc     rcx
    jmp     .p
.octet:
    ; store octet r8 into position r9
    mov     [rbx + 4 + r9], r8b
    inc     r9d
    xor     r8d, r8d
    cmp     r9d, 4
    jae     .done
    ; skip the dot
    cmp     byte [r12 + rcx], 0
    je      .done
    inc     rcx
    jmp     .p
.done:
    ; zero sin_zero
    mov     qword [rbx + 8], 0
    mov     rax, 16
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 vc_ip_discovery(fd rdi, addr rsi, addrlen rdx, ssrc ecx,
;                     out_ip r8, out_port r9)
; Frame: [rsp] fd... locals; (K=3, sub 56)
; -----------------------------------------------------------------------------
global vc_ip_discovery
vc_ip_discovery:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     rbx, rdi                ; fd
    mov     r12, rsi                ; addr
    mov     r13, rdx                ; addrlen
    mov     [rsp], rcx              ; ssrc
    mov     [rsp + 8], r8           ; out_ip
    mov     [rsp + 16], r9          ; out_port
    ; build request: 74 bytes
    lea     rdi, [disc_req]
    xor     eax, eax
    mov     ecx, 10
.z:
    mov     [rdi], rax
    add     rdi, 8
    dec     ecx
    jnz     .z
    mov     word [disc_req], 0x0001              ; type 1 (BE)
    mov     word [disc_req + 2], 0x0046          ; length 70 (BE)
    mov     eax, [rsp]
    bswap   eax
    mov     [disc_req + 4], eax                  ; ssrc BE
    ; send
    mov     rdi, rbx
    lea     rsi, [disc_req]
    mov     rdx, 74
    mov     rcx, r12
    mov     r8, r13
    call    sock_udp_send
    cmp     rax, 74
    jl      .fail
    ; receive loop (a few attempts; response is 74 bytes, type 2)
    mov     qword [rsp + 24], 5
.retry:
    mov     rdi, rbx
    lea     rsi, [disc_resp]
    mov     rdx, 80
    mov     ecx, 3000
    call    sock_udp_recv
    cmp     rax, 74
    jl      .retry_less
    ; verify type 2 (BE at [0..2))
    cmp     word [disc_resp], 0x0002
    jne     .retry_less
    jmp     .got
.retry_less:
    dec     qword [rsp + 24]
    jnz     .retry
    jmp     .fail
.got:
    ; ip = ascii at [8] until NUL
    mov     rdi, [rsp + 8]
    test    rdi, rdi
    jz      .no_ip
    lea     rsi, [disc_resp + 8]
    xor     rcx, rcx
.ipl:
    cmp     rcx, 63
    jae     .ipd
    movzx   eax, byte [rsi + rcx]
    test    al, al
    jz      .ipd
    mov     [rdi + rcx], al
    inc     rcx
    jmp     .ipl
.ipd:
    mov     byte [rdi + rcx], 0
.no_ip:
    ; port = BE u16 at offset 72
    mov     rcx, [rsp + 16]
    test    rcx, rcx
    jz      .no_port
    movzx   eax, word [disc_resp + 72]
    rol     ax, 8
    movzx   eax, ax
    mov     [rcx], rax
.no_port:
    xor     eax, eax
    jmp     .out
.fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_disc]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
.out:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 vc_udp_keepalive(fd rdi, addr rsi, addrlen rdx)
; -----------------------------------------------------------------------------
global vc_udp_keepalive
vc_udp_keepalive:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 24
    mov     rbx, rdi                ; fd
    mov     [rsp], rsi              ; addr
    mov     [rsp + 8], rdx          ; addrlen
    mov     qword [rsp + 16], 9     ; 8-byte keepalive: LE u32 0x9 + zeros
    mov     rdi, rbx
    lea     rsi, [rsp + 16]
    mov     edx, 8
    mov     rcx, [rsp]
    mov     r8, [rsp + 8]
    call    sock_udp_send
    cmp     rax, 8
    jl      .fail
    xor     eax, eax
    jmp     .out
.fail:
    mov     rax, -1
.out:
    add     rsp, 24
    pop     rbx
    pop     rbp
    ret
