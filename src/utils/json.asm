; -----------------------------------------------------------------------------
; json.asm — JSON parser producing arena-allocated value trees, plus
; accessors.  Numbers that are integral are stored EXACTLY as i64 (Discord
; snowflakes exceed 2^53 and must not lose precision); other numbers are
; stored as f64 bits.
;
; Requires NUL-terminated input (strtod may scan ahead); `len` bounds are
; enforced for everything else.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_free
extern arena_alloc
extern arena_memdup
extern memcpy_fast
extern strtod

section .data
align 8
json_err_pos:   dq -1               ; byte offset of parse failure, -1 if none

section .text

; -----------------------------------------------------------------------------
; helpers
; -----------------------------------------------------------------------------

; const char* jp_skip_ws(const char* p, const char* end)
global jp_skip_ws
jp_skip_ws:
.loop:
    cmp     rdi, rsi
    jae     .done
    movzx   eax, byte [rdi]
    cmp     al, ' '
    je      .adv
    cmp     al, 9
    je      .adv
    cmp     al, 10
    je      .adv
    cmp     al, 13
    je      .adv
    ret
.adv:
    inc     rdi
    jmp     .loop
.done:
    ret

; jval* jval_alloc(arena_t* a, u32 type)
global jval_alloc
jval_alloc:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     rdi, rbx
    mov     esi, JVAL_SIZE
    call    arena_alloc
    ; zero it
    mov     rcx, JVAL_SIZE / 8
    xor     rdx, rdx
.zloop:
    mov     qword [rax + rdx*8], 0
    inc     rdx
    cmp     rdx, rcx
    jb      .zloop
    mov     [rax + jval.type], r12d
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: mark error at position (rdi = start of input, rsi = bad pos)
jp_fail:
    mov     rax, rsi
    sub     rax, rdi
    mov     [json_err_pos], rax
    xor     eax, eax
    ret

; -----------------------------------------------------------------------------
; string parsing: rdi = arena, rsi = p (at opening quote), rdx = end
; returns: rax = char* (arena, NUL-terminated, unescaped)
;          rcx = length (without NUL)
;          rdx = new p (after closing quote)
;          on error rax = 0
; -----------------------------------------------------------------------------
global jp_parse_string
jp_parse_string:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    ; rbx = arena, r12 = p, r13 = end, r14 = src content start (p+1)
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    ; must start with '"'
    cmp     r12, r13
    jae     .fail
    cmp     byte [r12], '"'
    jne     .fail
    inc     r12                     ; skip quote
    mov     r14, r12
    ; first pass: find closing quote, remember if escapes present
    xor     r15, r15                ; has_esc
.scan:
    cmp     r12, r13
    jae     .fail
    movzx   eax, byte [r12]
    cmp     al, '"'
    je      .scan_done
    cmp     al, '\'
    je      .esc
    cmp     al, 0x20
    jb      .fail                   ; raw control char
    inc     r12
    jmp     .scan
.esc:
    mov     r15, 1
    inc     r12
    cmp     r12, r13
    jae     .fail
    inc     r12                     ; skip escaped char (\uXXXX extra handled later)
    jmp     .scan
.scan_done:
    ; r14..r12 = content span (r12 points at closing quote)
    ; compute output length (unescaped)
    mov     rdi, r14
    mov     rsi, r12
    call    jp_unescaped_len        ; rax = out len; also validates escapes
    test    rax, rax
    js      .fail                   ; -1 => invalid escape
    mov     [rsp], rax              ; out len
    ; allocate len+1 from arena
    lea     rsi, [rax + 1]
    mov     rdi, rbx
    call    arena_alloc
    mov     [rsp + 8], rax          ; out ptr
    ; unescape
    mov     rdi, rax                ; out
    mov     rsi, r14                ; src content
    mov     rdx, r12                ; content end
    call    jp_unescape_into
    ; rax = written length
    mov     rcx, rax
    mov     rdx, r12
    inc     rdx                     ; past closing quote
    mov     rax, [rsp + 8]
    mov     byte [rax + rcx], 0     ; NUL-terminate (arena alloc gave len+1)
    jmp     .out
.fail:
    xor     eax, eax
    xor     ecx, ecx
    mov     rdx, r13
