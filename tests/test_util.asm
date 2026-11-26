; -----------------------------------------------------------------------------
; test_util.asm — unit tests for memory/string/buffer/logging primitives.
; -----------------------------------------------------------------------------

%include "pg.inc"
%include "test.inc"

default rel

extern pg_strlen
extern pg_strcmp
extern pg_strncmp
extern pg_strcaseeq
extern pg_strspan_eq
extern pg_str_starts_with
extern pg_strdup
extern pg_strndup
extern pg_parse_u64
extern pg_parse_i64
extern pg_parse_double
extern pg_parse_clock_time
extern pg_u64_to_dec
extern pg_i64_to_dec
extern pg_u64_to_hex
extern pg_hex_decode
extern pg_b64_encode
extern pg_b64_decode
extern pg_malloc
extern pg_free
extern pg_strcmp
extern arena_create
extern arena_destroy
extern arena_alloc
extern arena_strdup
extern arena_memdup
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_str
extern buf_append_ch
extern buf_printf
extern buf_steal
extern buf_append_json_escaped
extern pg_log
extern pg_log_init
extern pg_log_set_secret
extern exit

section .bss
b:      resb buf_t_size

section .data
s_hello:        db "hello", 0
s_world:        db "world", 0
s_hello_world:  db "hello world", 0
s_pad_ref:      db "0042", 0
numbuf:         times 32 db 0
b64out:         times 64 db 0
b64dec:         times 64 db 0
hexout:         times 32 db 0

d0625:          dq 0x3FE4000000000000     ; double 0.625
got_d:          dq 0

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
    sub     rsp, 8

    ; ---------------- strlen / strcmp ----------------
    mov     rdi, s_hello
    call    pg_strlen
    CHECK_U64 rax, 5, "strlen hello"

    mov     rdi, s_hello
    mov     rsi, s_hello
    call    pg_strcmp
    test    eax, eax
    jnz     .fail_sc
    mov     rdi, s_hello
    mov     rsi, s_world
    call    pg_strcmp
    test    eax, eax
    jz      .fail_sc
    jmp     .sc_ok
.fail_sc:
    mov     rdi, m_sc
    call    test_fail
.sc_ok:

    ; ---------------- strspan_eq / starts_with ----------------
    mov     rdi, s_hello
    mov     esi, 5
    mov     rdx, s_hello
    call    pg_strspan_eq
    CHECK_TRUE rax, "strspan_eq equal"

    mov     rdi, s_hello
    mov     esi, 4
    mov     rdx, s_hello
    call    pg_strspan_eq
    CHECK_FALSE rax, "strspan_eq shorter"

    mov     rdi, s_hello_world
    mov     rsi, s_hello
    call    pg_str_starts_with
    CHECK_TRUE rax, "starts_with"

    mov     rdi, s_world
    mov     rsi, s_hello
    call    pg_str_starts_with
    CHECK_FALSE rax, "starts_with neg"

    ; ---------------- case eq ----------------
    mov     rdi, s_upper
    mov     rsi, s_hello
    call    pg_strcaseeq
    CHECK_TRUE rax, "strcaseeq"

    ; ---------------- strdup / strndup ----------------
    mov     rdi, s_hello_world
    call    pg_strdup
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, s_hello_world
    call    pg_strcmp
    mov     r12, rax                ; 0 == equal
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    CHECK_FALSE rax, "strdup compare flag"
    ; (leak intentionally small)

    mov     rdi, s_hello_world
    mov     esi, 5
    call    pg_strndup
    mov     rbx, rax
    mov     byte [rbx + 5], 0
    mov     rdi, rbx
    mov     rsi, s_hello
    call    pg_strcmp
    mov     r12, rax                ; save result
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    test    eax, eax
    jz      .ok_strndup
    mov     rdi, m_strndup
    call    test_fail
.ok_strndup:

    ; ---------------- parse_u64 ----------------
    mov     rdi, s_snowflake
    mov     esi, 19
    lea     rdx, [numbuf]
    call    pg_parse_u64
    CHECK_TRUE rax, "parse snowflake ok"
    mov     rax, [numbuf]
    mov     r13, 1300000000000000000
    cmp     rax, r13
    je      .ok_sf
    mov     rdi, m_snowflake
    call    test_fail
