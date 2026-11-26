; -----------------------------------------------------------------------------
; string.asm — C-string helpers, integer parsing/formatting, base64, hex.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_free
extern memcpy_fast

section .text

; -----------------------------------------------------------------------------
; u64 pg_strlen(const char* s)
; -----------------------------------------------------------------------------
global pg_strlen
pg_strlen:
    xor     rax, rax
.loop:
    cmp     byte [rdi + rax], 0
    je      .done
    inc     rax
    jmp     .loop
.done:
    ret

; -----------------------------------------------------------------------------
; i32 pg_strcmp(const char* a, const char* b)  — like C strcmp
; -----------------------------------------------------------------------------
global pg_strcmp
pg_strcmp:
.loop:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, cl
    jne     .diff
    test    al, al
    jz      .eq
    inc     rdi
    inc     rsi
    jmp     .loop
.eq:
    xor     eax, eax
    ret
.diff:
    sub     eax, ecx
    ret

; i32 pg_strncmp(const char* a, const char* b, u64 n)
global pg_strncmp
pg_strncmp:
    test    rdx, rdx
    jz      .eq
.loop:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, cl
    jne     .diff
    test    al, al
    jz      .eq
    inc     rdi
    inc     rsi
    dec     rdx
    jnz     .loop
.eq:
    xor     eax, eax
    ret
.diff:
    sub     eax, ecx
    ret

; -----------------------------------------------------------------------------
; u64 pg_strcaseeq(const char* a, const char* b) -> 1 equal / 0 (ASCII)
; -----------------------------------------------------------------------------
global pg_strcaseeq
pg_strcaseeq:
.loop:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, 'A'
    jb      .a_ok
    cmp     al, 'Z'
    ja      .a_ok
    add     al, 32
.a_ok:
    cmp     cl, 'A'
    jb      .b_ok
    cmp     cl, 'Z'
    ja      .b_ok
    add     cl, 32
.b_ok:
    cmp     al, cl
    jne     .ne
    test    al, al
    jz      .eq
    inc     rdi
    inc     rsi
    jmp     .loop
.eq:
    mov     eax, 1
    ret
.ne:
    xor     eax, eax
    ret

; -----------------------------------------------------------------------------
; u64 pg_strspan_eq(const char* s, u64 len, const char* cstr) -> 1/0
; -----------------------------------------------------------------------------
global pg_strspan_eq
pg_strspan_eq:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi                ; s
    mov     r12, rsi                ; len
    mov     r13, rdx                ; cstr
    xor     rcx, rcx
.loop:
    cmp     rcx, r12
    jae     .span_end
    movzx   eax, byte [r13 + rcx]
    test    al, al
    jz      .ne                     ; cstr shorter
    movzx   edx, byte [rbx + rcx]
    cmp     al, dl
    jne     .ne
    inc     rcx
    jmp     .loop
.span_end:
    cmp     byte [r13 + rcx], 0
    jne     .ne                     ; cstr longer
    mov     eax, 1
    jmp     .out
.ne:
    xor     eax, eax
.out:
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 pg_str_starts_with(const char* s, const char* prefix) -> 1/0
; -----------------------------------------------------------------------------
global pg_str_starts_with
pg_str_starts_with:
.loop:
    movzx   eax, byte [rsi]
    test    al, al
    jz      .yes
    movzx   ecx, byte [rdi]
    cmp     al, cl
    jne     .no
    inc     rdi
    inc     rsi
    jmp     .loop
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; -----------------------------------------------------------------------------
; char* pg_strdup(const char* s)
; -----------------------------------------------------------------------------
global pg_strdup
pg_strdup:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    test    rdi, rdi
    jz      .null
    call    pg_strlen
    lea     r12, [rax + 1]
    mov     rdi, r12
    call    pg_malloc
    mov     rdi, rax
    mov     rsi, rbx
    mov     rdx, r12
    call    memcpy_fast
    pop     r12
    pop     rbx
    pop     rbp
    ret
.null:
    mov     edi, 1
    call    pg_malloc
    mov     byte [rax], 0
    pop     r12
    pop     rbx
    pop     rbp
    ret

; char* pg_strndup(const char* s, u64 n)
global pg_strndup
pg_strndup:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    test    rdi, rdi
    jz      .null
    xor     rcx, rcx
