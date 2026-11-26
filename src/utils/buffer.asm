; -----------------------------------------------------------------------------
; buffer.asm — growable byte buffer with printf-style formatting.
;
; Format specifiers (PG-internal):
;   %s     const char* (NUL-terminated)
;   %S     (const char* ptr, u64 len) span — consumes TWO args
;   %d/%i  i64 decimal
;   %u     u64 decimal
;   %x     u64 hex lowercase
;   %c     int char
;   %%     literal percent
; Optional width: %04d, %2u (zero- or space-padded, max width 99).
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_realloc
extern pg_free
extern memcpy_fast
extern pg_u64_to_dec
extern pg_i64_to_dec
extern pg_u64_to_hex

section .text

; -----------------------------------------------------------------------------
; void buf_init(buf_t* b)
; -----------------------------------------------------------------------------
global buf_init
buf_init:
    xor     eax, eax
    mov     [rdi + buf_t.data], rax
    mov     [rdi + buf_t.len], rax
    mov     [rdi + buf_t.cap], rax
    mov     [rdi + buf_t.own], rax
    ret

; void buf_free(buf_t* b)
global buf_free
buf_free:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     rbx, rdi
    sub     rsp, 8
    cmp     qword [rbx + buf_t.own], 0
    je      .no_free
    mov     rdi, [rbx + buf_t.data]
    call    pg_free
.no_free:
    xor     eax, eax
    mov     [rbx + buf_t.data], rax
    mov     [rbx + buf_t.len], rax
    mov     [rbx + buf_t.cap], rax
    mov     [rbx + buf_t.own], rax
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; void buf_reset(buf_t* b)
global buf_reset
buf_reset:
    mov     qword [rdi + buf_t.len], 0
    ret

; internal: ensure room for rsi more bytes in rdi(b).
; Returns rax = pointer to write position (b.data + b.len).
; Preserves rdi/rsi. Clobbers rdx, rcx, r8-r11.
global buf_reserve
buf_reserve:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi                ; b
    mov     r12, rsi                ; n
    mov     r13, [rbx + buf_t.len]
    mov     r14, [rbx + buf_t.cap]
    lea     rax, [r13 + r12]
    cmp     rax, r14
    jbe     .have
    ; grow: next = max(cap*2, len+n, BUF_MIN_CAP)
    mov     rax, r14
    shl     rax, 1
    lea     rdx, [r13 + r12]
    cmp     rax, rdx
    jae     .got
    mov     rax, rdx
.got:
    cmp     rax, BUF_MIN_CAP
    jae     .got2
    mov     eax, BUF_MIN_CAP
.got2:
    mov     r14, rax
    cmp     qword [rbx + buf_t.own], 0
    jne     .realloc
    ; first growth: allocate and copy existing contents
    mov     rdi, r14
    call    pg_malloc
    mov     r15, rax                ; new data
    test    r13, r13
    jz      .nocopy
    mov     rdi, r15
    mov     rsi, [rbx + buf_t.data]
    mov     rdx, r13
    call    memcpy_fast
.nocopy:
    mov     [rbx + buf_t.data], r15
    mov     qword [rbx + buf_t.own], 1
    jmp     .have
.realloc:
    mov     rdi, [rbx + buf_t.data]
    mov     rsi, r14
    call    pg_realloc
    mov     [rbx + buf_t.data], rax
.have:
    mov     [rbx + buf_t.cap], r14
    mov     rax, [rbx + buf_t.data]
    add     rax, [rbx + buf_t.len]
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void buf_append(buf_t* b, const void* p, u64 n)
; -----------------------------------------------------------------------------
global buf_append
buf_append:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    test    r13, r13
    jz      .nothing
    mov     rdi, rbx
    mov     rsi, r13
    call    buf_reserve
    mov     r14, rax
    ; copy p -> r14
    xor     rcx, rcx
.copy:
    mov     al, [r12 + rcx]
    mov     [r14 + rcx], al
    inc     rcx
    cmp     rcx, r13
    jb      .copy
    mov     rax, [rbx + buf_t.len]
    add     rax, r13
    mov     [rbx + buf_t.len], rax
.nothing:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void buf_append_str(buf_t* b, const char* s)
global buf_append_str
buf_append_str:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    sub     rsp, 8
    mov     r12, rsi
    test    r12, r12
    jz      .nothing
    xor     r13, r13
.slen:
    cmp     byte [r12 + r13], 0
    je      .slen_done
    inc     r13
    jmp     .slen
.slen_done:
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    call    buf_append
.nothing:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void buf_append_ch(buf_t* b, u8 ch)
global buf_append_ch
buf_append_ch:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    movzx   r12d, sil
    mov     [rsp], r12b              ; scratch byte in our own frame
    mov     rdi, rbx
    mov     rsi, rsp
    mov     edx, 1
    call    buf_append
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; char* buf_steal(buf_t* b) — returns NUL-terminated data; resets b
global buf_steal
buf_steal:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    cmp     qword [rbx + buf_t.own], 0
    jne     .owned
    mov     rdi, [rbx + buf_t.len]
    add     rdi, 1
    call    pg_malloc
    mov     r12, rax
    mov     rsi, [rbx + buf_t.data]
    mov     rdx, [rbx + buf_t.len]
    test    rdx, rdx
    jz      .zero
    mov     rdi, r12
    call    memcpy_fast
    jmp     .term