.out:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i64 jp_unescaped_len(const char* p, const char* end)
; Length of the unescaped form; validates escapes.  -1 on error.
global jp_unescaped_len
jp_unescaped_len:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi                ; p
    mov     r12, rsi                ; end
    xor     r13, r13                ; length
.loop:
    cmp     rbx, r12
    jae     .done
    movzx   eax, byte [rbx]
    cmp     al, '\'
    je      .esc
    inc     r13
    inc     rbx
    jmp     .loop
.esc:
    inc     rbx
    cmp     rbx, r12
    jae     .bad
    movzx   eax, byte [rbx]
    cmp     al, '"'
    je      .one
    cmp     al, '\'
    je      .one
    cmp     al, '/'
    je      .one
    cmp     al, 'b'
    je      .one
    cmp     al, 'f'
    je      .one
    cmp     al, 'n'
    je      .one
    cmp     al, 'r'
    je      .one
    cmp     al, 't'
    je      .one
    cmp     al, 'u'
    je      .uni
.bad:
    mov     rax, -1
    jmp     .out
.one:
    inc     r13
    add     rbx, 2
    jmp     .loop
.uni:
    ; \uXXXX: 4 hex digits required
    add     rbx, 5
    cmp     rbx, r12
    ja      .bad
    ; validate hex
    mov     rcx, rbx
    sub     rcx, 4                  ; first hex digit position
.hexchk:
    movzx   eax, byte [rcx]
    cmp     al, '0'
    jb      .bad
    cmp     al, '9'
    jbe     .hexok
    cmp     al, 'A'
    jb      .bad
    cmp     al, 'F'
    jbe     .hexok
    cmp     al, 'a'
    jb      .bad
    cmp     al, 'f'
    ja      .bad
.hexok:
    inc     rcx
    cmp     rcx, rbx
    jb      .hexchk
    ; read the code unit to detect surrogate pair / encoding size
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rdi, rbx
    sub     rdi, 4
    mov     rsi, rbx
    call    jp_hex4
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    cmp     rax, -1
    je      .bad
    mov     rcx, rax                ; code unit
    cmp     rcx, 0xD800
    jb      .u_norm
    cmp     rcx, 0xDFFF
    ja      .u_norm
    ; surrogate: must be high surrogate followed by \uDC00-DFFF
    cmp     rcx, 0xDBFF
    ja      .bad
    ; expect "\u" next
    lea     rax, [rbx]
    cmp     rax, r12
    jae     .bad
    cmp     byte [rbx], '\'
    jne     .bad
    lea     rax, [rbx + 1]
    cmp     rax, r12
    jae     .bad
    cmp     byte [rbx + 1], 'u'
    jne     .bad
    add     rbx, 6                  ; skip \u of low surrogate (4 digits checked below)
    cmp     rbx, r12
    ja      .bad
    ; validate low hex digits
    mov     rcx, rbx
    sub     rcx, 4
.hexchk2:
    movzx   eax, byte [rcx]
    cmp     al, '0'
    jb      .bad
    cmp     al, '9'
    jbe     .hexok2
    cmp     al, 'A'
    jb      .bad
    cmp     al, 'F'
    jbe     .hexok2
    cmp     al, 'a'
    jb      .bad
    cmp     al, 'f'
    ja      .bad
.hexok2:
    inc     rcx
    cmp     rcx, rbx
    jb      .hexchk2
    ; low surrogate value check
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rdi, rbx
    sub     rdi, 4
    mov     rsi, rbx
    call    jp_hex4
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    cmp     rax, -1
    je      .bad
    cmp     rax, 0xDC00
    jb      .bad
    cmp     rax, 0xDFFF
    ja      .bad
    add     r13, 4                  ; surrogate pair encodes to 4 UTF-8 bytes
    jmp     .loop
.u_norm:
    ; 1-3 bytes UTF-8 (BMP non-surrogate)
    cmp     rcx, 0x80
    jb      .u1
    cmp     rcx, 0x800
    jb      .u2
    add     r13, 3
    jmp     .loop
.u1:
    inc     r13
    jmp     .loop
.u2:
    add     r13, 2
    jmp     .loop
.done:
    mov     rax, r13
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; u32 jp_hex4(const char* p4) — rdi = 4 hex chars. rax = value or -1.
jp_hex4:
    xor     eax, eax
    mov     ecx, 4