.scan:
    cmp     rcx, r12
    jae     .scan_done
    cmp     byte [rbx + rcx], 0
    je      .scan_done
    inc     rcx
    jmp     .scan
.scan_done:
    mov     r12, rcx
    lea     rdi, [r12 + 1]
    call    pg_malloc
    mov     rdi, rax
    mov     rsi, rbx
    mov     rdx, r12
    call    memcpy_fast
    mov     byte [rdi + r12], 0
    pop     r12
    pop     rbx
    pop     rbp
    ret
.null:
    mov     edi, 1
    call    pg_malloc
    mov     byte [rax], 0
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 pg_parse_u64(const char* s, u64 len, u64* out) -> 1 ok / 0 fail
; Strict decimal digits; rejects overflow.
; -----------------------------------------------------------------------------
global pg_parse_u64
pg_parse_u64:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi                ; s
    mov     r12, rsi                ; len
    mov     r13, rdx                ; out
    test    r12, r12
    jz      .fail
    xor     r14, r14                ; acc
    xor     rcx, rcx
.loop:
    cmp     rcx, r12
    jae     .done
    movzx   eax, byte [rbx + rcx]
    sub     al, '0'
    cmp     al, 9
    ja      .fail
    movzx   r9, al                  ; digit
    ; overflow check: acc > (MAX - d) / 10
    mov     rax, -1
    sub     rax, r9                 ; MAX - d
    xor     rdx, rdx
    push    r9
    mov     r9, 10
    div     r9                      ; rax = (MAX-d)/10
    pop     r9
    cmp     r14, rax
    ja      .fail
    imul    r14, r14, 10
    add     r14, r9
    inc     rcx
    jmp     .loop
.done:
    test    r13, r13
    jz      .no_out
    mov     [r13], r14
.no_out:
    mov     eax, 1
    jmp     .out
.fail:
    xor     eax, eax
.out:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 pg_parse_i64(const char* s, u64 len, i64* out) -> 1 ok / 0 fail
; -----------------------------------------------------------------------------
global pg_parse_i64
pg_parse_i64:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    test    r12, r12
    jz      .fail
    xor     r14, r14
    cmp     byte [rbx], '-'
    jne     .parse
    mov     r14, 1
    inc     rbx
    dec     r12
    jz      .fail
.parse:
    mov     rdi, rbx
    mov     rsi, r12
    lea     rdx, [rsp]
    call    pg_parse_u64
    test    eax, eax
    jz      .fail
    mov     rcx, [rsp]
    test    r14, r14
    jz      .pos
    neg     rcx
.pos:
    test    r13, r13
    jz      .no_out
    mov     [r13], rcx
.no_out:
    mov     eax, 1
    jmp     .out
.fail:
    xor     eax, eax
.out:
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 pg_u64_to_dec(u64 v, char* out) -> chars written (no NUL); out >= 20B
; -----------------------------------------------------------------------------
global pg_u64_to_dec
pg_u64_to_dec:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32                 ; 20-byte scratch
    mov     rbx, rdi                ; v
    mov     r12, rsi                ; out
    lea     r13, [rsp + 19]         ; scratch cursor, written downward
    xor     r14, r14                ; digit count
.digit_loop:
    mov     rax, rbx
    xor     rdx, rdx
    mov     rcx, 10
    div     rcx                     ; rax = v/10, rdx = v%10
    add     dl, '0'
    mov     [r13], dl
    dec     r13
    inc     r14
    mov     rbx, rax
    test    rbx, rbx
    jnz     .digit_loop
    ; digits are at [r13+1 .. r13+r14]
    lea     rsi, [r13 + 1]
    mov     rdi, r12
    mov     rdx, r14
    call    memcpy_fast
    mov     rax, r14
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; u64 pg_i64_to_dec(i64 v, char* out) -> len
global pg_i64_to_dec
pg_i64_to_dec:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    test    rbx, rbx
    jns     .pos
    mov     byte [r12], '-'
    neg     rbx
    mov     rdi, rbx
    lea     rsi, [r12 + 1]
    call    pg_u64_to_dec
    inc     rax
    jmp     .out
.pos:
    mov     rdi, rbx
    mov     rsi, r12
    call    pg_u64_to_dec
