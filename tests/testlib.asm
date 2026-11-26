; -----------------------------------------------------------------------------
; testlib.asm — shared test harness helpers (linked into every test binary).
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_strlen
extern pg_strcmp
extern exit

section .data
test_check_count: dq 0

section .rodata
fail_prefix: db "FAIL: ", 0
nl:          db 10

section .text

; void test_fail(const char* msg) — print and exit(1)
global test_fail
test_fail:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    ; write "FAIL: msg\n" to stderr via syscalls
    mov     rax, 1                   ; SYS_write
    lea     rsi, [fail_prefix]
    mov     rdi, 2
    mov     rdx, 6
    syscall
    test    rbx, rbx
    jz      .no_msg
    mov     rdi, rbx
    call    pg_strlen
    mov     rdx, rax
    mov     rax, 1
    mov     rsi, rbx
    mov     rdi, 2
    syscall
.no_msg:
    mov     rax, 1
    lea     rsi, [nl]
    mov     rdi, 2
    mov     rdx, 1
    syscall
    ; raw exit_group (avoids libc atexit handlers under heavy libs)
    mov     eax, 231
    mov     edi, 1
    syscall
    ud2

; u64 test_streq(const char* a, const char* b) -> 1 if equal
global test_streq
test_streq:
    push    rbp
    mov     rbp, rsp
    call    pg_strcmp
    test    eax, eax
    jnz     .ne
    mov     eax, 1
    pop     rbp
    ret
.ne:
    xor     eax, eax
    pop     rbp
    ret

; void test_check_str(const char* got, const char* expected, const char* msg)
global test_check_str
test_check_str:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi                ; got
    mov     r12, rsi                ; expected
    mov     r13, rdx                ; msg
    mov     rdi, rbx
    mov     rsi, r12
    call    pg_strcmp
    test    eax, eax
    jz      .ok
    ; report failure
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    call    test_fail_str_report
.ok:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void test_fail_str_report(const char* got, const char* expected, const char* msg)
global test_fail_str_report
test_fail_str_report:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8                  ; align (3 pushes)
    mov     r12, rdi                ; got
    mov     rbx, rsi                ; expected
    mov     r13, rdx                ; msg
    mov     rax, 1
    lea     rsi, [fail_prefix]
    mov     rdi, 2
    mov     rdx, 6
    syscall
    test    r13, r13
    jz      .no_msg
    mov     rdi, r13
    call    pg_strlen
    mov     rdx, rax
    mov     rax, 1
    mov     rsi, r13
    mov     rdi, 2
    syscall
.no_msg:
    mov     rax, 1
    lea     rsi, [sep_got]
    mov     rdi, 2
    mov     rdx, 7
    syscall
    test    r12, r12
    jz      .no_got
    mov     rdi, r12
    call    pg_strlen
    mov     rdx, rax
    mov     rax, 1
    mov     rsi, r12
    mov     rdi, 2
    syscall
.no_got:
    mov     rax, 1
    lea     rsi, [sep_exp]
    mov     rdi, 2
    mov     rdx, 13
    syscall
    test    rbx, rbx
    jz      .no_exp
    mov     rdi, rbx
    call    pg_strlen
    mov     rdx, rax
    mov     rax, 1
    mov     rsi, rbx
    mov     rdi, 2
    syscall
.no_exp:
    mov     rax, 1
    lea     rsi, [nl]
    mov     rdi, 2
    mov     rdx, 1
    syscall
    mov     edi, 1
    call    exit wrt ..plt
    ud2

section .rodata
sep_got: db " got: '", 0
sep_exp: db "' expected: '", 0