.ok_sf:

    ; overflow: 99999999999999999999 (20 digits) must fail
    mov     rdi, s_overflow
    mov     esi, 20
    lea     rdx, [numbuf]
    call    pg_parse_u64
    CHECK_FALSE rax, "parse overflow rejected"

    ; empty must fail
    mov     rdi, s_empty
    xor     esi, esi
    lea     rdx, [numbuf]
    call    pg_parse_u64
    CHECK_FALSE rax, "parse empty rejected"

    ; garbage
    mov     rdi, s_junk
    mov     esi, 3
    lea     rdx, [numbuf]
    call    pg_parse_u64
    CHECK_FALSE rax, "parse junk rejected"

    ; ---------------- parse_i64 ----------------
    mov     rdi, s_neg
    mov     esi, 3
    lea     rdx, [numbuf]
    call    pg_parse_i64
    CHECK_TRUE rax, "parse i64 ok"
    mov     rax, [numbuf]
    mov     rcx, -42
    cmp     rax, rcx
    je      .ok_i64
    mov     rdi, m_i64
    call    test_fail
.ok_i64:

    ; ---------------- u64_to_dec ----------------
    mov     rdi, 42
    mov     rsi, numbuf
    call    pg_u64_to_dec
    CHECK_U64 rax, 2, "u64_to_dec len"
    mov     rax, 0
    mov     al, [numbuf]
    cmp     al, '4'
    jne     .fail_dec
    mov     al, [numbuf + 1]
    cmp     al, '2'
    jne     .fail_dec
    jmp     .dec_ok
.fail_dec:
    mov     rdi, m_dec
    call    test_fail
.dec_ok:

    mov     rdi, 0
    mov     rsi, numbuf
    call    pg_u64_to_dec
    CHECK_U64 rax, 1, "u64_to_dec zero len"
    movzx   eax, byte [numbuf]
    cmp     al, '0'
    je      .ok_zero
    mov     rdi, m_dec0
    call    test_fail
.ok_zero:

    ; ---------------- i64_to_dec negative ----------------
    mov     rdi, -1234
    mov     rsi, numbuf
    call    pg_i64_to_dec
    CHECK_U64 rax, 5, "i64_to_dec neg len"
    movzx   eax, byte [numbuf]
    cmp     al, '-'
    je      .ok_negdec
    mov     rdi, m_negdec
    call    test_fail
.ok_negdec:

    ; ---------------- u64_to_hex padded ----------------
    mov     rdi, 0x42
    mov     rsi, hexout
    mov     edx, 4
    call    pg_u64_to_hex
    CHECK_U64 rax, 4, "hex len"
    mov     rax, s_hex42_ref
    mov     rdi, hexout
    ; compare manually (no strcmp on non-NUL): append NUL
    mov     byte [hexout + 4], 0
    mov     rsi, rax
    call    pg_strcmp
    test    eax, eax
    jz      .ok_hex
    mov     rdi, m_hex
    call    test_fail
.ok_hex:

    ; ---------------- b64 ----------------
    mov     rdi, s_man
    mov     esi, 3
    mov     rdx, b64out
    call    pg_b64_encode
    CHECK_U64 rax, 4, "b64 Man len"
    mov     rax, s_b64_man
    mov     rdi, b64out
    mov     byte [b64out + 4], 0
    mov     rsi, rax
    call    pg_strcmp
    test    eax, eax
    jz      .ok_b64a
    mov     rdi, m_b64a
    call    test_fail
.ok_b64a:

    ; decode roundtrip of 16 bytes
    mov     rdi, rnd16
    mov     esi, 16
    mov     rdx, b64out
    call    pg_b64_encode
    mov     rbx, rax
    mov     rdi, b64out
    mov     rsi, rbx
    mov     rdx, b64dec
    call    pg_b64_decode
    cmp     rax, 16
    jne     .fail_b64r
    ; compare bytes
    xor     rcx, rcx
.b64cmp:
    mov     al, [rnd16 + rcx]
    cmp     al, [b64dec + rcx]
    jne     .fail_b64r
    inc     rcx
    cmp     rcx, 16
    jb      .b64cmp
    jmp     .ok_b64r
.fail_b64r:
    mov     rdi, m_b64r
    call    test_fail
