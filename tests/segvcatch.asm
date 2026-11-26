; -----------------------------------------------------------------------------
; segvcatch.asm — debug helper: catch SIGSEGV/SIGBUS/SIGILL/SIGFPE and print
; the faulting RIP + return address to fd 2 using raw syscalls only.
;
; Not part of the shipped binary.  Link into test binaries when debugging:
;   nasm -f elf64 -o build/segvcatch.o tests/segvcatch.asm
;   ... append build/segvcatch.o to the link line.
; -----------------------------------------------------------------------------
default rel

%define SYS_rt_sigaction  13
%define SYS_rt_sigreturn  15
%define SYS_write         1
%define SYS_exit_group    231

%define SA_SIGINFO        4
%define SA_RESTORER       0x04000000
%define SIGSEGV_N         11
%define SIGBUS_N          7
%define SIGILL_N          4
%define SIGFPE_N          8

section .init_array
dq segv_setup

section .text
segv_restorer:
    mov     eax, SYS_rt_sigreturn
    syscall

; handler(sig rdi, siginfo* rsi, ucontext* rdx)
segv_handler:
    ; save everything we need
    mov     r8, rdx                  ; ucontext
    mov     r9, rsi                  ; siginfo
    ; build "SEGV rip=0x..." on the stack
    sub     rsp, 128
    lea     rsi, [rsp]
    lea     rdi, [rel .msg]
    mov     ecx, .msg_len
.rep:
    movzx   eax, byte [rdi]
    mov     [rsi], al
    inc     rdi
    inc     rsi
    dec     ecx
    jnz     .rep
    ; hex of RIP (ucontext+168)
    mov     rax, [r8 + 168]
    mov     rcx, 16
.hex:
    rol     rax, 4
    mov     edx, eax
    and     edx, 0xF
    cmp     edx, 10
    jb      .dig
    add     edx, 'a' - 10
    jmp     .st
.dig:
    add     edx, '0'
.st:
    mov     [rsi], dl
    inc     rsi
    dec     rcx
    jnz     .hex
    ; fault addr
    mov     edx, 10
    mov     [rsi], dl
    inc     rsi
    mov     rax, [r9 + 16]           ; si_addr
    mov     rcx, 16
.hex2:
    rol     rax, 4
    mov     edx, eax
    and     edx, 0xF
    cmp     edx, 10
    jb      .dig2
    add     edx, 'a' - 10
    jmp     .st2
.dig2:
    add     edx, '0'
.st2:
    mov     [rsi], dl
    inc     rsi
    dec     rcx
    jnz     .hex2
    ; ---- dump /proc/self/maps ----
    lea     rdi, [rel .maps_path]
    xor     esi, esi
    xor     edx, edx
    mov     eax, 2                    ; SYS_open
    syscall
    test    rax, rax
    js      .no_maps
    mov     r12, rax                  ; fd (r12 free: handler saved regs? no!)
    ; r12/r13 are NOT saved in this handler — use the stack: keep fd in rbx?
    ; rbx not saved either.  Push them.
    push    rbx
    push    r12
    mov     ebx, eax                  ; fd
.maps_loop:
    mov     edi, ebx
    mov     eax, 0                    ; SYS_read
    lea     rsi, [rel map_scratch]
    mov     edx, 4096
    syscall
    test    rax, rax
    jle     .maps_done
    mov     edx, eax                  ; count
    mov     eax, 1                    ; SYS_write
    mov     edi, 2
    lea     rsi, [rel map_scratch]
    syscall
    jmp     .maps_loop
.maps_done:
    mov     edi, ebx
    mov     eax, 3                    ; SYS_close
    syscall
    pop     r12
    pop     rbx
.no_maps:
    ; rax + rbx dump
    lea     rdi, [rel .msg2]
    mov     ecx, .msg2_len
.rep2:
    movzx   eax, byte [rdi]
    mov     [rsi], al
    inc     rdi
    inc     rsi
    dec     ecx
    jnz     .rep2
    mov     rax, [r8 + 144]          ; gregs RAX
    mov     rcx, 16
.hex3:
    rol     rax, 4
    mov     edx, eax
    and     edx, 0xF
    cmp     edx, 10
    jb      .dig3
    add     edx, 'a' - 10
    jmp     .st3
.dig3:
    add     edx, '0'
.st3:
    mov     [rsi], dl
    inc     rsi
    dec     rcx
    jnz     .hex3
    mov     edx, ' '
    mov     [rsi], dl
    inc     rsi
    mov     rax, [r8 + 128]          ; gregs RBX
    mov     rcx, 16
.hex4:
    rol     rax, 4
    mov     edx, eax
    and     edx, 0xF
    cmp     edx, 10
    jb      .dig4
    add     edx, 'a' - 10
    jmp     .st4
.dig4:
    add     edx, '0'
.st4:
    mov     [rsi], dl
    inc     rsi
    dec     rcx
    jnz     .hex4
    mov     byte [rsi], 10
    inc     rsi
    ; write(2, rsp, len)
    mov     rdx, rsi
    sub     rdx, rsp
    mov     rax, SYS_write
    mov     rdi, 2
    mov     rsi, rsp
    syscall
    mov     edi, 139
    mov     eax, SYS_exit_group
    syscall
    ud2
.msg: db "SEGV/SIG rip=0x"
.msg_len equ $ - .msg
.msg2: db " rax=0x"
.msg2_len equ $ - .msg2
.maps_path: db "/proc/self/maps", 0

section .bss
map_scratch: resb 4096
