; -----------------------------------------------------------------------------
; socket.asm — TCP/UDP socket primitives with timeouts.
; Raw Linux syscalls for socket ops; glibc getaddrinfo for DNS (thread-safe).
;
; All fds are blocking after connect; SO_RCVTIMEO/SO_SNDTIMEO are set to
; SOCK_IO_TIMEOUT_MS so a wedged peer cannot hang the bot forever.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern getaddrinfo
extern freeaddrinfo

; ---- syscall numbers (x86-64) -----------------------------------------------
%define SYS_read          0
%define SYS_write         1
%define SYS_close         3
%define SYS_poll          7
%define SYS_socket        41
%define SYS_connect       42
%define SYS_sendto        44
%define SYS_recvfrom      45
%define SYS_getsockname   51
%define SYS_bind          49
%define SYS_setsockopt    54
%define SYS_getsockopt    55
%define SYS_clock_gettime 228
%define SYS_fcntl         72
%define SYS_nanosleep     35

; ---- socket constants --------------------------------------------------------
%define AF_UNSPEC         0
%define AF_INET6          10
%define IPPROTO_TCP       6
%define TCP_NODELAY       1
%define SO_ERROR          4
%define SO_RCVTIMEO       20
%define SO_SNDTIMEO       21
%define POLLIN_SET        0x001
%define POLLOUT_SET       0x004
%define POLLERR_SET       0x008
%define POLLHUP_SET       0x010
%define MSG_NOSIGNAL_FLG  0x4000
%define EINTR_ERR         4
%define EAGAIN_ERR        11
%define EINPROGRESS_ERR   115

; struct addrinfo (glibc, x86-64) — 48 bytes
%define AI_FLAGS          0
%define AI_FAMILY         4
%define AI_SOCKTYPE       8
%define AI_PROTOCOL       12
%define AI_ADDRLEN        16
%define AI_ADDR           24
%define AI_CANONNAME      32
%define AI_NEXT           40
%define AI_SIZEOF         48
%define AI_ADDRCONFIG     0x0020

%define SOCK_IO_TIMEOUT_MS 15000

; pollfd: fd(i32) events(i16) revents(i16)

section .text

; -----------------------------------------------------------------------------
; u64 pg_now_ms() — CLOCK_MONOTONIC milliseconds.
; -----------------------------------------------------------------------------
global pg_now_ms
pg_now_ms:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    mov     edi, CLOCK_MONOTONIC
    mov     rsi, rsp
    mov     eax, SYS_clock_gettime
    syscall
    mov     r8, [rsp]                ; sec
    imul    r8, r8, 1000
    mov     rax, [rsp + 8]           ; nsec
    xor     edx, edx
    mov     r9, 1000000
    div     r9                       ; rax = nsec / 1e6
    add     rax, r8
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void pg_sleep_ms(u64 ms) — nanosleep.
; -----------------------------------------------------------------------------
global pg_sleep_ms
pg_sleep_ms:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 32
    mov     rax, rdi
    xor     rdx, rdx
    mov     rsi, 1000
    div     rsi                        ; rax = sec, rdx = rem ms
    mov     [rsp], rax
    mov     rax, rdx
    imul    rax, rax, 1000000
    mov     [rsp + 8], rax
    mov     rdi, rsp
    xor     esi, esi
    mov     eax, SYS_nanosleep
    syscall
    add     rsp, 32
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i32 sock_poll(i64 fd, i32 events, i64 timeout_ms)
;   Returns revents (>=0), or -1 on poll error. timeout_ms < 0 = infinite.
; -----------------------------------------------------------------------------
global sock_poll
sock_poll:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    mov     [rsp], edi               ; fd
    mov     [rsp + 4], si            ; events
    mov     word [rsp + 6], 0
    mov     r8, rdx                  ; timeout
    mov     rdi, rsp                 ; pollfd*
    mov     esi, 1
    mov     rdx, r8
    mov     eax, SYS_poll
    syscall
    test    rax, rax
    js      .err
    movzx   eax, word [rsp + 6]
    jmp     .out