.loop:
    shl     eax, 4
    movzx   edx, byte [rdi]
    cmp     dl, '0'
    jb      .bad
    cmp     dl, '9'
    jbe     .dec
    cmp     dl, 'A'
    jb      .bad
    cmp     dl, 'F'
    jbe     .up
    cmp     dl, 'a'
    jb      .bad
    cmp     dl, 'f'
    ja      .bad
    sub     edx, 'a' - 10
    or      eax, edx
    inc     rdi
    dec     ecx
    jnz     .loop
    ret
.dec:
    sub     edx, '0'
    or      eax, edx
    inc     rdi
    dec     ecx
    jnz     .loop
    ret
.up:
    sub     edx, 'A' - 10
    or      eax, edx
    inc     rdi
    dec     ecx
    jnz     .loop
    ret
.bad:
    mov     rax, -1
    ret

; u64 jp_unescape_into(char* out, const char* p, const char* end)
; Writes unescaped bytes; returns count written.
global jp_unescape_into
jp_unescape_into:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                ; out cursor (base in r15)
    mov     r12, rsi                ; p
    mov     r13, rdx                ; end
    mov     r15, rdi                ; out base
    mov     r14, rdi                ; out cursor
.loop:
    cmp     r12, r13
    jae     .done
    movzx   eax, byte [r12]
    cmp     al, '\'
    je      .esc
    mov     [r14], al
    inc     r14
    inc     r12
    jmp     .loop
.esc:
    inc     r12
    movzx   eax, byte [r12]
    cmp     al, '"'
    je      .lit
    cmp     al, '\'
    je      .lit
    cmp     al, '/'
    je      .lit
    cmp     al, 'b'
    je      .b
    cmp     al, 'f'
    je      .f
    cmp     al, 'n'
    je      .n
    cmp     al, 'r'
    je      .r
    cmp     al, 't'
    je      .t
    cmp     al, 'u'
    je      .uni
    jmp     .done                   ; shouldn't happen (validated)
.lit:
    mov     [r14], al
    inc     r14
    inc     r12                     ; past the escaped char (backslash already skipped)
    jmp     .loop
.b:
    mov     byte [r14], 8
    inc     r14
    inc     r12
    jmp     .loop
.f:
    mov     byte [r14], 12
    inc     r14
    inc     r12
    jmp     .loop
.n:
    mov     byte [r14], 10
    inc     r14
    inc     r12
    jmp     .loop
.r:
    mov     byte [r14], 13
    inc     r14
    inc     r12
    jmp     .loop
.t:
    mov     byte [r14], 9
    inc     r14
    inc     r12
    jmp     .loop
.uni:
    ; r12 points at 'u'; hex digits at r12+1..r12+4
    lea     rdi, [r12 + 1]
    push    rdi
    push    rdi                         ; alignment pad
    call    jp_hex4
    pop     rdi
    pop     rdi
    cmp     rax, -1
    je      .done
    mov     ecx, eax                ; code unit
    cmp     ecx, 0xD800
    jb      .enc
    cmp     ecx, 0xDBFF
    ja      .done                   ; lone low surrogate (validated earlier)
    ; surrogate pair
    and     ecx, 0x3FF
    shl     ecx, 10
    lea     rdi, [r12 + 7]          ; low surrogate hex digits
    push    rdi
    push    rcx
    call    jp_hex4
    pop     rcx
    pop     rdi
    cmp     rax, -1
    je      .done
    and     eax, 0x3FF
    or      eax, ecx
    add     eax, 0x10000
    mov     ecx, eax                ; full code point
    ; 4-byte UTF-8
    mov     rdx, rcx
    shr     rdx, 18
    or      edx, 0xF0
    mov     [r14], dl
    mov     rdx, rcx
    shr     rdx, 12
    and     edx, 0x3F
    or      edx, 0x80
    mov     [r14 + 1], dl
    mov     rdx, rcx
    shr     rdx, 6
    and     edx, 0x3F
    or      edx, 0x80
    mov     [r14 + 2], dl
    mov     rdx, rcx
    and     rdx, 0x3F
    or      edx, 0x80
    mov     [r14 + 3], dl
    add     r14, 4
    add     r12, 11                 ; uXXXX + \uXXXX from first 'u'
    jmp     .loop