.ok_b64r:

    ; ---------------- hex decode ----------------
    mov     rdi, s_hexbytes
    mov     esi, 4
    mov     rdx, b64dec
    call    pg_hex_decode
    CHECK_U64 rax, 2, "hex decode len"
    movzx   eax, byte [b64dec]
    cmp     al, 0xDE
    jne     .fail_hexd
    movzx   eax, byte [b64dec + 1]
    cmp     al, 0xAD
    jne     .fail_hexd
    jmp     .ok_hexd
.fail_hexd:
    mov     rdi, m_hexd
    call    test_fail
.ok_hexd:

    ; ---------------- clock time ----------------
    mov     rdi, s_time1
    mov     esi, 4
    lea     rdx, [numbuf]
    call    pg_parse_clock_time
    CHECK_TRUE rax, "clock ok"
    mov     rax, [numbuf]
    mov     rcx, 83000
    cmp     rax, rcx
    je      .ok_clock
    mov     rdi, m_clock
    call    test_fail
.ok_clock:

    ; h:m:s
    mov     rdi, s_time2
    mov     esi, 7
    lea     rdx, [numbuf]
    call    pg_parse_clock_time
    CHECK_TRUE rax, "clock2 ok"
    mov     rax, [numbuf]
    mov     rcx, 10921000
    cmp     rax, rcx
    je      .ok_clock2
    mov     rdi, m_clock2
    call    test_fail
.ok_clock2:

    ; ---------------- double ----------------
    mov     rdi, s_dbl
    mov     esi, 5
    lea     rdx, [got_d]
    call    pg_parse_double
    CHECK_TRUE rax, "double ok"
    mov     rax, [got_d]
    mov     rcx, [d0625]
    cmp     rax, rcx
    je      .ok_dbl
    mov     rdi, m_dbl
    call    test_fail
.ok_dbl:

    ; ---------------- arena ----------------
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     esi, 100
    call    arena_alloc
    mov     byte [rax], 0xAA
    movzx   ecx, byte [rax]
    cmp     cl, 0xAA
    jne     .fail_arena
    mov     rdi, rbx
    mov     rsi, s_hello_world
    call    arena_strdup
    mov     rdi, rax
    mov     rsi, s_hello_world
    call    pg_strcmp
    test    eax, eax
    jnz     .fail_arena
    ; big allocation spanning chunks
    mov     rdi, rbx
    mov     esi, 300000
    call    arena_alloc
    mov     rdi, rbx
    call    arena_destroy
    jmp     .ok_arena
.fail_arena:
    mov     rdi, m_arena
    call    test_fail
.ok_arena:

    ; ---------------- buffer ----------------
    lea     rdi, [b]
    call    buf_init
    lea     rdi, [b]
    mov     rsi, s_hello
    mov     edx, 5
    call    buf_append
    lea     rdi, [b]
    mov     esi, ' '
    call    buf_append_ch
    lea     rdi, [b]
    mov     rsi, s_world
    call    buf_append_str
    ; b == "hello world"
    mov     rax, [b + buf_t.len]
    CHECK_U64 rax, 11, "buffer len"

    lea     rdi, [b]
    call    buf_steal
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, s_hello_world
    call    pg_strcmp
    mov     r12, rax
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    test    eax, eax
    jz      .ok_steal
    mov     rdi, m_steal
    call    test_fail
.ok_steal:

    ; ---------------- buf_printf ----------------
    lea     rdi, [b]
    call    buf_init
    lea     rdi, [b]
    lea     rsi, [fmt1]
    mov     rdx, s_hello
    mov     rcx, -42
    mov     r8, 7
    mov     r9, 0x2A
    call    buf_printf
    ; append NUL for compare
    lea     rdi, [b]
    call    buf_steal
    mov     rbx, rax
    mov     rdi, rbx
    lea     rsi, [fmt1_out]
    call    pg_strcmp
    mov     r12, rax
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    test    eax, eax
    jz      .ok_printf
    mov     rdi, m_printf
    call    test_fail
.ok_printf:

    ; padded
    lea     rdi, [b]
    call    buf_init
    lea     rdi, [b]
    lea     rsi, [fmt2]
    mov     rdx, 42
    call    buf_printf
    lea     rdi, [b]
    call    buf_steal
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, s_pad_ref
    call    pg_strcmp
    mov     r12, rax
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    test    eax, eax
    jz      .ok_pad
    mov     rdi, m_pad
    call    test_fail