.err:
    mov     eax, -1
.out:
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: apply O_NONBLOCK flag — rdi = fd, esi = 1 set / 0 clear. ret 0/-1.
; -----------------------------------------------------------------------------
sock_set_nb:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi                 ; fd
    mov     r12d, esi                ; enable flag (survives syscall)
    mov     edi, ebx
    mov     esi, F_GETFL
    xor     edx, edx
    mov     eax, SYS_fcntl
    syscall
    test    eax, eax
    js      .fail
    mov     r8d, eax
    test    r12d, r12d
    jz      .clear
    or      r8d, O_NONBLOCK
    jmp     .set
.clear:
    and     r8d, 0xFFFFF7FF          ; ~O_NONBLOCK (O_NONBLOCK = 0x800)
.set:
    mov     edi, ebx
    mov     esi, F_SETFL
    mov     edx, r8d
    mov     eax, SYS_fcntl
    syscall
    test    eax, eax
    js      .fail
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, -1
.out:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 sock_tcp_connect(const char* host, const char* port, u64 timeout_ms)
;   Connect with timeout; TCP_NODELAY + 15s io timeouts. Returns fd or -1.
; Frame: [rsp+0..47] hints, [rsp+48] result*, [rsp+56] one(i32),
;        [rsp+64] pollfd, [rsp+72] err(i32), [rsp+76] errlen(i32),
;        [rsp+80..95] timeval. sub 104 (8 mod 16 keeps calls aligned).
; -----------------------------------------------------------------------------
global sock_tcp_connect
sock_tcp_connect:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 104
    mov     rbx, rdi                 ; host
    mov     r12, rsi                 ; port
    mov     r15, rdx                 ; timeout_ms
    ; zero hints
    lea     rdi, [rsp]
    mov     ecx, 6
    xor     eax, eax
.zhints:
    mov     [rdi], rax
    add     rdi, 8
    dec     ecx
    jnz     .zhints
    mov     dword [rsp + AI_SOCKTYPE], SOCK_STREAM
    mov     dword [rsp + AI_FLAGS], AI_ADDRCONFIG
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rsp]
    lea     rcx, [rsp + 48]
    call    getaddrinfo wrt ..plt
    test    eax, eax
    jnz     .fail
    mov     r13, [rsp + 48]          ; addrinfo list
.try:
    test    r13, r13
    jz      .noaddr
    ; fd = socket(family, socktype, 0)
    mov     edi, [r13 + AI_FAMILY]
    mov     esi, [r13 + AI_SOCKTYPE]
    xor     edx, edx
    mov     eax, SYS_socket
    syscall
    cmp     rax, 0
    jl      .next
    mov     r14, rax
    ; nonblocking for connect
    mov     rdi, r14
    mov     esi, 1
    call    sock_set_nb
    test    eax, eax
    js      .closenext
    ; connect
    mov     rdi, r14
    mov     rsi, [r13 + AI_ADDR]
    mov     edx, [r13 + AI_ADDRLEN]
    mov     eax, SYS_connect
    syscall
    test    rax, rax
    jz      .connected
    cmp     rax, -EINPROGRESS_ERR
    jne     .closenext
    ; poll for writability
    mov     [rsp + 64], r14d
    mov     word [rsp + 68], POLLOUT_SET
    mov     word [rsp + 70], 0
    lea     rdi, [rsp + 64]
    mov     esi, 1
    mov     rdx, r15
    mov     eax, SYS_poll
    syscall
    cmp     rax, 1
    jne     .closenext
    ; SO_ERROR must be 0
    mov     dword [rsp + 72], 0
    mov     dword [rsp + 76], 4
    mov     edi, r14d
    mov     esi, SOL_SOCKET
    mov     edx, SO_ERROR
    lea     r10, [rsp + 72]
    lea     r8, [rsp + 76]
    mov     eax, SYS_getsockopt
    syscall
    cmp     rax, 0
    jl      .closenext
    cmp     dword [rsp + 72], 0
    jne     .closenext
