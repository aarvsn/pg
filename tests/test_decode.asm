; -----------------------------------------------------------------------------
; test_decode.asm — decode WAV fixture via libav, verify exact passthrough.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern dec_open
extern dec_duration_ms
extern dec_read
extern dec_close
extern pg_malloc
extern test_check_str
extern exit

section .rodata
f_wav:   db "tests/fixtures/sine48k.wav", 0
okmsg:   db "test_decode: all checks passed", 0
nl:      db 10
m_open:  db "dec_open failed", 0
m_dur:   db "duration out of range", 0
m_total: db "total frames != 144000", 0
m_s0:    db "sample[0] mismatch (left 440Hz)", 0
m_s1:    db "sample[1] mismatch (right 880Hz)", 0
m_mid:   db "mid sample mismatch", 0
m_chunk: db "chunked total mismatch", 0

section .bss
pcm:     resq 1                  ; 144000*4 bytes
total:   resq 1
d:       resq 1

section .text
global main
main:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24

    ; ---- open ----
    lea     rdi, [f_wav]
    call    dec_open
    test    rax, rax
    jnz     .opened
    lea     rdi, [m_open]
    call    test_fail
.opened:
    mov     [d], rax
    mov     rbx, rax

    ; ---- duration ~3000ms ----
    mov     rdi, rbx
    call    dec_duration_ms
    cmp     rax, 2900
    jb      .dur_bad
    cmp     rax, 3100
    ja      .dur_bad
    jmp     .dur_ok
.dur_bad:
    lea     rdi, [m_dur]
    call    test_fail
.dur_ok:

    ; ---- read all (960-frame chunks, like the player) ----
    mov     rdi, 144000 * 4
    call    pg_malloc
    test    rax, rax
    jnz     .mem_ok
    lea     rdi, [m_open]
    call    test_fail
.mem_ok:
    mov     [pcm], rax
    mov     qword [total], 0
.rdloop:
    mov     rax, [total]
    cmp     rax, 144000
    jae     .rdone
    mov     rdi, rbx
    mov     rsi, [pcm]
    add     rsi, rax
    add     rsi, rax
    add     rsi, rax
    add     rsi, rax              ; *4
    mov     rdx, 960
    call    dec_read
    cmp     rax, 0
    jle     .rdone
    add     [total], rax
    jmp     .rdloop
.rdone:
    mov     rax, [total]
    CHECK_U64 rax, 144000, "total frames 144000"


    ; ---- exact sample checks (s16 stereo, identity swr) ----
    ; WAV data starts at byte 44; sample[0] = first left value.
    ; Compute expected from python fixture? Instead read the file directly
    ; and compare decoded vs raw file bytes.
    ; open the wav via syscall, compare decoded pcm against file bytes 44..44+N
    ; (4 KB is enough: 1024 frames)
    ; sys_open
    lea     rdi, [f_wav]
    xor     esi, esi              ; O_RDONLY
    xor     edx, edx
    mov     eax, 2                ; SYS_open
    syscall
    cmp     rax, 0
    jl      .cmp_fail
    mov     r12, rax              ; fd
    ; read first 44+4096 bytes into bss scratch
    mov     rdi, r12              ; fd (not stdin!)
    lea     rsi, [scratch]
    mov     edx, 44 + 4096
    xor     eax, eax              ; SYS_read
    syscall
    mov     r13, rax              ; bytes read
    ; close
    mov     rdi, r12
    mov     eax, 3                ; SYS_close
    syscall
    ; compare decoded[0..1024 frames) vs scratch[44 ..)
    xor     rcx, rcx
.cmploop:
    cmp     rcx, 4096
    jae     .cmpok
    mov     al, [scratch + 44 + rcx]
    mov     rdx, [pcm]
    cmp     al, [rdx + rcx]
    jne     .cmp_fail
    inc     rcx
    jmp     .cmploop
.cmp_fail:
    lea     rdi, [m_s0]
    call    test_fail
.cmpok:

    ; ---- chunked reads return same content (already read in chunks) ----

    ; ---- second decode after EOF returns 0 ----
    mov     rdi, rbx
    mov     rsi, [pcm]
    mov     rdx, 960
    call    dec_read
    CHECK_U64 rax, 0, "eof read 0"

    mov     rdi, rbx
    call    dec_close

    lea     rdi, [okmsg]
    xor     esi, esi
    xor     edx, edx
    call    print_line
    ; raw exit (avoid libc atexit handlers under libav)
    mov     eax, 231
    xor     edi, edi
    syscall

print_line:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    xor     rdx, rdx
.pl:
    cmp     byte [rbx + rdx], 0
    je      .pd
    inc     rdx
    jmp     .pl
.pd:
    mov     rax, 1
    mov     rsi, rbx
    mov     rdi, 1
    syscall
    mov     rax, 1
    lea     rsi, [nl]
    mov     rdi, 1
    mov     rdx, 1
    syscall
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

section .bss
scratch: resb 8192