.ok_pad:


    ; span %S
    lea     rdi, [b]
    call    buf_init
    lea     rdi, [b]
    lea     rsi, [fmt3]
    mov     rdx, s_hello_world
    mov     ecx, 5
    call    buf_printf
    lea     rdi, [b]
    call    buf_steal
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, s_hello
    call    pg_strcmp
    mov     r12, rax
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    test    eax, eax
    jz      .ok_span
    mov     rdi, m_span
    call    test_fail
.ok_span:

    ; json escape
    lea     rdi, [b]
    call    buf_init
    lea     rdi, [b]
    lea     rsi, [esc_in]
    mov     edx, esc_in_len
    call    buf_append_json_escaped
    lea     rdi, [b]
    call    buf_steal
    mov     rbx, rax
    mov     rdi, rbx
    lea     rsi, [esc_out]
    call    pg_strcmp
    mov     r12, rax
    mov     rdi, rbx
    call    pg_free
    mov     rax, r12
    test    eax, eax
    jz      .ok_esc
    mov     rdi, m_esc
    call    test_fail
.ok_esc:

    ; ---------------- logging smoke test ----------------
    mov     edi, LOG_INFO
    call    pg_log_init
    lea     rdi, [secret_probe]
    mov     esi, 6
    call    pg_log_set_secret
    mov     edi, LOG_INFO
    lea     rsi, [m_logmod]
    lea     rdx, [fmt_log]
    mov     rcx, 42
    mov     r8, s_log_secret        ; contains the secret; must be redacted
    call    pg_log
    ; reset secret so later logs are not affected
    xor     edi, edi
    xor     esi, esi
    call    pg_log_set_secret

test_early_exit:
    ; ---------------- done ----------------
    mov     rdi, ok_msg
    xor     esi, esi
    ; print OK via write
    mov     rax, 1
    mov     rsi, rdi
    mov     rdi, 1                   ; stdout
    mov     rdx, ok_len
    syscall
    xor     eax, eax
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
m_sc:        db "strcmp", 0
s_upper:     db "HELLO", 0
m_strndup:   db "strndup", 0
s_snowflake: db "1300000000000000000"
s_overflow:  db "99999999999999999999"
s_empty:     db "", 0
s_junk:      db "12a", 0
m_snowflake: db "snowflake exact u64", 0
s_neg:       db "-42", 0
m_i64:       db "parse_i64 -42", 0
m_dec:       db "u64_to_dec 42", 0
m_dec0:      db "u64_to_dec 0", 0
m_negdec:    db "i64_to_dec -1234", 0
s_hex42_ref: db "0042", 0
m_hex:       db "u64_to_hex padded", 0
s_man:       db "Man"
s_b64_man:   db "TWFu", 0
m_b64a:      db "b64 Man", 0
rnd16:       db 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77
              db 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF
m_b64r:      db "b64 roundtrip 16", 0
s_hexbytes:  db "dead", 0
m_hexd:      db "hex decode", 0
s_time1:     db "1:23", 0
m_clock:     db "clock 1:23", 0
s_time2:     db "3:02:01", 0
m_clock2:    db "clock 3:02:01", 0
s_dbl:       db "0.625", 0
m_dbl:       db "double 0.625", 0
m_arena:     db "arena", 0
m_steal:     db "buf steal", 0
fmt1:         db `%s/%d/%u/%x`, 0
fmt1_out:     db `hello/-42/7/2a`, 0
m_printf:    db "buf_printf", 0
fmt2:         db "%04u", 0
m_pad:       db "buf_printf pad", 0
fmt3:         db "%S", 0
m_span:      db "buf_printf span", 0
esc_in:        db 'a', '"', 'b', 0x5C, 'c', 0x0A, 'd'
esc_in_len:   equ $ - esc_in
esc_out:       db 'a', 0x5C, '"', 'b', 0x5C, 0x5C, 'c', 0x5C, 'u', '0', '0', '0', 'a', 'd', 0
m_esc:       db "json escape", 0
m_logmod:    db "test", 0
fmt_log:     db "value=%d token=%s end", 0
s_log_secret: db "s3cr3tX", 0
secret_probe: db "s3cr3t", 0
ok_msg:      db "test_util: all checks passed", 10
ok_len:      equ $ - ok_msg