.connected:
    ; back to blocking
    mov     rdi, r14
    xor     esi, esi
    call    sock_set_nb
    ; TCP_NODELAY
    mov     dword [rsp + 56], 1
    mov     edi, r14d
    mov     esi, IPPROTO_TCP
    mov     edx, TCP_NODELAY
    lea     r10, [rsp + 56]
    mov     r8d, 4
    mov     eax, SYS_setsockopt
    syscall
    ; SO_RCVTIMEO / SO_SNDTIMEO
    mov     qword [rsp + 80], 15
    mov     qword [rsp + 88], 0
    mov     edi, r14d
    mov     esi, SOL_SOCKET
    mov     edx, SO_RCVTIMEO
    lea     r10, [rsp + 80]
    mov     r8d, 16
    mov     eax, SYS_setsockopt
    syscall
    mov     edi, r14d
    mov     esi, SOL_SOCKET
    mov     edx, SO_SNDTIMEO
    lea     r10, [rsp + 80]
    mov     r8d, 16
    mov     eax, SYS_setsockopt
    syscall
    ; done
    mov     rdi, [rsp + 48]
    call    freeaddrinfo wrt ..plt
    mov     rax, r14
    jmp     .out
.closenext:
    mov     edi, r14d
    mov     eax, SYS_close
    syscall
.next:
    mov     r13, [r13 + AI_NEXT]
    jmp     .try
.noaddr:
    mov     rdi, [rsp + 48]
    call    freeaddrinfo wrt ..plt
.fail:
    mov     rax, -1
.out:
    add     rsp, 104
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 sock_udp_open() — UDP socket bound to 0.0.0.0:0. Returns fd or -1.
; -----------------------------------------------------------------------------
global sock_udp_open
sock_udp_open:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16                  ; sockaddr_in
    mov     edi, AF_INET
    mov     esi, SOCK_DGRAM
    xor     edx, edx
    mov     eax, SYS_socket
    syscall
    cmp     rax, 0
    jl      .fail
    mov     r8, rax                  ; fd
    mov     word [rsp], AF_INET
    mov     word [rsp + 2], 0        ; port 0 (any)
    mov     dword [rsp + 4], 0       ; INADDR_ANY
    mov     qword [rsp + 8], 0
    mov     rdi, r8
    lea     rsi, [rsp]
    mov     edx, 16
    mov     eax, SYS_bind
    syscall
    test    rax, rax
    js      .closefail
    mov     rax, r8
    jmp     .out
.closefail:
    mov     edi, r8d
    mov     eax, SYS_close
    syscall
.fail:
    mov     rax, -1
.out:
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 sock_udp_port(i64 fd) — local UDP port (host order), or -1.
; -----------------------------------------------------------------------------
global sock_udp_port
sock_udp_port:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 32                  ; sockaddr_in + len
    mov     word [rsp + 16], 16
    mov     rdi, rdi
    lea     rsi, [rsp]
    lea     rdx, [rsp + 16]
    mov     eax, SYS_getsockname
    syscall
    test    rax, rax
    js      .fail
    movzx   eax, word [rsp + 2]      ; big-endian port
    rol     ax, 8
    jmp     .out
.fail:
    mov     eax, -1
.out:
    add     rsp, 32
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void sock_close(i64 fd)
; -----------------------------------------------------------------------------
global sock_close
sock_close:
    mov     eax, SYS_close
    syscall
    ret

; -----------------------------------------------------------------------------
; i64 sock_send_all(i64 fd, const void* buf, u64 len, u64 timeout_ms)
;   Returns total sent, or -1 on error/timeout.
; -----------------------------------------------------------------------------
global sock_send_all
sock_send_all:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                 ; fd
    mov     r12, rsi                 ; buf
    mov     r13, rdx                 ; len
    xor     r14, r14                 ; sent
    ; deadline in [rsp]: -1 if timeout==0 else now+timeout
    cmp     rcx, 0
    je      .inf
    call    pg_now_ms
    add     rax, rcx
    mov     [rsp], rax
    jmp     .have_dl