.enc:
    cmp     ecx, 0x80
    jb      .enc1
    cmp     ecx, 0x800
    jb      .enc2
    ; 3-byte
    mov     edx, ecx
    shr     edx, 12
    or      edx, 0xE0
    mov     [r14], dl
    mov     edx, ecx
    shr     edx, 6
    and     edx, 0x3F
    or      edx, 0x80
    mov     [r14 + 1], dl
    mov     edx, ecx
    and     edx, 0x3F
    or      edx, 0x80
    mov     [r14 + 2], dl
    add     r14, 3
    add     r12, 5
    jmp     .loop
.enc2:
    mov     edx, ecx
    shr     edx, 6
    or      edx, 0xC0
    mov     [r14], dl
    mov     edx, ecx
    and     edx, 0x3F
    or      edx, 0x80
    mov     [r14 + 1], dl
    add     r14, 2
    add     r12, 5
    jmp     .loop
.enc1:
    mov     [r14], cl
    inc     r14
    add     r12, 5
    jmp     .loop
.done:
    mov     rax, r14
    sub     rax, r15
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; number parsing: rdi = arena, rsi = p, rdx = end
; returns rax = jval* , rdx = new p   (rax = 0 on error)
; -----------------------------------------------------------------------------
global jp_parse_number
jp_parse_number:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 40
    mov     rbx, rdi                ; arena
    mov     r12, rsi                ; p
    mov     r13, rdx                ; end
    ; scan the number token
    mov     r14, r12                ; token start
    xor     r15, r15                ; is_float flag
.scan:
    cmp     r12, r13
    jae     .scan_done
    movzx   eax, byte [r12]
    cmp     al, '-'
    je      .adv
    cmp     al, '+'
    je      .adv
    cmp     al, '.'
    je      .dot
    cmp     al, 'e'
    je      .exp
    cmp     al, 'E'
    je      .exp
    cmp     al, '0'
    jb      .scan_done
    cmp     al, '9'
    ja      .scan_done
    jmp     .adv
.dot:
    mov     r15, 1
    jmp     .adv
.exp:
    mov     r15, 1
    jmp     .adv
.adv:
    inc     r12
    jmp     .scan
.scan_done:
    ; token = [r14, r12)
    cmp     r12, r14
    je      .fail
    ; first char sanity: '-' or digit
    movzx   eax, byte [r14]
    cmp     al, '-'
    je      .ok1
    cmp     al, '0'
    jb      .fail
    cmp     al, '9'
    ja      .fail
.ok1:
    mov     rdi, rbx
    mov     esi, JSON_NUMBER
    call    jval_alloc
    mov     rbx, rax                ; jval
    test    r15, r15
    jnz     .as_double
    ; integral: try exact i64
    mov     qword [rsp + 16], 0     ; out slot
    mov     rdi, r14
    mov     rsi, r12
    sub     rsi, r14                ; token length
    lea     rdx, [rsp + 16]
    call    pg_parse_i64_impl
    test    eax, eax
    jz      .as_double
    mov     rax, [rsp + 16]
    mov     [rbx + jval.num], rax
    mov     dword [rbx + jval.flags], JNUM_INT
    jmp     .fin
.as_double:
    ; strtod requires NUL-terminated input; the caller's buffer is.
    mov     rdi, r14
    lea     rsi, [rsp + 24]         ; &endptr
    call    strtod wrt ..plt
    movq    [rbx + jval.num], xmm0
    mov     dword [rbx + jval.flags], 0
    mov     r12, [rsp + 24]
.fin:
    mov     rax, rbx
    mov     rdx, r12
    jmp     .out
.fail:
    xor     eax, eax
    mov     rdx, r12
.out:
    add     rsp, 40
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal exact i64 parser used by number path: (s, len, out*) -> 1/0
; reuses the same logic as pg_parse_i64 but local to avoid extern dep order
pg_parse_i64_impl:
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
    ; only digits remain (validated by scanner)? '-' followed by non-digit
    movzx   eax, byte [rbx]
    cmp     al, '0'
    jb      .fail
    cmp     al, '9'
    ja      .fail
.parse:
    xor     rcx, rcx
    xor     r8, r8                  ; acc
