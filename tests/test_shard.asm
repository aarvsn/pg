; -----------------------------------------------------------------------------
; test_shard.asm — sharding math tests (offline).
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern shard_guild_shard_id
extern shard_count_from_json
extern shard_concurrency_from_json
extern shard_ids_expand
extern arena_create
extern arena_destroy
extern json_parse
extern pg_strlen
extern test_check_str
extern exit

section .rodata
p_gb:   db `{"url":"wss://gateway.discord.gg","shards":4,"session_start_limit":{"total":1000,"remaining":998,"reset_after":14400000,"max_concurrency":2}}`, 0
p_min:  db `{"url":"wss://gateway.discord.gg","shards":1}`, 0

okmsg: db "test_shard: all checks passed", 0
nl:    db 10

section .bss
ids:    resq 16
arena:  resq 1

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

    ; ---- guild -> shard mapping ----
    ; guild 1 << 22 => 0 ; classic id layout: (id >> 22) % n
    mov     rdi, 0x0000000000000001
    mov     esi, 4
    call    shard_guild_shard_id
    CHECK_U64 rax, 0, "gid 1 shard 0"

    ; shard count 4: id with top bits set
    mov     rdi, 0xFFFFFFFFFFFFFFFF
    mov     esi, 4
    call    shard_guild_shard_id
    CHECK_U64 rax, 3, "max gid shard 3"

    mov     rdi, 0x0000000000000000
    mov     esi, 4
    call    shard_guild_shard_id
    CHECK_U64 rax, 0, "gid 0 shard 0"

    ; n = 0 must not divide by zero
    mov     rdi, 123456
    xor     esi, esi
    call    shard_guild_shard_id
    CHECK_U64 rax, 0, "n=0 safe"

    ; ---- /gateway/bot json ----
    call    arena_create
    mov     [arena], rax
    lea     rdi, [p_gb]
    call    pg_strlen
    mov     rdx, rax
    mov     rdi, [arena]
    lea     rsi, [p_gb]
    call    json_parse
    test    rax, rax
    jnz     .parsed
    lea     rdi, [m_parse]
    call    test_fail
.parsed:
    mov     r12, rax
    mov     rdi, r12
    mov     esi, 1
    call    shard_count_from_json
    CHECK_U64 rax, 4, "shards from json"

    mov     rdi, r12
    mov     esi, 1
    call    shard_concurrency_from_json
    CHECK_U64 rax, 2, "concurrency from json"

    ; missing fields -> default
    mov     rdi, 0
    mov     esi, 9
    call    shard_count_from_json
    CHECK_U64 rax, 9, "count default"

    mov     rdi, 0
    mov     esi, 3
    call    shard_concurrency_from_json
    CHECK_U64 rax, 3, "concurrency default"

    mov     rdi, [arena]
    call    arena_destroy

    ; minimal json (no session_start_limit)
    call    arena_create
    mov     [arena], rax
    lea     rdi, [p_min]
    call    pg_strlen
    mov     rdx, rax
    mov     rdi, [arena]
    lea     rsi, [p_min]
    call    json_parse
    mov     r12, rax
    mov     rdi, r12
    mov     esi, 5
    call    shard_concurrency_from_json
    CHECK_U64 rax, 5, "ssl missing default"
    mov     rdi, [arena]
    call    arena_destroy

    ; ---- ids expansion ----
    lea     rdi, [ids]
    call    zero_ids
    ; all shards 0..3
    mov     rdi, 4
    xor     esi, esi
    xor     edx, edx
    lea     rcx, [ids]
    mov     r8d, 16
    call    shard_ids_expand
    CHECK_U64 rax, 4, "expand all count"
    lea     rdi, [ids]
    call    check_all04
    ; cap by out_max
    mov     rdi, 10
    xor     esi, esi
    xor     edx, edx
    lea     rcx, [ids]
    mov     r8d, 3
    call    shard_ids_expand
    CHECK_U64 rax, 3, "expand capped"
    mov     rax, [ids + 2*8]
    CHECK_U64 rax, 2, "capped value 2"
    ; subset
    lea     rdi, [ids]
    call    zero_ids
    mov     rdi, 8
    lea     rsi, [sub_ids]
    mov     r8d, 2                  ; subset_n
    mov     rdx, r8
    lea     rcx, [ids]
    mov     r8d, 16
    call    shard_ids_expand
    CHECK_U64 rax, 2, "expand subset count"
    mov     rax, [ids]
    CHECK_U64 rax, 5, "subset id 5"
    mov     rax, [ids + 8]
    CHECK_U64 rax, 7, "subset id 7"

    ; ---- summary ----
    lea     rdi, [okmsg]
    xor     esi, esi
    xor     edx, edx
    call    print_line
    xor     edi, edi
    call    exit wrt ..plt

sub_ids: dq 5, 7

zero_ids:
    push    rbp
    mov     rbp, rsp
    xor     rax, rax
    xor     rcx, rcx
.l:
    cmp     rcx, 16
    jae     .d
    mov     [rdi + rcx*8], rax
    inc     rcx
    jmp     .l
.d:
    pop     rbp
    ret

check_all04:
    push    rbp
    mov     rbp, rsp
    xor     rcx, rcx
.l:
    mov     rax, [rdi + rcx*8]
    cmp     rax, rcx
    jne     .bad
    inc     rcx
    cmp     rcx, 4
    jb      .l
    pop     rbp
    ret
.bad:
    lea     rdi, [m_expand]
    call    test_fail
    pop     rbp
    ret

print_line:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rdi, rbx
    call    pg_strlen
    mov     rdx, rax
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

section .rodata
m_parse:  db "gateway/bot json failed to parse", 0
m_expand: db "expand all values wrong", 0
