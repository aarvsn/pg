; -----------------------------------------------------------------------------
; test_json.asm — JSON parser tests.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern arena_create
extern arena_destroy
extern json_parse
extern json_obj_get
extern json_arr_get
extern json_get_u64
extern json_get_str
extern json_get_strlen
extern json_get_bool
extern json_get_f64
extern json_type
extern pg_strcmp
extern pg_strlen
extern exit

section .data
j1: db `{"op":10,"d":{"heartbeat_interval":41250,"v":8}}`, 0
j1_len equ $ - j1 - 1

j2: db `{"snow":1300000000000000000,"neg":-9007199254740993,"f":0.625,"arr":[1,2,3],"empty":{},"n":null,"t":true,"f2":false}`, 0
j2_len equ $ - j2 - 1

j3: db '{"esc":"a', 0x5C, '"', 'b', 0x5C, 0x5C, 'c', 0x5C, 'n', 'd","uni":"', 0x5C, 'u0041', 0x5C, 'u00e9', 0x5C, 'uD83D', 0x5C, 'uDE00', '"}', 0
j3_len equ $ - j3 - 1

j4: db `{"trunc":`, 0
j4_len equ $ - j4 - 1

j5: db `{"x":1}garbage`, 0
j5_len equ $ - j5 - 1

j6: db `[[[[[[[[[["deep"]]]]]]]]]]`, 0
j6_len equ $ - j6 - 1

j7: db `{"nested":{"list":[{"k":"v1"},{"k":"v2"}]}}`, 0
j7_len equ $ - j7 - 1

f0625: dq 0x3FE4000000000000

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

    ; ---- j1: gateway hello ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j1
    mov     edx, j1_len
    call    json_parse
    CHECK_TRUE rax, "j1 parse"
    mov     rdi, rax
    mov     rsi, .s_op
    call    json_obj_get
    CHECK_TRUE rax, "j1 op"
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    CHECK_U64 rax, 10, "j1 op value"
    ; nested d.heartbeat_interval
    mov     rdi, rbx
    ; reuse root: reparse
    mov     rdi, rbx
    mov     rsi, j1
    mov     edx, j1_len
    call    json_parse
    mov     rdi, rax
    mov     rsi, .s_d
    call    json_obj_get
    mov     rdi, rax
    mov     rsi, .s_hb
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    CHECK_U64 rax, 41250, "j1 heartbeat_interval"
    mov     rdi, rbx
    call    arena_destroy

    ; ---- j2: numbers, arrays, literals ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j2
    mov     edx, j2_len
    call    json_parse
    CHECK_TRUE rax, "j2 parse"
    mov     r12, rax                ; root
    ; snowflake exact
    mov     rdi, r12
    mov     rsi, .s_snow
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    mov     r13, 1300000000000000000
    cmp     rax, r13
    je      .ok_snow
    mov     rdi, .m_snow
    call    test_fail
.ok_snow:
    ; negative beyond f53
    mov     rdi, r12
    mov     rsi, .s_neg
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    mov     r13, -9007199254740993
    cmp     rax, r13
    je      .ok_neg
    mov     rdi, .m_neg
    call    test_fail
.ok_neg:
    ; double 0.625
    mov     rdi, r12
    mov     rsi, .s_f
    call    json_obj_get
    mov     rdi, rax
    call    json_get_f64
    movq    rax, xmm0
    mov     rcx, [f0625]
    cmp     rax, rcx
    je      .ok_dbl
    mov     rdi, .m_dbl
    call    test_fail