.out:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; u64 pg_u64_to_hex(u64 v, char* out, u64 mindigits) -> len (lowercase)
global pg_u64_to_hex
pg_u64_to_hex:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi                ; v
    mov     r12, rsi                ; out
    mov     r13, rdx                ; mindigits
    xor     rcx, rcx                ; digit count
.loop:
    mov     rax, rbx
    and     eax, 0xF
    cmp     al, 10
    jb      .digit
    add     al, 'a' - 10
    jmp     .store
.digit:
    add     al, '0'
.store:
    ; write at out + max(mindigits, ndigits) - ndigits - 1... simplest:
    ; build in temp then copy.
    mov     [r12 + rcx], al         ; provisional: forward into out (reversed later)
    inc     rcx
    shr     rbx, 4
    jnz     .loop
    ; pad
    cmp     rcx, r13
    jae     .norepad
    mov     r14, rcx
.pad:
    mov     byte [r12 + r14], '0'
    inc     r14
    cmp     r14, r13
    jb      .pad
    mov     rcx, r13
.norepad:
    ; reverse rcx bytes at r12
    xor     r8, r8                  ; left
    mov     r9, rcx
    dec     r9                      ; right
.rev:
    cmp     r8, r9
    jae     .done
    movzx   eax, byte [r12 + r8]
    movzx   edx, byte [r12 + r9]
    mov     [r12 + r8], dl
    mov     [r12 + r9], al
    inc     r8
    dec     r9
    jmp     .rev
.done:
    mov     rax, rcx
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 pg_hex_nibble(char c) -> 0..15 or -1
; -----------------------------------------------------------------------------
global pg_hex_nibble
pg_hex_nibble:
    movzx   eax, dil
    cmp     al, '0'
    jb      .bad
    cmp     al, '9'
    jbe     .dec
    cmp     al, 'A'
    jb      .bad
    cmp     al, 'F'
    jbe     .up
    cmp     al, 'a'
    jb      .bad
    cmp     al, 'f'
    jbe     .low
.bad:
    mov     rax, -1
    ret
.dec:
    sub     eax, '0'
    ret
.up:
    sub     eax, 'A' - 10
    ret
.low:
    sub     eax, 'a' - 10
    ret

; i64 pg_hex_decode(const char* s, u64 len, u8* out) -> decoded len or -1
global pg_hex_decode
pg_hex_decode:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    test    r12, r12
    jz      .zero
    test    rsi, 1
    jnz     .fail
    shr     r12, 1
    xor     rcx, rcx
.loop:
    cmp     rcx, r12
    jae     .done
    movzx   edi, byte [rbx + rcx*2]
    call    pg_hex_nibble
    mov     r14, rax
    cmp     r14, -1
    je      .fail
    movzx   edi, byte [rbx + rcx*2 + 1]
    call    pg_hex_nibble
    cmp     rax, -1
    je      .fail
    shl     r14, 4
    or      r14, rax
    mov     [r13 + rcx], r14b
    inc     rcx
    jmp     .loop
.done:
    mov     rax, rcx
    jmp     .out
.zero:
    xor     eax, eax
    jmp     .out
.fail:
    mov     rax, -1
.out:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; Base64 (standard alphabet, '=' padding)
; -----------------------------------------------------------------------------
section .rodata
b64_alphabet: db "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

section .text

; u64 pg_b64_encode(const u8* src, u64 n, char* out) -> out len
global pg_b64_encode
pg_b64_encode:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi                ; src
    mov     r12, rsi                ; n
    mov     r13, rdx                ; out
    xor     r14, r14                ; src idx
    xor     r15, r15                ; out idx
.loop:
    mov     rdx, r12
    sub     rdx, r14
    cmp     rdx, 3
    jb      .tail
    ; take 3 bytes big-endian in eax (low 24 bits)
    movzx   eax, byte [rbx + r14]
    shl     eax, 16
    movzx   ecx, byte [rbx + r14 + 1]
    shl     ecx, 8
    or      eax, ecx
    movzx   ecx, byte [rbx + r14 + 2]
    or      eax, ecx
    ; 4 sextets
    mov     ecx, eax
    shr     ecx, 18
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15], cl
    mov     ecx, eax
    shr     ecx, 12
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15 + 1], cl
    mov     ecx, eax
    shr     ecx, 6
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15 + 2], cl
    and     eax, 0x3F
    movzx   eax, byte [b64_alphabet + rax]
    mov     [r13 + r15 + 3], al
    add     r14, 3
    add     r15, 4
    jmp     .loop