.loop:
    cmp     rcx, r12
    jae     .done
    movzx   eax, byte [rbx + rcx]
    sub     eax, '0'
    cmp     eax, 9
    ja      .fail
    ; overflow check via 128-bit: rdx:rax = acc*10
    mov     rax, r8
    xor     rdx, rdx
    mov     r9, 10
    mul     r9
    ; rdx must be 0
    test    rdx, rdx
    jnz     .fail
    mov     r10, rax
    movzx   eax, byte [rbx + rcx]
    sub     eax, '0'
    mov     r9, 0x7FFFFFFFFFFFFFFF
    sub     r9, rax
    cmp     r10, r9
    jg      .fail
    add     r10, rax
    mov     r8, r10
    inc     rcx
    jmp     .loop
.done:
    test    r14, r14
    jz      .pos
    neg     r8
.pos:
    mov     [r13], r8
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
; recursive value parser
; rdi = arena, rsi = p, rdx = end, rcx = depth
; returns rax = jval* or 0, rdx = new p
; -----------------------------------------------------------------------------
global jp_parse_value
jp_parse_value:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 72                 ; 8 mod 16 => calls stay aligned
    ; check depth
    cmp     rcx, JSON_MAX_DEPTH
    ja      .fail
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], rsi
    ; skip ws
    mov     rdi, rsi
    mov     rsi, rdx
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    mov     rsi, rdi
    mov     rdx, [rsp + 16]
    ; bounds
    cmp     rsi, rdx
    jae     .fail
    movzx   eax, byte [rsi]
    cmp     al, '{'
    je      .object
    cmp     al, '['
    je      .array
    cmp     al, '"'
    je      .string
    cmp     al, 't'
    je      .true
    cmp     al, 'f'
    je      .false
    cmp     al, 'n'
    je      .null
    cmp     al, '-'
    je      .number
    cmp     al, '0'
    jb      .fail
    cmp     al, '9'
    ja      .fail
    jmp     .number

.object:
    mov     rdi, [rsp]
    mov     esi, JSON_OBJECT
    call    jval_alloc
    mov     rbx, rax                ; container
    mov     qword [rsp + 40], 0     ; last child
    ; skip '{'
    inc     qword [rsp + 8]
    ; skip ws
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    cmp     rdi, [rsp + 16]
    jae     .fail
    cmp     byte [rdi], '}'
    je      .obj_done
.obj_loop:
    ; key string
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    call    jp_parse_string         ; rax=str rcx=len rdx=newp
    test    rax, rax
    jz      .fail
    mov     [rsp + 8], rdx
    mov     r12, rax                ; key
    mov     r13, rcx                ; key len
    ; skip ws, expect ':'
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    cmp     rdi, [rsp + 16]
    jae     .fail
    cmp     byte [rdi], ':'
    jne     .fail
    inc     qword [rsp + 8]
    ; value
    mov     [rsp + 48], r12                 ; key ptr
    mov     [rsp + 56], r13                 ; key len
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    mov     rcx, [rsp + 24]
    inc     rcx
    call    jp_parse_value
    mov     r12, [rsp + 48]
    mov     r13, [rsp + 56]
    test    rax, rax
    jz      .fail
    mov     r14, rax                ; child
    mov     [rsp + 8], rdx
    mov     [r14 + jval.key], r12
    mov     [r14 + jval.keylen], r13
    ; link child
    mov     rax, [rsp + 40]
    test    rax, rax
    jz      .first
    mov     [rax + jval.next], r14
    jmp     .linked
.first:
    mov     [rbx + jval.child], r14
.linked:
    mov     [rsp + 40], r14
    inc     qword [rbx + jval.nchild]
    ; skip ws, ',' or '}'
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    cmp     rdi, [rsp + 16]
    jae     .fail
    movzx   eax, byte [rdi]
    cmp     al, ','
    je      .obj_next
    cmp     al, '}'
    je      .obj_done
    jmp     .fail
.obj_next:
    inc     qword [rsp + 8]
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    jmp     .obj_loop
.obj_done:
    inc     qword [rsp + 8]
    mov     rax, rbx
    mov     rdx, [rsp + 8]
    jmp     .out

.array:
    mov     rdi, [rsp]
    mov     esi, JSON_ARRAY
    call    jval_alloc
    mov     rbx, rax
    mov     qword [rsp + 40], 0
    inc     qword [rsp + 8]
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    cmp     rdi, [rsp + 16]
    jae     .fail
    cmp     byte [rdi], ']'
    je      .arr_done