.inf:
    mov     qword [rsp], -1
.have_dl:
.loop:
    cmp     r14, r13
    jae     .done
    mov     rdi, rbx
    lea     rsi, [r12 + r14]
    mov     rdx, r13
    sub     rdx, r14
    mov     r10d, MSG_NOSIGNAL_FLG
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_sendto
    syscall
    cmp     rax, 0
    jg      .adv
    ; error path
    neg     rax
    cmp     rax, EINTR_ERR
    je      .loop
    cmp     rax, EAGAIN_ERR
    jne     .err
    ; wait for writability, bounded by deadline
    mov     rdx, [rsp]
    cmp     rdx, 0
    jl      .poll_inf
    call    pg_now_ms
    mov     rcx, [rsp]
    sub     rcx, rax                 ; remaining
    cmp     rcx, 0
    jle     .err                     ; timed out
    mov     rdx, rcx
    jmp     .poll
.poll_inf:
    mov     rdx, -1
.poll:
    mov     rdi, rbx
    mov     esi, POLLOUT_SET
    call    sock_poll
    cmp     eax, 0
    jl      .err
    ; revents==0 with finite timeout => timed out
    mov     rdi, rbx
    mov     esi, POLLOUT_SET
    ; if poll returned 0 with infinite timeout (spurious?), retry
    jmp     .loop
.adv:
    add     r14, rax
    jmp     .loop
.done:
    mov     rax, r14
    jmp     .out
.err:
    mov     rax, -1
.out:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 sock_recv(i64 fd, void* buf, u64 cap, i64 timeout_ms)
;   Returns n>0 data, 0 = EOF, -1 = error, -2 = timeout.
;   timeout_ms < 0 = infinite.
; -----------------------------------------------------------------------------
global sock_recv
sock_recv:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
.poll:
    mov     rdi, rbx
    mov     esi, POLLIN_SET
    mov     rdx, rcx
    call    sock_poll
    cmp     eax, 0
    jl      .err
    je      .tmo                     ; no events in time
    ; readable (or hup/err): recvfrom
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_recvfrom
    syscall
    cmp     rax, 0
    jg      .out
    je      .eof
    neg     rax
    cmp     rax, EINTR_ERR
    je      .poll
    cmp     rax, EAGAIN_ERR
    je      .poll
    jmp     .err
.tmo:
    mov     rax, -2
    jmp     .out
.eof:
    xor     eax, eax
    jmp     .out
.err:
    mov     rax, -1
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 sock_udp_send(i64 fd, const void* buf, u64 len,
;                   const void* addr, u64 addrlen)
; -----------------------------------------------------------------------------
global sock_udp_send
sock_udp_send:
    ; SysV wrapper: fd, buf, len, addr, addrlen
    ; Linux syscall: fd, buf, len, flags, addr, addrlen
    mov     r9, r8
    mov     r8, rcx
    mov     r10d, MSG_NOSIGNAL_FLG
    mov     eax, SYS_sendto
    syscall
    ret

; -----------------------------------------------------------------------------
; i64 sock_udp_recv(i64 fd, void* buf, u64 cap, i64 timeout_ms)
;   n>0 / 0 EOF / -1 err / -2 timeout.
; -----------------------------------------------------------------------------
global sock_udp_recv
sock_udp_recv:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
.poll:
    mov     rdi, rbx
    mov     esi, POLLIN_SET
    mov     rdx, rcx
    call    sock_poll
    cmp     eax, 0
    jl      .err
    je      .tmo
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_recvfrom
    syscall
    cmp     rax, 0
    jg      .out
    je      .eof
    neg     rax
    cmp     rax, EINTR_ERR
    je      .poll
    cmp     rax, EAGAIN_ERR
    je      .poll
    jmp     .err
.tmo:
    mov     rax, -2
    jmp     .out
.eof:
    xor     eax, eax
    jmp     .out
.err:
    mov     rax, -1
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