.tail:
    test    rdx, rdx
    jz      .done
    cmp     rdx, 1
    je      .one
    ; two bytes -> 12 bits
    movzx   eax, byte [rbx + r14]
    shl     eax, 16
    movzx   ecx, byte [rbx + r14 + 1]
    shl     ecx, 8
    or      eax, ecx
    mov     ecx, eax
    shr     ecx, 18
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15], cl
    mov     ecx, eax
    shr     ecx, 12
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15 + 1], cl
    mov     ecx, eax
    shr     ecx, 6
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15 + 2], cl
    mov     byte [r13 + r15 + 3], '='
    add     r15, 4
    jmp     .done
.one:
    movzx   eax, byte [rbx + r14]
    shl     eax, 16
    mov     ecx, eax
    shr     ecx, 18
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15], cl
    mov     ecx, eax
    shr     ecx, 12
    and     ecx, 0x3F
    movzx   ecx, byte [b64_alphabet + rcx]
    mov     [r13 + r15 + 1], cl
    mov     byte [r13 + r15 + 2], '='
    mov     byte [r13 + r15 + 3], '='
    add     r15, 4
.done:
    mov     rax, r15
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i64 pg_b64_decode(const char* src, u64 n, u8* out) -> decoded len or -1
global pg_b64_decode
pg_b64_decode:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi                ; src
    mov     r12, rsi                ; n
    mov     r13, rdx                ; out
    xor     r14, r14                ; src idx
    xor     r15, r15                ; out idx
    xor     rcx, rcx                ; 6-bit accumulator
    xor     r8, r8                  ; chars in current group
.loop:
    cmp     r14, r12
    jae     .flush
    movzx   rax, byte [rbx + r14]
    inc     r14
    cmp     al, '='
    je      .flush                  ; padding ends the data
    ; classify: digits first, then letters, then symbols
    cmp     al, '0'
    jb      .not_digit
    cmp     al, '9'
    jbe     .d
.not_digit:
    cmp     al, 'A'
    jb      .not_upper
    cmp     al, 'Z'
    jbe     .u
.not_upper:
    cmp     al, 'a'
    jb      .not_lower
    cmp     al, 'z'
    jbe     .l
.not_lower:
    cmp     al, '+'
    je      .plus
    cmp     al, '/'
    je      .slash
    mov     r9, -1
    jmp     .store                  ; invalid
.u:
    sub     eax, 'A'
    jmp     .have
.l:
    sub     eax, 'a' - 26
    jmp     .have
.d:
    sub     eax, '0' - 52
    jmp     .have
.plus:
    mov     eax, 62
    jmp     .have
.slash:
    mov     eax, 63
.have:
    mov     r9, rax
.store:
    cmp     r9, -1
    je      .fail
    shl     rcx, 6
    or      rcx, r9
    inc     r8
    cmp     r8, 4
    jb      .loop
    ; full group: 24 bits in rcx -> 3 bytes
    mov     rdx, rcx
    shr     rdx, 16
    mov     [r13 + r15], dl
    mov     rdx, rcx
    shr     rdx, 8
    mov     [r13 + r15 + 1], dl
    mov     [r13 + r15 + 2], cl
    add     r15, 3
    xor     rcx, rcx
    xor     r8, r8
    jmp     .loop
.flush:
    ; process remaining group of 2 or 3 collected chars
    cmp     r8, 0
    je      .ok
    cmp     r8, 1
    je      .fail
    cmp     r8, 2
    je      .two
    cmp     r8, 3
    je      .three
    ; r8 == 4 handled in main loop
    jmp     .ok
.two:
    ; 12 bits: byte0 = rcx >> 4
    shr     rcx, 4
    mov     [r13 + r15], cl
    inc     r15
    jmp     .ok
.three:
    ; 18 bits: byte0 = rcx >> 10 ; byte1 = (rcx >> 2) & 0xFF
    mov     rdx, rcx
    shr     rdx, 10
    mov     [r13 + r15], dl
    mov     rdx, rcx
    shr     rdx, 2
    mov     [r13 + r15 + 1], dl
    add     r15, 2
    jmp     .ok