.zero:
    mov     rdi, r12
.term:
    mov     rcx, [rbx + buf_t.len]
    mov     byte [rdi + rcx], 0
    mov     rax, rdi
    jmp     .out
.owned:
    mov     rax, [rbx + buf_t.len]
    mov     rcx, [rbx + buf_t.cap]
    cmp     rax, rcx
    jb      .room
    mov     rdi, [rbx + buf_t.data]
    lea     rsi, [rax + 1]
    call    pg_realloc
    mov     [rbx + buf_t.data], rax
.room:
    mov     rcx, [rbx + buf_t.len]
    mov     rax, [rbx + buf_t.data]
    mov     byte [rax + rcx], 0
    mov     qword [rbx + buf_t.own], 0
    mov     qword [rbx + buf_t.data], 0
    mov     qword [rbx + buf_t.len], 0
    mov     qword [rbx + buf_t.cap], 0
.out:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void buf_printf(buf_t* b, const char* fmt, ...) — variadic wrapper.
; Collects up to 12 args (rdx,rcx,r8,r9 + 8 stack slots) then calls the core.
; -----------------------------------------------------------------------------
global buf_printf
buf_printf:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 96                 ; args[12] = 96 bytes
    mov     rbx, rdi                ; b
    mov     r12, rsi                ; fmt
    mov     [rsp + 0], rdx
    mov     [rsp + 8], rcx
    mov     [rsp + 16], r8
    mov     [rsp + 24], r9
    lea     rsi, [rbp + 16]
    lea     rdi, [rsp + 32]
    mov     ecx, 8
.copy:
    mov     rax, [rsi]
    mov     [rdi], rax
    add     rsi, 8
    add     rdi, 8
    dec     ecx
    jnz     .copy
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, rsp
    mov     rcx, 12
    call    buf_vprintf
    add     rsp, 96
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void buf_vprintf(buf_t* b, const char* fmt, const u64* args, u64 nargs)
; Core formatter with optional zero/space padding and width.
;
; Local layout (rsp after prologue):
;   [rsp+0]  = pad char (0x30 or 0x20, 0 = none)
;   [rsp+8]  = width
;   [rsp+16] = scratch for argument values across helper calls
; -----------------------------------------------------------------------------
global buf_vprintf
buf_vprintf:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56                 ; align: 6 pushes(8) + 56(8) => 0 mod 16
    mov     rbx, rdi                ; b
    mov     r13, rsi                ; fmt cursor
    mov     r14, rdx                ; args array
    mov     r15, rcx                ; nargs
    xor     r12, r12                ; next arg index
.fmt_loop:
    movzx   eax, byte [r13]
    test    al, al
    jz      .fmt_done
    inc     r13
    cmp     al, '%'
    je      .spec
    mov     rdi, rbx
    movzx   esi, al
    call    buf_append_ch
    jmp     .fmt_loop

.spec:
    mov     qword [rsp], 0          ; pad char
    mov     qword [rsp + 8], 0      ; width
.flags:
    movzx   eax, byte [r13]
    cmp     al, '0'
    jne     .maybe_width
    ; '0': flag if no width yet, else digit
    cmp     qword [rsp + 8], 0
    jne     .digit
    mov     qword [rsp], 0x30       ; zero pad
    inc     r13
    jmp     .flags
.maybe_width:
    cmp     al, '1'
    jb      .dispatch
    cmp     al, '9'
    ja      .dispatch
.digit:
    movzx   ecx, al                ; keep digit char before imul clobbers rax
    sub     ecx, '0'
    imul    rax, [rsp + 8], 10
    add     rax, rcx
    mov     [rsp + 8], rax
    inc     r13
    jmp     .flags
.dispatch:
    movzx   eax, byte [r13]
    inc     r13
    cmp     al, '%'
    je      .lit_pct
    cmp     al, 's'
    je      .arg_s
    cmp     al, 'S'
    je      .arg_S
    cmp     al, 'd'
    je      .arg_d
    cmp     al, 'i'
    je      .arg_d
    cmp     al, 'u'
    je      .arg_u
    cmp     al, 'x'
    je      .arg_x
    cmp     al, 'c'
    je      .arg_c
    ; unknown spec: emit raw
    mov     rdi, rbx
    movzx   esi, al
    call    buf_append_ch
    jmp     .fmt_loop
.lit_pct:
    mov     rdi, rbx
    mov     esi, '%'
    call    buf_append_ch
    jmp     .fmt_loop

; fetch next arg into rax; preserves rbx/r12-r15 and alignment
.next_arg:
    cmp     r12, r15
    jb      .have_arg
    xor     eax, eax
    ret
.have_arg:
    mov     rax, [r14 + r12*8]
    inc     r12
    ret

