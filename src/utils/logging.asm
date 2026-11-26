; -----------------------------------------------------------------------------
; logging.asm — structured logging with levels, timestamps, and secret
; redaction.  Thread-safe via a mutex around the write.
;
;   2026-11-25T12:34:56.789Z [INFO ] [gateway] message...
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern clock_gettime
extern gmtime_r
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern abort

extern buf_init
extern buf_append
extern buf_append_str
extern buf_append_ch
extern buf_vprintf
extern buf_free
extern pg_malloc
extern pg_free

section .data
align 16
log_mutex:      times 64 db 0        ; pthread_mutex_t (zeroed = default)
log_min_level:  dq LOG_INFO
log_secret:     dq 0
log_secret_len: dq 0

section .rodata
lvl_trace: db "TRACE", 0
lvl_debug: db "DEBUG", 0
lvl_info:  db "INFO ", 0
lvl_warn:  db "WARN ", 0
lvl_error: db "ERROR", 0
align 8
lvl_names: dq lvl_trace, lvl_debug, lvl_info, lvl_warn, lvl_error

line_fmt:  db `%04d-%02d-%02dT%02d:%02d:%02d.%03dZ [%s] [%s] `, 0
newline:   db 10
oom_msg:     db "fatal: out of memory, aborting", 10
oom_msg_len: equ $ - oom_msg
redacted:    db "[REDACTED]"

extern g_alloc_caller

section .text

; void pg_log_init(u64 min_level)
global pg_log_init
pg_log_init:
    mov     [log_min_level], rdi
    ret

; void pg_log_set_secret(const void* secret, u64 len)
global pg_log_set_secret
pg_log_set_secret:
    mov     [log_secret], rdi
    mov     [log_secret_len], rsi
    ret

; internal: raw write to stderr — rdi = data, rsi = len
log_write_raw:
    mov     rax, 1                   ; SYS_write
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, 2                   ; stderr
    syscall
    ret

; -----------------------------------------------------------------------------
; void pg_log(u64 level, const char* module, const char* fmt, ...)
;
; Stack layout after prologue (sub rsp, 296):
;   [rsp+0 .. 31]    buf_t line
;   [rsp+32 .. 119]  varargs array A[11]
;   [rsp+120 .. 135] timespec
;   [rsp+136 .. 191] struct tm (56 bytes)
;   [rsp+192 .. 263] date args B[9]
;   [rsp+264 .. 295] spare (tm zone ptr safety)
; 6 pushes + sub 296: rsp%16 == (8 + 296) % 16 == 0  -> calls aligned.
; -----------------------------------------------------------------------------
global pg_log
pg_log:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 296
    mov     rbx, rdi                ; level
    mov     r12, rsi                ; module
    mov     r13, rdx                ; fmt
    mov     rax, [log_min_level]
    cmp     rbx, rax
    jb      .skip
    cmp     rbx, 4
    ja      .skip
    ; collect varargs: rcx, r8, r9 + [rbp+16 .. rbp+72] (8 slots)
    lea     rdi, [rsp + 32]
    mov     [rdi], rcx
    mov     [rdi + 8], r8
    mov     [rdi + 16], r9
    lea     rsi, [rbp + 16]
    lea     rdi, [rdi + 24]
    mov     ecx, 8
.copy:
    mov     rax, [rsi]
    mov     [rdi], rax
    add     rsi, 8
    add     rdi, 8
    dec     ecx
    jnz     .copy
    ; timestamp
    lea     rdi, [rsp]
    call    buf_init
    mov     edi, CLOCK_REALTIME
    lea     rsi, [rsp + 120]
    call    clock_gettime wrt ..plt
    lea     rdi, [rsp + 120]         ; &tv_sec
    lea     rsi, [rsp + 136]         ; &tm
    call    gmtime_r wrt ..plt
    test    rax, rax
    jz      .no_tm
    ; tm fields: sec(0) min(4) hour(8) mday(12) mon(16) year(20)
    lea     rdi, [rsp + 192]
    mov     eax, [rsp + 136 + 20]   ; tm_year
    add     eax, 1900
    mov     ecx, 0
    jmp     .z1
.z1:
    mov     [rdi], rax
    mov     eax, [rsp + 136 + 16]   ; tm_mon
    inc     eax
    mov     [rdi + 8], rax
    mov     eax, [rsp + 136 + 12]   ; tm_mday
    mov     [rdi + 16], rax
    mov     eax, [rsp + 136 + 8]    ; tm_hour
    mov     [rdi + 24], rax
    mov     eax, [rsp + 136 + 4]    ; tm_min
    mov     [rdi + 32], rax
    mov     eax, [rsp + 136 + 0]    ; tm_sec
    mov     [rdi + 40], rax
    ; ms
    mov     rax, [rsp + 120 + 8]    ; tv_nsec
    xor     rdx, rdx
    mov     rcx, 1000000
    div     rcx
    mov     [rdi + 48], rax
    ; level + module
    mov     rax, [lvl_names + rbx*8]
    mov     [rdi + 56], rax
    mov     [rdi + 64], r12
    ; emit prefix
    lea     rdi, [rsp]
    lea     rsi, [line_fmt]
    lea     rdx, [rsp + 192]
    mov     ecx, 9
    call    buf_vprintf
    jmp     .msg