.ok:
    mov     rax, r15
    jmp     .out
.fail:
    mov     rax, -1
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 pg_parse_double(const char* s, u64 len, f64* out) -> 1 ok / 0 fail
; Simple decimal: [-]digits[.digits]  (sufficient for rate-limit values).
; -----------------------------------------------------------------------------
global pg_parse_double
pg_parse_double:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi                ; s
    mov     r12, rsi                ; len
    mov     r13, rdx                ; out
    test    r12, r12
    jz      .fail
    xor     r14, r14                ; negative flag
    xor     rcx, rcx                ; idx
    cmp     byte [rbx], '-'
    jne     .int_part
    mov     r14, 1
    inc     rcx
    cmp     rcx, r12
    jae     .fail
.int_part:
    xor     r15, r15                ; accumulated integer (int+frac digits)
    xor     r8, r8                  ; digits seen
    xor     r9, r9                  ; frac digit count
.iloop:
    cmp     rcx, r12
    jae     .fin
    movzx   eax, byte [rbx + rcx]
    cmp     al, '.'
    je      .dot
    sub     eax, '0'
    cmp     eax, 9
    ja      .fail
    imul    r15, r15, 10
    movzx   eax, al
    add     r15, rax
    inc     r8
    inc     rcx
    jmp     .iloop
.dot:
    inc     rcx
    cmp     rcx, r12
    jae     .fin                    ; trailing dot: treat as integer
.floop:
    cmp     rcx, r12
    jae     .fin
    movzx   eax, byte [rbx + rcx]
    sub     eax, '0'
    cmp     eax, 9
    ja      .fail
    imul    r15, r15, 10
    movzx   eax, al
    add     r15, rax
    inc     r9
    inc     r8
    inc     rcx
    jmp     .floop
.fin:
    test    r8, r8
    jz      .fail
    ; value = (double)r15 / 10^r9
    cvtsi2sd xmm0, r15
    test    r9, r9
    jz      .sign
    ; compute 10^r9 as integer (r9 <= 18 is safe; beyond, clamp)
    mov     rax, 1
    mov     rcx, r9
    cmp     rcx, 18
    jbe     .pow
    mov     rcx, 18
.pow:
    imul    rax, rax, 10
    dec     rcx
    jnz     .pow
    cvtsi2sd xmm1, rax
    divsd   xmm0, xmm1
.sign:
    test    r14, r14
    jz      .store
    mov     rax, 0x8000000000000000
    movq    xmm1, rax
    xorps   xmm0, xmm1
.store:
    test    r13, r13
    jz      .no_out
    movq    [r13], xmm0
.no_out:
    mov     eax, 1
    jmp     .out
.fail:
    xor     eax, eax
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 pg_parse_clock_time(const char* s, u64 len, u64* out_ms)
; Parses "SS", "MM:SS", "HH:MM:SS" into milliseconds.  1 ok / 0 fail.
; -----------------------------------------------------------------------------
global pg_parse_clock_time
pg_parse_clock_time:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi                ; s
    mov     r12, rsi                ; len
    mov     r13, rdx                ; out
    xor     r14, r14                ; accumulated seconds
    xor     rcx, rcx                ; idx
    xor     r8, r8                  ; current segment value
    xor     r9, r9                  ; segment has digits
.loop:
    cmp     rcx, r12
    jae     .end
    movzx   eax, byte [rbx + rcx]
    cmp     al, '0'
    jb      .fail
    cmp     al, '9'
    ja      .maybe_colon
    sub     eax, '0'
    imul    r8, r8, 10
    add     r8, rax
    mov     r9, 1
    inc     rcx
    jmp     .loop
.maybe_colon:
    cmp     al, ':'
    jne     .fail
    test    r9, r9
    jz      .fail
    imul    r14, r14, 60
    add     r14, r8
    xor     r8, r8
    xor     r9, r9
    inc     rcx
    jmp     .loop
.end:
    test    r9, r9
    jz      .fail
    imul    r14, r14, 60
    add     r14, r8
    imul    rax, r14, 1000
    test    r13, r13
    jz      .no_out
    mov     [r13], rax
.no_out:
    mov     eax, 1
    jmp     .out
.fail:
    xor     eax, eax
.out:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