.arg_s:
    call    .next_arg
    mov     rsi, rax
    test    rsi, rsi
    jz      .fmt_loop
    mov     rdi, rbx
    call    buf_append_str
    jmp     .fmt_loop

.arg_S:
    call    .next_arg
    mov     [rsp + 16], rax         ; ptr
    call    .next_arg
    mov     [rsp + 24], rax         ; len
    mov     rdi, rbx
    mov     rsi, [rsp + 16]
    mov     rdx, [rsp + 24]
    call    buf_append
    jmp     .fmt_loop

; numeric paths: 48-byte scratch: [rsp+0..31] digits, [rsp+32] value,
; [rsp+40] digit count.  Pad char / width live in the outer frame at
; [rbp-96] (pad char) and [rbp-88] (width).
.arg_d:
    call    .next_arg
    sub     rsp, 48
    mov     [rsp + 32], rax         ; value
    mov     rdi, rax
    mov     rsi, rsp
    call    pg_i64_to_dec
    mov     [rsp + 40], rax         ; len
    jmp     .pad_emit
.arg_u:
    call    .next_arg
    sub     rsp, 48
    mov     [rsp + 32], rax
    mov     rdi, rax
    mov     rsi, rsp
    call    pg_u64_to_dec
    mov     [rsp + 40], rax
    jmp     .pad_emit
.arg_x:
    call    .next_arg
    sub     rsp, 48
    mov     [rsp + 32], rax
    mov     rdi, rax
    mov     rsi, rsp
    xor     edx, edx
    call    pg_u64_to_hex
    mov     [rsp + 40], rax
    ; fall through
.pad_emit:
    ; [rsp+0..31] digits, [rsp+32] value, [rsp+40] len (sub rsp,48 active)
    ; outer locals: pad char [rbp-96], width [rbp-88]
    mov     rcx, [rsp + 40]         ; len
    mov     rdx, [rbp - 88]         ; width
    cmp     rdx, rcx
    jbe     .no_pad
    sub     rdx, rcx                ; pad count
    mov     rax, [rbp - 96]         ; pad char (0x30 or 0)
    test    rax, rax
    jnz     .pad_loop
    mov     eax, ' '
.do_pad:
.pad_loop:
    push    rax
    push    rcx
    push    rdx
    push    rax                     ; dummy for 16-byte alignment
    mov     rdi, rbx
    mov     esi, eax
    call    buf_append_ch
    pop     rax
    pop     rdx
    pop     rcx
    pop     rax
    dec     rdx
    jnz     .pad_loop
.no_pad:
    mov     rdi, rbx
    mov     rsi, rsp
    mov     rdx, [rsp + 40]
    call    buf_append
    add     rsp, 48
    jmp     .fmt_loop

.arg_c:
    call    .next_arg
    mov     rdi, rbx
    mov     esi, eax
    call    buf_append_ch
    jmp     .fmt_loop

.fmt_done:
    mov     rax, rbx
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void buf_append_json_escaped(buf_t* b, const char* s, u64 len)
; Appends the *contents* of a JSON string literal (without quotes),
; escaping per RFC 8259.  Control chars become \u00XX.
; -----------------------------------------------------------------------------
global buf_append_json_escaped
buf_append_json_escaped:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi                ; b
    mov     r12, rsi                ; s
    mov     r13, rdx                ; len
    xor     r14, r14
.loop:
    cmp     r14, r13
    jae     .done
    movzx   eax, byte [r12 + r14]
    inc     r14
    cmp     al, '"'
    je      .esc_quote
    cmp     al, '\'
    je      .esc_bslash
    cmp     al, 0x20
    jb      .esc_ctrl
    cmp     al, 0x7F
    je      .esc_ctrl
    mov     rdi, rbx
    movzx   esi, al
    call    buf_append_ch
    jmp     .loop
.esc_quote:
    mov     rdi, rbx
    mov     rsi, .s_quote
    mov     edx, 2
    call    buf_append
    jmp     .loop
.esc_bslash:
    mov     rdi, rbx
    mov     rsi, .s_bslash
    mov     edx, 2
    call    buf_append
    jmp     .loop
.esc_ctrl:
    mov     rdi, rbx
    mov     rsi, .s_uxx
    mov     edx, 4
    call    buf_append
    movzx   eax, byte [r12 + r14 - 1]
    shr     eax, 4
    call    .nib
    mov     rdi, rbx
    movzx   esi, al
    call    buf_append_ch
    movzx   eax, byte [r12 + r14 - 1]
    and     eax, 0xF
    call    .nib
    mov     rdi, rbx
    movzx   esi, al
    call    buf_append_ch
    jmp     .loop
.nib:
    cmp     al, 10
    jb      .nib_d
    add     al, 'a' - 10
    ret
.nib_d:
    add     al, '0'
    ret
.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
align 1
.s_quote:   db 0x5C, '"'
.s_bslash:  db 0x5C, 0x5C
.s_uxx:     db 0x5C, 'u', '0', '0'
