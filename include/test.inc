; -----------------------------------------------------------------------------
; test.inc — minimal unit test helpers for PG (NASM).
;
;   CHECK_U64 reg, imm, "msg"     — compare register to immediate
;   CHECK_I64 reg, imm, "msg"     — signed compare
;   CHECK_STR reg, "expected", "msg" — NUL-terminated string compare
;   CHECK_TRUE reg, "msg"         — register must be nonzero
;   CHECK_FALSE reg, "msg"        — register must be zero
;
; Message strings are emitted as inline data (jumped over); this keeps tests
; self-contained without needing a separate rodata label per assertion.
; -----------------------------------------------------------------------------

%ifndef TEST_INC
%define TEST_INC

%include "pg.inc"

extern test_fail
extern test_check_str

%macro CHECK_U64 3
    cmp     %1, %2
    je      %%ok
    lea     rdi, [%%msg]
    call    test_fail
%%msg:
    db      %3, 0
%%ok:
%endmacro

%macro CHECK_I64 3
    cmp     %1, %2
    je      %%ok
    lea     rdi, [%%msg]
    call    test_fail
%%msg:
    db      %3, 0
%%ok:
%endmacro

%macro CHECK_TRUE 2
    test    %1, %1
    jnz     %%ok
    lea     rdi, [%%msg]
    call    test_fail
%%msg:
    db      %2, 0
%%ok:
%endmacro

%macro CHECK_FALSE 2
    test    %1, %1
    jz      %%ok
    lea     rdi, [%%msg]
    call    test_fail
%%msg:
    db      %2, 0
%%ok:
%endmacro

; CHECK_STR got_reg, "expected", "msg"
%macro CHECK_STR 3
    push    rdi
    push    rsi
    push    rdx
    push    rcx
    push    rax
    sub     rsp, 8
    mov     rdi, %1
    lea     rsi, [%2]
    lea     rdx, [%%msg]
    call    test_check_str
    add     rsp, 8
    pop     rax
    pop     rcx
    pop     rdx
    pop     rsi
    pop     rdi
    jmp     %%ok
%%msg:
    db      %3, 0
%%ok:
%endmacro

%endif