.arr_loop:
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    mov     rcx, [rsp + 24]
    inc     rcx
    call    jp_parse_value
    test    rax, rax
    jz      .fail
    mov     r14, rax
    mov     [rsp + 8], rdx
    mov     rax, [rsp + 40]
    test    rax, rax
    jz      .afirst
    mov     [rax + jval.next], r14
    jmp     .alinked
.afirst:
    mov     [rbx + jval.child], r14
.alinked:
    mov     [rsp + 40], r14
    inc     qword [rbx + jval.nchild]
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    cmp     rdi, [rsp + 16]
    jae     .fail
    movzx   eax, byte [rdi]
    cmp     al, ','
    je      .arr_next
    cmp     al, ']'
    je      .arr_done
    jmp     .fail
.arr_next:
    inc     qword [rsp + 8]
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    call    jp_skip_ws
    mov     [rsp + 8], rdi
    jmp     .arr_loop
.arr_done:
    inc     qword [rsp + 8]
    mov     rax, rbx
    mov     rdx, [rsp + 8]
    jmp     .out

.string:
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    call    jp_parse_string
    test    rax, rax
    jz      .fail
    mov     r12, rax
    mov     r13, rcx
    mov     [rsp + 8], rdx
    mov     rdi, [rsp]
    mov     esi, JSON_STRING
    call    jval_alloc
    mov     [rax + jval.str], r12
    mov     [rax + jval.strlen], r13
    mov     rdx, [rsp + 8]
    jmp     .out

.true:
    mov     rsi, [rsp + 8]
    lea     rax, [rsi + 4]
    cmp     rax, [rsp + 16]
    ja      .fail
    cmp     dword [rsi], 0x65757274          ; "true" LE
    jne     .fail
    mov     [rsp + 8], rax
    mov     rdi, [rsp]
    mov     esi, JSON_TRUE
    call    jval_alloc
    mov     rdx, [rsp + 8]
    jmp     .out

.false:
    mov     rsi, [rsp + 8]
    lea     rax, [rsi + 5]
    cmp     rax, [rsp + 16]
    ja      .fail
    cmp     dword [rsi], 0x736C6166          ; "fals"
    jne     .fail
    cmp     byte [rsi + 4], 'e'
    jne     .fail
    mov     [rsp + 8], rax
    mov     rdi, [rsp]
    mov     esi, JSON_FALSE
    call    jval_alloc
    mov     rdx, [rsp + 8]
    jmp     .out

.null:
    mov     rsi, [rsp + 8]
    lea     rax, [rsi + 4]
    cmp     rax, [rsp + 16]
    ja      .fail
    cmp     dword [rsi], 0x6C6C756E          ; "null"
    jne     .fail
    mov     [rsp + 8], rax
    mov     rdi, [rsp]
    mov     esi, JSON_NULL
    call    jval_alloc
    mov     rdx, [rsp + 8]
    jmp     .out

.number:
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    call    jp_parse_number
    test    rax, rax
    jz      .fail
    mov     rdx, rdx
    jmp     .out

.fail:
    mov     rax, [rsp + 32]
    mov     rdx, [rsp + 8]
    sub     rdx, rax
    mov     [json_err_pos], rdx
    xor     eax, eax
    mov     rdx, [rsp + 8]
.out:
    add     rsp, 72
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; jval* json_parse(arena_t* a, const char* s, u64 len)
; -----------------------------------------------------------------------------
global json_parse
json_parse:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                ; arena
    mov     r12, rsi                ; s
    mov     r13, rdx                ; len
    lea     r14, [rsi + rdx]        ; end
    mov     qword [json_err_pos], -1
    ; reject absurd sizes
    cmp     r13, JSON_MAX_INPUT
    ja      .fail
    ; depth guard input
    xor     r15, r15                ; depth
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r14
    xor     rcx, rcx
    call    jp_parse_value
    test    rax, rax
    jz      .fail
    mov     rbx, rax
    mov     r12, rdx
    ; trailing ws then end
    mov     rdi, r12
    mov     rsi, r14
    call    jp_skip_ws
    cmp     rdi, r14
    jne     .fail_trail
    mov     rax, rbx
    jmp     .out
.fail_trail:
    mov     rax, rdi
    sub     rax, r12
    mov     [json_err_pos], rax
.fail:
    xor     eax, eax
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
; accessors
; -----------------------------------------------------------------------------