.no_tm:
    lea     rdi, [rsp]
    mov     rsi, log_notime_str
    call    buf_append_str
.msg:
    lea     rdi, [rsp]
    mov     rsi, r13                ; user fmt
    lea     rdx, [rsp + 32]
    mov     ecx, 11
    call    buf_vprintf
    lea     rdi, [rsp]
    mov     esi, 10
    call    buf_append_ch
    ; redaction
    cmp     qword [log_secret_len], 0
    je      .no_redact
    lea     rdi, [rsp]
    call    log_redact
.no_redact:
    ; write under lock
    lea     rdi, [log_mutex]
    call    pthread_mutex_lock wrt ..plt
    mov     rdi, [rsp + 0]          ; buf.data
    mov     rsi, [rsp + 8]          ; buf.len
    test    rsi, rsi
    jz      .write_done
    call    log_write_raw
.write_done:
    lea     rdi, [log_mutex]
    call    pthread_mutex_unlock wrt ..plt
    lea     rdi, [rsp]
    call    buf_free
.skip:
    add     rsp, 296
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: redact secret occurrences — rdi = buf_t*
log_redact:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 40                 ; second buf_t (32) + 8 align
    mov     rbx, rdi                ; original buf
    lea     rdi, [rsp]
    call    buf_init
    mov     r12, [rbx + buf_t.data]
    mov     r13, [rbx + buf_t.len]
    xor     r14, r14
.loop:
    cmp     r14, r13
    jae     .fin
    mov     rax, [log_secret_len]
    mov     rcx, r13
    sub     rcx, r14
    cmp     rcx, rax
    jb      .copy_one
    ; memcmp secret at r12+r14
    xor     rcx, rcx
    mov     r15, 1
    lea     rsi, [r12 + r14]
.mcmp:
    mov     rdx, [log_secret]
    mov     al, [rsi + rcx]
    cmp     al, [rdx + rcx]
    jne     .mfail
    inc     rcx
    cmp     rcx, [log_secret_len]
    jb      .mcmp
    jmp     .match
.mfail:
    xor     r15, r15
.match:
    test    r15, r15
    jz      .copy_one
    lea     rdi, [rsp]
    mov     rsi, redacted
    mov     edx, 10
    call    buf_append
    mov     rax, [log_secret_len]
    add     r14, rax
    jmp     .loop
.copy_one:
    lea     rdi, [rsp]
    lea     rsi, [r12 + r14]
    mov     edx, 1
    call    buf_append
    inc     r14
    jmp     .loop
.fin:
    mov     rdi, rbx
    call    buf_free
    mov     rax, [rsp]
    mov     [rbx + buf_t.data], rax
    mov     rax, [rsp + 8]
    mov     [rbx + buf_t.len], rax
    mov     rax, [rsp + 16]
    mov     [rbx + buf_t.cap], rax
    mov     qword [rbx + buf_t.own], 1
    add     rsp, 40
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void pg_log_fatal_oom(void)
global pg_log_fatal_oom
pg_log_fatal_oom:
    ; rdi = requested size; caller = [rsp+8] after sub
    sub     rsp, 88
    mov     [rsp + 80], rdi         ; size
    mov     rax, [rel g_alloc_caller]
    mov     [rsp + 72], rax
    lea     rsi, [rsp]
    ; copy prefix
    lea     rdi, [oom_msg]
    mov     ecx, oom_msg_len
    lea     r8, [rsp]
.pre:
    movzx   eax, byte [rdi]
    mov     [r8], al
    inc     rdi
    inc     r8
    dec     ecx
    jnz     .pre
    ; hex size
    mov     rdi, [rsp + 80]
    mov     rcx, 16
.hex:
    rol     rdi, 4
    mov     rax, rdi
    and     eax, 0xF
    cmp     eax, 10
    jb      .dig
    add     eax, 'a' - 10
    jmp     .st
.dig:
    add     eax, '0'
.st:
    mov     [r8], al
    inc     r8
    dec     rcx
    jnz     .hex
    ; space + caller
    mov     byte [r8], ' '
    inc     r8
    mov     rdi, [rsp + 72]
    mov     rcx, 16
.hex2:
    rol     rdi, 4
    mov     rax, rdi
    and     eax, 0xF
    cmp     eax, 10
    jb      .dig2
    add     eax, 'a' - 10
    jmp     .st2
.dig2:
    add     eax, '0'
.st2:
    mov     [r8], al
    inc     r8
    dec     rcx
    jnz     .hex2
    mov     byte [r8], 10
    inc     r8
    ; write
    mov     rdx, r8
    sub     rdx, rsp
    mov     eax, 1
    mov     edi, 2
    mov     rsi, rsp
    syscall
    call    abort wrt ..plt
    ud2

section .rodata
log_notime_str: db "[??:??:??] "