.ok_dbl:
    ; array [1,2,3]
    mov     rdi, r12
    mov     rsi, .s_arr
    call    json_obj_get
    mov     rdi, rax
    mov     esi, 2
    call    json_arr_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_u64
    CHECK_U64 rax, 3, "j2 arr[2]"
    ; empty object type
    mov     rdi, r12
    mov     rsi, .s_empty
    call    json_obj_get
    mov     rdi, rax
    call    json_type
    CHECK_U64 rax, JSON_OBJECT, "j2 empty obj type"
    mov     rdi, r12
    mov     rsi, .s_empty
    call    json_obj_get
    mov     rax, [rax + jval.nchild]
    CHECK_U64 rax, 0, "j2 empty nchild"
    ; null / true / false
    mov     rdi, r12
    mov     rsi, .s_n
    call    json_obj_get
    mov     rdi, rax
    call    json_type
    CHECK_U64 rax, JSON_NULL, "j2 null"
    mov     rdi, r12
    mov     rsi, .s_t
    call    json_obj_get
    mov     rdi, rax
    mov     esi, 0
    call    json_get_bool
    CHECK_U64 rax, 1, "j2 true"
    mov     rdi, r12
    mov     rsi, .s_f2
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_bool
    CHECK_U64 rax, 0, "j2 false"
    mov     rdi, rbx
    call    arena_destroy

    ; ---- j3: escapes and unicode ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j3
    mov     edx, j3_len
    call    json_parse
    CHECK_TRUE rax, "j3 parse"
    mov     r12, rax
    mov     rdi, r12
    mov     rsi, .s_esc
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     rdi, rax
    mov     rsi, .s_esc_exp
    call    pg_strcmp
    test    eax, eax
    jz      .ok_esc
    mov     rdi, .m_esc
    call    test_fail
.ok_esc:
    ; unicode: A é 😀 (4 bytes f0 9f 98 80)
    mov     rdi, r12
    mov     rsi, .s_uni
    call    json_obj_get
    mov     r13, rax
    mov     rdi, r13
    call    json_get_strlen
    CHECK_U64 rax, 7, "j3 uni len"
    mov     rdi, r13
    xor     esi, esi
    call    json_get_str
    movzx   ecx, byte [rax + 3]
    cmp     cl, 0xF0
    jne     .fail_uni
    movzx   ecx, byte [rax + 6]
    cmp     cl, 0x80
    jne     .fail_uni
    jmp     .ok_uni
.fail_uni:
    mov     rdi, .m_uni
    call    test_fail
.ok_uni:
    mov     rdi, rbx
    call    arena_destroy

    ; ---- j4: truncated must fail ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j4
    mov     edx, j4_len
    call    json_parse
    CHECK_FALSE rax, "j4 truncated fails"
    mov     rdi, rbx
    call    arena_destroy

    ; ---- j5: trailing garbage must fail ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j5
    mov     edx, j5_len
    call    json_parse
    CHECK_FALSE rax, "j5 trailing fails"
    mov     rdi, rbx
    call    arena_destroy

    ; ---- j6: depth 10 ok ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j6
    mov     edx, j6_len
    call    json_parse
    CHECK_TRUE rax, "j6 deep ok"
    mov     rdi, rbx
    call    arena_destroy

    ; ---- j7: nested walk ----
    call    arena_create
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, j7
    mov     edx, j7_len
    call    json_parse
    CHECK_TRUE rax, "j7 parse"
    mov     rdi, rax
    mov     rsi, .s_nested
    call    json_obj_get
    mov     rdi, rax
    mov     rsi, .s_list
    call    json_obj_get
    mov     rdi, rax
    mov     esi, 1
    call    json_arr_get
    mov     rdi, rax
    mov     rsi, .s_k
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     rdi, rax
    mov     rsi, .s_v2
    call    pg_strcmp
    test    eax, eax
    jz      .ok_j7
    mov     rdi, .m_j7
    call    test_fail
.ok_j7:
    mov     rdi, rbx
    call    arena_destroy

    ; ---- done ----
    mov     rdi, .ok_msg
    mov     rax, 1
    mov     rsi, rdi
    mov     edi, 1
    mov     rdx, .ok_len
    syscall
    xor     eax, eax
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
.s_op:     db "op", 0
.s_d:      db "d", 0
.s_hb:     db "heartbeat_interval", 0
.s_snow:   db "snow", 0
.s_neg:    db "neg", 0
.s_f:      db "f", 0
.s_arr:    db "arr", 0
.s_empty:  db "empty", 0
.s_n:      db "n", 0
.s_t:      db "t", 0
.s_f2:     db "f2", 0
.s_esc:    db "esc", 0
.s_esc_exp: db 'a"b\c', 0x0A, 'd', 0
.s_uni:    db "uni", 0
.s_nested: db "nested", 0
.s_list:   db "list", 0
.s_k:      db "k", 0
.s_v2:     db "v2", 0
.m_snow:   db "snowflake exact", 0
.m_neg:    db "neg exact", 0
.m_dbl:    db "double bits", 0
.m_esc:    db "escapes", 0
.m_uni:    db "unicode escapes", 0
.m_j7:     db "nested walk", 0
.ok_msg:   db "test_json: all checks passed", 10
.ok_len:   equ $ - .ok_msg