; jval* json_obj_get(jval* obj, const char* key)
global json_obj_get
json_obj_get:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    test    rbx, rbx
    jz      .none
    cmp     dword [rbx + jval.type], JSON_OBJECT
    jne     .none
    mov     r13, [rbx + jval.child]
.loop:
    test    r13, r13
    jz      .none
    mov     rax, [r13 + jval.key]
    test    rax, rax
    jz      .next
    mov     rdi, rax
    mov     rsi, r12
    ; strcmp inline
    push    r13
    xor     rcx, rcx
.cmp:
    movzx   eax, byte [rdi + rcx]
    movzx   edx, byte [rsi + rcx]
    cmp     al, dl
    jne     .cmp_ne
    test    al, al
    jz      .cmp_eq
    inc     rcx
    jmp     .cmp
.cmp_ne:
    pop     r13
    jmp     .next
.cmp_eq:
    pop     r13
    mov     rax, r13
    jmp     .out
.next:
    mov     r13, [r13 + jval.next]
    jmp     .loop
.none:
    xor     eax, eax
.out:
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; jval* json_arr_get(jval* arr, u64 idx)
global json_arr_get
json_arr_get:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    test    rbx, rbx
    jz      .none
    cmp     dword [rbx + jval.type], JSON_ARRAY
    jne     .none
    mov     rbx, [rbx + jval.child]
.loop:
    test    rbx, rbx
    jz      .none
    test    r12, r12
    jz      .found
    dec     r12
    mov     rbx, [rbx + jval.next]
    jmp     .loop
.found:
    mov     rax, rbx
    jmp     .out
.none:
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; u64 json_get_u64(jval* v, u64 dflt)
global json_get_u64
json_get_u64:
    test    rdi, rdi
    jz      .dflt
    cmp     dword [rdi + jval.type], JSON_NUMBER
    jne     .dflt
    cmp     dword [rdi + jval.flags], JNUM_INT
    je      .is_int
    ; double: truncate
    movq    xmm0, [rdi + jval.num]
    cvttsd2si rax, xmm0
    ret
.is_int:
    mov     rax, [rdi + jval.num]
    ret
.dflt:
    mov     rax, rsi
    ret

; const char* json_get_str(jval* v, const char* dflt)
global json_get_str
json_get_str:
    test    rdi, rdi
    jz      .dflt
    cmp     dword [rdi + jval.type], JSON_STRING
    jne     .dflt
    mov     rax, [rdi + jval.str]
    ret
.dflt:
    mov     rax, rsi
    ret

; u64 json_get_strlen(jval* v)
global json_get_strlen
json_get_strlen:
    xor     eax, eax
    test    rdi, rdi
    jz      .out
    cmp     dword [rdi + jval.type], JSON_STRING
    jne     .out
    mov     rax, [rdi + jval.strlen]
.out:
    ret

; u64 json_get_bool(jval* v, u64 dflt)
global json_get_bool
json_get_bool:
    test    rdi, rdi
    jz      .dflt
    cmp     dword [rdi + jval.type], JSON_TRUE
    je      .true
    cmp     dword [rdi + jval.type], JSON_FALSE
    je      .false
    cmp     dword [rdi + jval.type], JSON_NUMBER
    jne     .dflt
    mov     rax, [rdi + jval.num]
    test    rax, rax
    jz      .false
    jmp     .true
.true:
    mov     eax, 1
    ret
.false:
    xor     eax, eax
    ret
.dflt:
    mov     rax, rsi
    ret

; f64 json_get_f64(jval* v, f64 dflt) — returns bits in xmm0
global json_get_f64
json_get_f64:
    test    rdi, rdi
    jz      .dflt
    cmp     dword [rdi + jval.type], JSON_NUMBER
    jne     .dflt
    cmp     dword [rdi + jval.flags], JNUM_INT
    jne     .bits
    cvtsi2sd xmm0, [rdi + jval.num]
    ret
.bits:
    movq    xmm0, [rdi + jval.num]
    ret
.dflt:
    ret

; u64 json_type(jval* v) — returns type or 0xFF for NULL
global json_type
json_type:
    xor     eax, eax
    test    rdi, rdi
    jz      .none
    mov     eax, [rdi + jval.type]
    ret
.none:
    mov     eax, 0xFF
    ret
