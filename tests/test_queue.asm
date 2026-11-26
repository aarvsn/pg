; -----------------------------------------------------------------------------
; test_queue.asm — track queue tests (offline).
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern queue_init
extern queue_destroy
extern q_push
extern q_take_next
extern q_peek
extern q_remove_at
extern q_shuffle
extern track_create
extern track_destroy
extern test_check_str
extern exit

section .rodata
ka: db "aaa", 0
kb: db "bbb", 0
kc: db "ccc", 0
kd: db "ddd", 0
ke: db "eee", 0
t1: db "Song A", 0
t2: db "Song B", 0
t3: db "Song C", 0
t4: db "Song D", 0
t5: db "Song E", 0
u1: db "https://y.example/aaa", 0
rn: db "tester", 0
okmsg: db "test_queue: all checks passed", 0
m_badkey: db "shuffle produced unknown key", 0
nl:  db 10

section .bss
q:       resq 4                       ; queue_t
seen:    resb 8                       ; flags for shuffle multiset check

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

    ; ---- create + push order ----
    lea     rdi, [q]
    call    queue_init
    call    mk1
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk2
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk3
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    mov     rax, [q + queue_t.count]
    CHECK_U64 rax, 3, "count 3"
    lea     rdi, [q]
    call    q_peek
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, ka, "peek head"

    ; ---- take in FIFO order ----
    lea     rdi, [q]
    call    q_take_next
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, ka, "take 1"
    mov     rax, [q + queue_t.count]
    CHECK_U64 rax, 2, "count 2"
    lea     rdi, [q]
    call    q_take_next
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, kb, "take 2"
    lea     rdi, [q]
    call    q_take_next
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, kc, "take 3"
    mov     rax, [q + queue_t.count]
    CHECK_U64 rax, 0, "count 0"
    lea     rdi, [q]
    call    q_take_next
    CHECK_U64 rax, 0, "take empty"

    ; ---- remove_at ----
    call    mk1
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk2
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk3
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    lea     rdi, [q]
    mov     esi, 2
    call    q_remove_at
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, kb, "remove middle"
    mov     rax, [q + queue_t.count]
    CHECK_U64 rax, 2, "count after remove"
    lea     rdi, [q]
    mov     esi, 9
    call    q_remove_at
    CHECK_U64 rax, 0, "remove oob none"
    lea     rdi, [q]
    mov     esi, 2
    call    q_remove_at
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, kc, "remove last"
    lea     rdi, [q]
    mov     esi, 1
    call    q_remove_at
    mov     rdi, [rax + track_t.key]
    CHECK_STR rdi, ka, "remove head"
    mov     rax, [q + queue_t.count]
    CHECK_U64 rax, 0, "count empty again"

    ; ---- shuffle keeps multiset, all links intact ----
    ; push 5 tracks (keys aaa..eee)
    call    mk1
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk2
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk3
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk4
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    call    mk5
    lea     rdi, [q]
    mov     rsi, rax
    call    q_push
    lea     rdi, [q]
    call    q_shuffle
    ; walk list: mark seen flags, count
    mov     qword [seen], 0
    mov     r12, [q + queue_t.head]
    xor     r13, r13
.walk:
    test    r12, r12
    jz      .walked
    mov     rdi, [r12 + track_t.key]
    call    key_index               ; -> rax 0..4 or -1
    cmp     rax, 0
    jl      .bad_key
    bts     qword [seen], rax
    inc     r13
    mov     r12, [r12 + track_t.next]
    jmp     .walk
.bad_key:
    lea     rdi, [m_badkey]
    call    test_fail
.walked:
    CHECK_U64 r13, 5, "shuffle count 5"
    mov     rax, [seen]
    CHECK_U64 rax, 31, "shuffle multiset 0b11111"
    mov     rax, [q + queue_t.count]
    CHECK_U64 rax, 5, "shuffle q count"
    ; take all 5 works
    xor     r13, r13
.drain:
    lea     rdi, [q]
    call    q_take_next
    test    rax, rax
    jz      .drained
    mov     rdi, rax
    call    track_destroy
    inc     r13
    jmp     .drain
.drained:
    CHECK_U64 r13, 5, "drain 5 after shuffle"

    ; ---- loop field ----
    lea     rax, [q]
    mov     qword [q + queue_t.loop], LOOP_QUEUE
    mov     rax, [q + queue_t.loop]
    CHECK_U64 rax, LOOP_QUEUE, "loop set"

    lea     rdi, [q]
    call    queue_destroy
    CHECK_U64 rax, 0, "destroy noop"

    lea     rdi, [okmsg]
    xor     esi, esi
    xor     edx, edx
    call    print_line
    xor     edi, edi
    call    exit wrt ..plt

; key_index(key rdi) -> rax = 0..4 by first char, -1 otherwise
key_index:
    push    rbp
    mov     rbp, rsp
    movzx   eax, byte [rdi]
    sub     eax, 'a'
    cmp     eax, 4
    jbe     .ok
    mov     eax, -1
.ok:
    pop     rbp
    ret

; mk1..mk5: track_create helpers
mk1:
    lea     rdi, [ka]
    lea     rsi, [t1]
    lea     rdx, [u1]
    mov     rcx, 1000
    mov     r8d, 42
    lea     r9, [rn]
    jmp     track_create
mk2:
    lea     rdi, [kb]
    lea     rsi, [t2]
    lea     rdx, [u1]
    mov     rcx, 2000
    mov     r8d, 42
    lea     r9, [rn]
    jmp     track_create
mk3:
    lea     rdi, [kc]
    lea     rsi, [t3]
    lea     rdx, [u1]
    mov     rcx, 3000
    mov     r8d, 42
    lea     r9, [rn]
    jmp     track_create
mk4:
    lea     rdi, [kd]
    lea     rsi, [t4]
    lea     rdx, [u1]
    mov     rcx, 4000
    mov     r8d, 42
    lea     r9, [rn]
    jmp     track_create
mk5:
    lea     rdi, [ke]
    lea     rsi, [t5]
    lea     rdx, [u1]
    mov     rcx, 5000
    mov     r8d, 42
    lea     r9, [rn]
    jmp     track_create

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
